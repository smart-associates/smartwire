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
    """One session per TCP connection, numbered from 1. SELECT MANY sends 200
    rows. 'bad' fails (and aborts an open transaction). A session whose
    number is in self.kill closes its socket before its next answer."""

    def __init__(self):
        self.accepted = 0
        self.eof = 0
        self.sql = []           # (session number, sql)
        self.kill = set()
        self.cancels = 0
        self.slow = {}          # sql -> seconds before the answer

    async def serve(self, reader, writer):
        self.accepted += 1
        me = self.accepted
        in_tx = aborted = False
        try:
            head5 = await reader.readexactly(5)
            if head5[:4] == b"\0\0\0\x10":       # a CancelRequest: obeyed by no one
                await reader.readexactly(11)
                self.cancels += 1
                self.accepted -= 1          # not a session
                self.eof -= 1
                return
            while True:
                sql = (await reader.readuntil(b"\0"))[:-1].decode()
                if me in self.kill:
                    break
                self.sql.append((me, sql))
                head = sql.split()[0].upper()
                if sql in self.slow:
                    await asyncio.sleep(self.slow[sql])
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
                elif sql == "SELECT MANY":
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
                await c.execute("DELETE FROM bad")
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
            st = c.stream("SELECT MANY", fetch_size=10)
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
    check(busy._closed, "review N2: release() after close() returns after the close")
    await asyncio.sleep(0.1)
    check(nps.eof == 2, "it closes when it is released")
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


async def t_release_while_busy(nps, kw):
    """Review S5: a connection released while a statement of another task
    still runs on it is closed (cancel and drain), never given to the next
    caller: else two tasks share one connection."""
    nps.slow["SELECT 77"] = 0.6
    async with sa.create_pool(**kw, min_size=0, max_size=2, health_check_after=None) as pool:
        c = await pool.acquire()
        other = asyncio.ensure_future(c.query("SELECT 77"))
        await asyncio.sleep(0.1)
        await pool.release(c)
        check(pool.idle == 0 and pool.size == 0, f"the busy connection is dropped: idle {pool.idle}"
                                                 f" size {pool.size}")
        c2 = await pool.acquire()
        check(c2 is not c, "the next caller gets another connection")
        r = await asyncio.wait_for(other, 5)
        check(r.rows == [[77]], f"the running statement read its answer to the end: {r.rows}")
        await pool.release(c2)
    check(c._closed and nps.cancels >= 1, f"closed after a cancel and a drain: {nps.cancels}")


def release_by_hand(pool, conn):
    """release() with no await: the wake-up lands in this loop step."""
    pool._in_use.discard(conn)
    pool._idle.append((conn, asyncio.get_running_loop().time()))
    pool._wake()


async def t_waiter_cancel_hands_on_wakeup(nps, kw):
    """Review S5: a waiter that is cancelled in the step that woke it gives
    the wake-up to the next waiter."""
    async with sa.create_pool(**kw, min_size=0, max_size=1, acquire_timeout=None,
                              health_check_after=None) as pool:
        a = await pool.acquire()
        w1 = asyncio.ensure_future(pool.acquire())
        await asyncio.sleep(0.05)
        w2 = asyncio.ensure_future(pool.acquire(timeout=1.0))
        await asyncio.sleep(0.05)
        release_by_hand(pool, a)
        w1.cancel()
        try:
            await w1
            check(False, "w1 is cancelled")
        except asyncio.CancelledError:
            pass
        try:
            got = await w2
        except SmartWireError as e:
            check(False, f"w2 waited in vain while a connection was idle: {e}")
        check(got is a, "w2 gets the connection")
        await pool.release(got)


async def t_lost_wakeup_wait_for_312(nps, kw):
    """Review S1: since Python 3.12, wait_for raises TimeoutError even when
    the future got its result in the same loop step. The waiter must then
    give the wake-up to the next waiter. On Python 3.11 this test models
    the 3.12 wait_for with asyncio.timeout; on 3.12 and later the real
    wait_for runs too (see t_lost_wakeup_real)."""
    if not hasattr(asyncio, "timeout"):
        print("  skip t_lost_wakeup_wait_for_312 (no asyncio.timeout before Python 3.11)")
        return
    cms = {}
    real_wf = asyncio.wait_for

    async def wait_for_312(aw, timeout):
        async with asyncio.timeout(timeout) as cm:
            cms[asyncio.current_task()] = cm
            return await aw

    async with sa.create_pool(**kw, min_size=0, max_size=1, health_check_after=None) as pool:
        a = await pool.acquire()
        asyncio.wait_for = wait_for_312
        try:
            w1 = asyncio.ensure_future(pool.acquire(timeout=100))
            await asyncio.sleep(0.05)
            w2 = asyncio.ensure_future(pool.acquire(timeout=1.0))
            await asyncio.sleep(0.05)
            release_by_hand(pool, a)
            cms[w1]._on_timeout()       # w1's timeout fires in this loop step too
            try:
                await w1
                got1 = True
            except SmartWireError:
                got1 = False
            if got1:
                check(False, "the model did not reproduce the 3.12 race (w1 got the connection)")
            try:
                got = await w2
            except SmartWireError as e:
                check(False, f"w2 waited in vain while a connection was idle: {e}")
            check(got is a, "w2 gets the connection")
        finally:
            asyncio.wait_for = real_wf
        await pool.release(a)


async def t_lost_wakeup_real(nps, kw):
    """Review S1 with the real wait_for of Python 3.12 and later: a release
    and the timeout of a waiter in one loop step."""
    if sys.version_info < (3, 12):
        print("  skip t_lost_wakeup_real (Python 3.12 or later only)")
        return
    async with sa.create_pool(**kw, min_size=0, max_size=1, health_check_after=None) as pool:
        a = await pool.acquire()
        loop = asyncio.get_running_loop()
        t0 = loop.time()
        w1 = asyncio.ensure_future(pool.acquire(timeout=0.2))
        await asyncio.sleep(0)
        w2 = asyncio.ensure_future(pool.acquire(timeout=1.5))

        def block():
            # Hold the loop past w1's deadline (about t0 + 0.2), with the
            # release due before it. The next loop step then runs the
            # release and w1's timeout, in that order, before w1 resumes.
            import time
            time.sleep(0.15)
            loop.call_at(t0 + 0.16, release_by_hand, pool, a)
        loop.call_at(t0 + 0.15, block)
        try:
            await w1
            got1 = True
        except SmartWireError:
            got1 = False
        if not got1:
            try:
                got = await w2
            except SmartWireError as e:
                check(False, f"w2 waited in vain while a connection was idle: {e}")
            check(got is a, "w2 gets the connection")
            await pool.release(got)
        else:
            w2.cancel()
            await pool.release(a)
            print("  note t_lost_wakeup_real: w1 won the race; no lost wake-up to test")


async def t_rollback_keeps_transaction(nps, kw):
    """Review S5: a ROLLBACK on release that leaves the transaction open
    closes the connection; the next caller never gets an open transaction."""
    async with sa.create_pool(**kw, min_size=0, max_size=1, health_check_after=None) as pool:
        c = await pool.acquire()
        await c.begin()

        async def no_rollback():
            return None                 # a ROLLBACK that did not end the transaction
        c.rollback = no_rollback
        await pool.release(c)
        check(pool.idle == 0 and pool.size == 0, f"dropped: idle {pool.idle} size {pool.size}")
        c2 = await pool.acquire()
        check(c2 is not c and not c2.in_transaction, "the next caller gets a clean connection")
        await pool.release(c2)


async def t_health_check_cancelled(nps, kw):
    """Review S5: a cancel during the health check drops the connection and
    leaks no slot."""
    nps.slow["SELECT 1"] = 0.5
    async with sa.create_pool(**kw, min_size=1, max_size=1, health_check_after=0) as pool:
        task = asyncio.ensure_future(pool.acquire())
        await asyncio.sleep(0.1)
        task.cancel()
        try:
            await task
            check(False, "the acquire is cancelled")
        except asyncio.CancelledError:
            pass
        check(pool.in_use == 0 and pool.size == 0 and pool.idle == 0,
              f"no slot leaked: size {pool.size} in use {pool.in_use} idle {pool.idle}")
        nps.slow.clear()
        async with pool.acquire() as c:
            check((await c.query("SELECT 3")).rows == [[3]], "the next acquire works")


async def t_release_cancelled(nps, kw):
    """Review S5: a cancel of release() during the ROLLBACK drops the
    connection; the slot is free again."""
    nps.slow["ROLLBACK"] = 0.5
    async with sa.create_pool(**kw, min_size=0, max_size=1, health_check_after=None) as pool:
        c = await pool.acquire()
        await c.begin()
        task = asyncio.ensure_future(pool.release(c))
        await asyncio.sleep(0.1)
        task.cancel()
        try:
            await task
            check(False, "the release is cancelled")
        except asyncio.CancelledError:
            pass
        check(pool.size == 0 and pool.idle == 0 and pool.in_use == 0,
              f"dropped, no slot leaked: size {pool.size} idle {pool.idle}")
        nps.slow.clear()
        c2 = await pool.acquire(timeout=5)
        check(c2 is not c and not c2.in_transaction, "the next caller gets a clean connection")
        await pool.release(c2)


async def t_stream_drain_failure_drops(nps, kw):
    """Review S5: when the open stream of a released connection does not
    drain, the pool closes the connection."""
    async with sa.create_pool(**kw, min_size=0, max_size=1, health_check_after=None) as pool:
        c = await pool.acquire()
        st = c.stream("SELECT MANY", fetch_size=10)
        async for _ in st:
            break
        real = c._stream.aclose

        async def failed_drain():
            await real()
            raise SmartWireError("the drain failed (test)")
        c._stream.aclose = failed_drain
        await pool.release(c)
        check(pool.idle == 0 and pool.size == 0, f"dropped: idle {pool.idle} size {pool.size}")


async def t_closed_while_connecting(nps, kw):
    """Review S5: a pool closed while acquire() opens a connection closes
    that connection and raises; it never hands it out."""
    real = sa._login

    async def slow_login(c, reader, writer, **k):
        await asyncio.sleep(0.3)
        await real(c, reader, writer, **k)
    sa._login = slow_login
    try:
        pool = await sa.create_pool(**kw, min_size=0, max_size=1)
        task = asyncio.ensure_future(pool.acquire())
        await asyncio.sleep(0.1)
        await pool.close()
        try:
            conn = await task
            check(False, f"acquire after close must raise, not give {conn}")
        except SmartWireError as e:
            check("closed" in str(e), str(e))
        check(pool.size == 0, f"no slot: {pool.size}")
        await asyncio.sleep(0.1)
        check(nps.eof == nps.accepted == 1, f"the new connection was closed: {nps.eof}")
    finally:
        sa._login = real


async def amain():
    for fn in (t_bad_options, t_min_size_and_reuse, t_max_size_waits, t_reset_transaction,
               t_reset_stream_and_timeout, t_closed_connection_dropped, t_health_check, t_close,
               t_connect_failure, t_release_while_busy, t_waiter_cancel_hands_on_wakeup,
               t_lost_wakeup_wait_for_312, t_lost_wakeup_real, t_rollback_keeps_transaction,
               t_health_check_cancelled, t_release_cancelled, t_stream_drain_failure_drops,
               t_closed_while_connecting):
        await with_server(fn)


def main():
    asyncio.run(amain())
    print(f"all ok ({checks} checks)")


main()
