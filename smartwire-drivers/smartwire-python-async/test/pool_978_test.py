"""Offline: the asyncio connection pool (issue #978).

smartwire_async.create_pool(...) keeps NPS connections for reuse. The rules:
  - the size options are checked before any network I/O;
  - min_size connections open at the start; acquire() reuses an idle
    connection (the most recent first) and opens a new one only up to
    max_size; at max_size it waits, and after acquire_timeout it raises;
  - release() resets the connection: it reads an open stream to its end
    (no close mid-query), rolls back an open or failed transaction, and
    puts query_timeout back to the session value; a connection that cannot
    be reset is closed, never given to the next caller;
  - a closed connection is dropped on release and on acquire;
  - acquire() runs a health check ("SELECT 1") on a connection that was
    idle for health_check_after seconds; a dead one is closed and replaced;
  - a cancel while acquire() waits leaks no slot;
  - close() closes the idle connections at once and each connection in
    use when it is released; acquire() after close() raises.

A fake server answers; _login is replaced (the fake has no handshake).
Run: python3 test/pool_978_test.py
"""
import asyncio
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
os.environ["SMARTWIRE_SESSION_MACHINE_FILE"] = ""
os.environ["SMARTWIRE_SESSION_USER_FILE"] = ""
import smartwire_async as sa  # noqa: E402
from smartwire_async import SmartWireError  # noqa: E402

checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


def frame(ch, body):
    return ch.encode() + b"\xff\xff\xff\xff" + struct.pack(">i", len(body)) + body


def z():
    return frame("Z", b"")


def tag(t):
    return frame("C", t.encode() + b"\0")


def row(value):
    v = str(value).encode()
    return frame("D", b"\x80" + struct.pack(">i", len(v) + 4) + v)


def tdesc():
    return frame("T", struct.pack(">h", 1) + b"x\0" + struct.pack(">ihib", 23, 4, -1, 0))


class FakeNps:
    """One session per TCP connection, numbered from 1. MANY sends 200
    rows. 'bad' fails (and aborts an open transaction). A session whose
    number is in self.kill closes its socket before its next answer."""

    def __init__(self):
        self.accepted = 0
        self.eof = 0
        self.sql = []           # (session number, sql)
        self.kill = set()

    async def serve(self, reader, writer):
        self.accepted += 1
        me = self.accepted
        in_tx = aborted = False
        try:
            await reader.readexactly(5)
            while True:
                sql = (await reader.readuntil(b"\0"))[:-1].decode()
                if me in self.kill:
                    break
                self.sql.append((me, sql))
                head = sql.split()[0].upper()
                if head == "BEGIN":
                    in_tx, aborted = True, False
                    out = tag("BEGIN")
                elif head in ("COMMIT", "ROLLBACK"):
                    out = tag("ROLLBACK" if aborted else head)
                    in_tx = aborted = False
                elif aborted:
                    out = tag("*ABORT STATE*")
                elif "bad" in sql:
                    out = frame("E", b"ERROR:  bad\n\0")
                    aborted = in_tx
                elif sql == "MANY":
                    out = tdesc() + b"".join(row(i) for i in range(200)) + tag("SELECT")
                elif head == "SELECT":
                    out = tdesc() + row(sql.split()[-1]) + tag("SELECT")
                else:
                    out = tag(head)
                writer.write(out + z())
                await writer.drain()
                await reader.readexactly(5)
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            self.eof += 1
            writer.close()

    def of(self, n):
        return [s for m, s in self.sql if m == n]


async def no_login(c, reader, writer, **kw):
    c._backend_key = (1, 2)


async def with_server(fn):
    nps = FakeNps()
    server = await asyncio.start_server(nps.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    real = sa._login
    sa._login = no_login
    kw = dict(host="127.0.0.1", port=port, database="d", user="u", password="p")
    try:
        await asyncio.wait_for(fn(nps, kw), 30)
    finally:
        sa._login = real
        server.close()
    print(f"  ok {fn.__name__}")


async def t_bad_options(nps, kw):
    for bad, text in [(dict(min_size=3, max_size=2), "min_size"), (dict(max_size=0), "max_size"),
                      (dict(min_size=-1), "min_size"), (dict(max_size=True), "max_size"),
                      (dict(acquire_timeout=0), "acquire_timeout"),
                      (dict(health_check_after=-1), "health_check_after"),
                      (dict(session="x"), "session")]:
        try:
            async with sa.create_pool(**kw, **bad):
                pass
            check(False, f"{bad} must raise")
        except SmartWireError as e:
            check(text in str(e), f"{bad}: {e}")
    check(nps.accepted == 0, f"no connection was opened: {nps.accepted}")


async def t_min_size_and_reuse(nps, kw):
    async with sa.create_pool(**kw, min_size=2, max_size=3) as pool:
        check(nps.accepted == 2 and pool.size == 2 and pool.idle == 2,
              f"min_size opens 2: {nps.accepted} {pool.size} {pool.idle}")
        async with pool.acquire() as c1:
            r = await c1.query("SELECT 5")
            check(r.rows == [[5]], f"the connection works: {r.rows}")
            check(pool.in_use == 1, "one in use")
        async with pool.acquire() as c2:
            check(c2 is c1, "the last released connection is reused first")
        check(nps.accepted == 2, f"no new connection: {nps.accepted}")
        c3 = await pool.acquire()
        await pool.release(c3)
        try:
            await pool.release(c3)
            check(False, "a second release must raise")
        except SmartWireError as e:
            check("not in use" in str(e), str(e))
    await asyncio.sleep(0.1)
    check(nps.eof == 2, f"close() closed both connections: {nps.eof}")


async def t_max_size_waits(nps, kw):
    async with sa.create_pool(**kw, min_size=0, max_size=2, acquire_timeout=0.3) as pool:
        a = await pool.acquire()
        b = await pool.acquire()
        check(nps.accepted == 2, f"two opened: {nps.accepted}")
        try:
            await pool.acquire()
            check(False, "the third acquire must time out")
        except SmartWireError as e:
            check("no connection" in str(e) and "max_size 2" in str(e), str(e))
        waiter = asyncio.ensure_future(pool.acquire(timeout=5))
        await asyncio.sleep(0.05)
        check(not waiter.done(), "the waiter waits")
        await pool.release(a)
        c = await waiter
        check(c is a and nps.accepted == 2, "the waiter gets the released connection")
        # A cancel while waiting must leak no slot.
        w2 = asyncio.ensure_future(pool.acquire(timeout=5))
        await asyncio.sleep(0.05)
        w2.cancel()
        try:
            await w2
        except asyncio.CancelledError:
            pass
        await pool.release(b)
        await pool.release(c)
        check(pool.size == 2 and pool.idle == 2 and pool.in_use == 0,
              f"no slot leaked: size {pool.size} idle {pool.idle} in use {pool.in_use}")


async def t_reset_transaction(nps, kw):
    async with sa.create_pool(**kw, min_size=1, max_size=1) as pool:
        async with pool.acquire() as c:
            await c.begin()
            await c.execute("INSERT INTO t VALUES (1)")
        check(nps.of(1)[-1] == "ROLLBACK", f"an open transaction is rolled back: {nps.of(1)}")
        async with pool.acquire() as c:
            check(not c.in_transaction, "the next caller gets no transaction")
            await c.begin()
            try:
                await c.execute("bad")
            except SmartWireError:
                pass
            check(c.transaction_failed, "the transaction failed")
        check(nps.of(1)[-1] == "ROLLBACK", f"a failed transaction is rolled back: {nps.of(1)}")
        async with pool.acquire() as c:
            check(not c.in_transaction and not c.transaction_failed, "clean state")
            r = await c.query("SELECT 8")
            check(r.rows == [[8]], f"the connection works: {r.rows}")
        check(nps.accepted == 1, "the same connection all the time")


async def t_reset_stream_and_timeout(nps, kw):
    async with sa.create_pool(**kw, min_size=1, max_size=1) as pool:
        async with pool.acquire() as c:
            c.query_timeout = 5
            st = c.stream("MANY", fetch_size=10)
            async for r in st:
                break
        async with pool.acquire() as c2:
            check(c2 is c and not c2._busy and c2._stream is None, "the stream was drained")
            check(c2.query_timeout == 0, f"query_timeout back to the session value: {c2.query_timeout}")
            r = await c2.query("SELECT 3")
            check(r.rows == [[3]], f"in step after the drained stream: {r.rows}")
        check(nps.accepted == 1, "no new connection")


async def t_closed_connection_dropped(nps, kw):
    async with sa.create_pool(**kw, min_size=1, max_size=2) as pool:
        async with pool.acquire() as c:
            await c.close()
        check(pool.size == 0 and pool.idle == 0, f"a closed connection is dropped: {pool.size}")
        async with pool.acquire() as c:
            r = await c.query("SELECT 4")
            check(r.rows == [[4]] and nps.accepted == 2, "a new connection replaces it")


async def t_health_check(nps, kw):
    async with sa.create_pool(**kw, min_size=1, max_size=2, health_check_after=0) as pool:
        nps.kill.add(1)                 # the server ends session 1 while it is idle
        async with pool.acquire() as c:
            r = await c.query("SELECT 6")
            check(r.rows == [[6]], f"the caller gets a working connection: {r.rows}")
        check(nps.accepted == 2, f"the dead connection was replaced: {nps.accepted}")
        check(nps.of(2)[0] == "SELECT 1" or nps.of(2)[0] == "SELECT 6",
              f"session 2 serves: {nps.of(2)}")
        async with pool.acquire() as c:
            pass
        check(nps.of(2).count("SELECT 1") >= 1, f"an idle connection is checked: {nps.of(2)}")
    async with sa.create_pool(**kw, min_size=1, max_size=1, health_check_after=None) as pool:
        async with pool.acquire():
            pass
        n = len(nps.sql)
        async with pool.acquire():
            pass
        check(len(nps.sql) == n, "health_check_after=None: no check")


async def t_close(nps, kw):
    pool = await sa.create_pool(**kw, min_size=2, max_size=3)
    busy = await pool.acquire()
    await pool.close()
    await asyncio.sleep(0.1)
    check(nps.eof == 1, f"close() closes the idle connection at once: {nps.eof}")
    check(not busy._closed, "the connection in use stays open")
    await pool.release(busy)
    await asyncio.sleep(0.1)
    check(busy._closed and nps.eof == 2, "it closes when it is released")
    try:
        await pool.acquire()
        check(False, "acquire after close must raise")
    except SmartWireError as e:
        check("closed" in str(e), str(e))


async def t_connect_failure(nps, kw):
    async with sa.create_pool(**kw, min_size=0, max_size=1) as pool:
        bad = dict(kw)
        bad["port"] = 1               # nothing listens there
        pool._connect_kwargs = bad
        try:
            await pool.acquire()
            check(False, "a failed connect must raise")
        except (SmartWireError, OSError):
            pass
        check(pool.size == 0, f"the slot is free again: {pool.size}")
        pool._connect_kwargs = kw
        async with pool.acquire() as c:
            check((await c.query("SELECT 2")).rows == [[2]], "the next acquire works")


async def amain():
    for fn in (t_bad_options, t_min_size_and_reuse, t_max_size_waits, t_reset_transaction,
               t_reset_stream_and_timeout, t_closed_connection_dropped, t_health_check, t_close,
               t_connect_failure):
        await with_server(fn)


def main():
    asyncio.run(amain())
    print(f"all ok ({checks} checks)")


main()
