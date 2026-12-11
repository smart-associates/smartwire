"""Offline tests for issue #1051: no cancel request after the complete answer.

A cancel request that reaches an NPS session after the 'Z' of its answer
finds the session idle. In a transaction, NPS 11.2 then aborts the
transaction and sends 'E' ("Query was cancelled.") and 'Z' after the 'Z'
of the answer (measured live). Before the fix, the driver sent the cancel
of a timeout or a task cancel while the complete answer was still in the
socket buffers: the caller saw success, and COMMIT failed with an unknown
outcome, or the #739 check closed the connection.

The rule (docs/session-settings.md 9.10, as smartwire-python #1025 and Go
PR #1034): hold the cancel while the reader takes bytes that are already
here. Send it at once when the reader waits on the server, when a cancel
already went out, or while an external-table load sends a file. Else send
it at the first of: a probe window brings no byte; 8 MiB during the hold;
1 s of hold; the wall-clock cap (30 s, a timer). The 'Z' voids the held
cancel. A cancel that still crosses the 'Z' in a transaction: read the
late 'E', mark the transaction failed, raise 57014, keep the connection.

The fake server acts as NPS: a cancel ends a running statement with 'E'
and 'Z'; a cancel that reaches a session idle in a transaction sends a late
'E' and 'Z' and aborts the transaction; COMMIT of an aborted transaction
commits nothing. Real sockets, no appliance.

Run: python3 test/late_cancel_1051_test.py [test names]
"""
import asyncio
import os
import struct
import sys
import tempfile
import time

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import smartwire_async as sa  # noqa: E402
from smartwire_async import Connection, SmartWireError  # noqa: E402

checks = 0
PID, KEY = 1051, 77
CANCELLED = b"ERROR:  Query was cancelled.\n\0"
PAD = "x" * 90          # a wide row: a large answer needs many socket reads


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


def desc():
    return frame("T", struct.pack(">h", 1) + b"v\0" + struct.pack(">ihib", 25, -1, -1, 0))


def row(value):
    v = value.encode()
    return frame("D", b"\x80" + struct.pack(">i", len(v) + 4) + v)


def rows(n, start=0):
    return b"".join(row(f"{i:08d}{PAD}") for i in range(start, start + n))


class FakeNps:
    def __init__(self):
        self.events = []            # (time, kind, detail)
        self.t0 = time.monotonic()
        self.cancel_now = asyncio.Event()
        self.running = False        # a statement runs (no 'Z' sent yet)
        self.in_tx = False
        self.aborted = False
        self.pending = []           # INSERT values of the open transaction
        self.committed = []
        self.writer = None
        self.cancel_delay = 0.0     # the server applies a cancel this late
        self.ignore_first = False   # the first cancel is lost
        self.cancel_text = CANCELLED    # the error text of a cancelled statement
        self.late_delay = 0.0       # the late 'E' arrives this long after the cancel socket closes

    def log(self, kind, detail=None):
        self.events.append((time.monotonic() - self.t0, kind, detail))

    def cancels(self):
        return [e for e in self.events if e[1] == "cancel"]

    def sql(self):
        return [e[2] for e in self.events if e[1] == "sql"]

    async def serve(self, reader, writer):
        try:
            first = await reader.readexactly(1)
            if first == b"\0":
                length, code, pid, key = struct.unpack(">iiii", first + await reader.readexactly(15))
                self.log("cancel", (pid, key))
                if self.ignore_first and len(self.cancels()) == 1:
                    return
                await asyncio.sleep(self.cancel_delay)
                if (length, code, pid, key) == (16, 80877102, PID, KEY):
                    if self.running:
                        self.cancel_now.set()
                    elif self.in_tx and self.writer is not None:
                        # NPS 11.2: a cancel that reaches a session idle in
                        # a transaction aborts it and sends 'E' and 'Z'.
                        self.aborted = True
                        self.log("late E")
                        if self.late_delay:
                            asyncio.get_running_loop().call_later(
                                self.late_delay, self.writer.write, frame("E", CANCELLED) + z())
                        else:
                            self.writer.write(frame("E", CANCELLED) + z())
                return       # the server closes the cancel socket when it is done
            await reader.readexactly(4)
            self.writer = writer
            while True:
                sql = (await reader.readuntil(b"\0"))[:-1].decode()
                self.log("sql", sql)
                self.cancel_now.clear()
                self.running = True
                await self.answer(sql, reader, writer)
                self.running = False
                await writer.drain()
                head = await reader.readexactly(5)
                assert head == b"P\xff\xff\xff\xff", head
        except (asyncio.IncompleteReadError, ConnectionError):
            self.log("eof")
        finally:
            writer.close()

    async def cancelled_answer(self, writer):
        self.running = False
        writer.write(frame("E", self.cancel_text) + z())
        if self.in_tx:
            self.aborted = True

    async def answer(self, sql, reader, writer):
        words = sql.split()
        u = words[0].upper()
        if u == "BEGIN":
            self.in_tx, self.aborted, self.pending = True, False, []
            writer.write(tag("BEGIN") + z())
        elif u == "COMMIT":
            if not self.aborted:
                self.committed += self.pending
            self.in_tx, self.pending = False, []
            writer.write(tag("COMMIT") + z())
        elif u == "ROLLBACK":
            self.in_tx, self.aborted, self.pending = False, False, []
            writer.write(tag("ROLLBACK") + z())
        elif u == "INSERT":
            self.pending.append(int(words[1]))
            writer.write(tag("INSERT 0 1") + z())
        elif u == "BIG":
            # The complete answer at once: the statement has ended on the
            # server, and the session is idle (in a transaction or not).
            writer.write(desc() + rows(int(words[1])) + tag("SELECT") + z())
        elif u == "HANG_SELF":           # ends with the cancel text, with no cancel
            await self.cancelled_answer(writer)
        elif u == "HANG":
            await self.cancel_now.wait()
            await self.cancelled_answer(writer)
        elif u == "QUICK":
            # Ends by itself after the given seconds, whatever cancel comes.
            await asyncio.sleep(float(words[1]))
            writer.write(desc() + rows(1) + tag("SELECT") + z())
        elif u == "PAUSE":
            # Many rows at once, then the statement runs on until a cancel.
            writer.write(desc() + rows(int(words[1])))
            await writer.drain()
            await self.cancel_now.wait()
            await self.cancelled_answer(writer)
        elif u == "FOREVER":
            # Rows without an end, one every `gap` seconds, until a cancel.
            gap = float(words[1])
            writer.write(desc())
            i = 0
            while not self.cancel_now.is_set():
                writer.write(rows(20 if gap == 0 else 1, i))
                i += 1
                await writer.drain()
                await asyncio.sleep(gap)
            await self.cancelled_answer(writer)
        elif u == "FLOWSTALL":
            # A row every `gap` seconds for `secs` seconds, then silence
            # until a cancel comes.
            gap, end = float(words[1]), time.monotonic() + float(words[2])
            writer.write(desc())
            i = 0
            while time.monotonic() < end and not self.cancel_now.is_set():
                writer.write(rows(1, i))
                i += 1
                await writer.drain()
                await asyncio.sleep(gap)
            await self.cancel_now.wait()
            await self.cancelled_answer(writer)
        elif u == "TRICKLE":
            # n1 rows, one each ms, then n2 rows and the 'Z' at once.
            writer.write(desc())
            for i in range(int(words[1])):
                writer.write(rows(1, i))
                await writer.drain()
                await asyncio.sleep(0.001)
            writer.write(rows(int(words[2])) + tag("SELECT") + z())
        elif u == "LOAD":
            await self.load(words[1], reader, writer)
        else:
            writer.write(desc() + row(words[-1]) + tag("SELECT") + z())

    async def load(self, path, reader, writer):
        # The external-table load channel: 'l', pad, name, host version;
        # the client sends its version; format and block size follow. The
        # server reads no file data until a cancel comes.
        writer.write(b"l\xff\xff\xff\xff" + b"\0" * 4 + path.encode() + b"\0"
                     + struct.pack(">i", 1) + struct.pack(">i", 0) + struct.pack(">i", 1 << 20))
        await writer.drain()
        await reader.readexactly(4)                     # the client version
        self.log("load waits")
        await self.cancel_now.wait()
        while True:                                     # read the rest of the file
            status = struct.unpack(">i", await reader.readexactly(4))[0]
            if status != sa._EXTAB_DATA:
                break
            n = struct.unpack(">i", await reader.readexactly(4))[0]
            await reader.readexactly(n)
        await self.cancelled_answer(writer)


class Patch:
    """Set module constants and Connection attributes for one test."""

    def __init__(self, **values):
        self.values = values
        self.old = {}

    def __enter__(self):
        for k, v in self.values.items():
            owner = Connection if hasattr(Connection, k) and not k.startswith("_LATE") else sa
            # vars(), not getattr(): keep a staticmethod as a staticmethod.
            self.old[k] = (owner, vars(owner)[k])
            setattr(owner, k, v)
        return self

    def __exit__(self, *exc):
        for k, (owner, v) in self.old.items():
            setattr(owner, k, v)


def slow_rows(seconds_per_row):
    """The reader decodes slower than the network delivers (CPU work)."""
    real = Connection._take_row

    async def slow(res, r, results, stream, type_error):
        time.sleep(seconds_per_row)
        await real(res, r, results, stream, type_error)
    return Patch(_take_row=staticmethod(slow))


async def never_waits(self):
    return False


def always_probe():
    """Test scaffolding: the hold never sees the reader wait on the server,
    so it always takes the probe path (makes the stream timing exact)."""
    return Patch(_reader_waits=lambda self: False)


async def with_conn(fn):
    nps = FakeNps()
    server = await asyncio.start_server(nps.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, "127.0.0.1", "d", "u")
    conn._text_values = True
    conn.port = port
    conn._backend_key = (PID, KEY)
    try:
        await asyncio.wait_for(fn(conn, nps), 60)
    finally:
        try:
            # A failed test can leave a statement without an end (FOREVER),
            # and close() drains it with no limit. End the server side then.
            await asyncio.wait_for(asyncio.shield(conn.close()), 10)
        except asyncio.TimeoutError:
            if nps.writer is not None:
                nps.writer.transport.abort()
            await conn.close()
        server.close()


async def no_cancel_commit_works(conn, nps, value):
    check(nps.cancels() == [] and conn.cancels_sent == 0,
          f"no cancel request went out: {nps.cancels()}")
    await conn.commit()
    check(nps.committed == [value], f"the INSERT before is committed: {nps.committed}")
    check(not conn._closed, "the connection stays open")


async def t_compiler_cancel_text_is_a_timeout(conn, nps):
    """NPS 11.2 answers a cancel that comes while it compiles the plan
    with another text (measured live for #1051). A sent cancel reads it as
    the cancel answer: 57014. Before, the call raised the raw text with no
    SQLSTATE, so a timeout did not read as a timeout."""
    nps.cancel_text = b"ERROR:  15 : Compiler cancelled during 248441.pln (Terminated (signal 15))\n\0"
    await timeout_57014(conn, "HANG", 0.2, 2.0)
    st = conn.stream("HANG", timeout=0.2)
    try:
        async for _ in st:
            pass
        check(False, "the stream must time out")
    except SmartWireError as e:
        check(e.sqlstate == "57014", f"the stream raises 57014: {e.sqlstate} {e}")
    # With no cancel sent, the same text is a plain server error.
    try:
        await conn.query("HANG_SELF")
        check(False, "the statement must fail")
    except SmartWireError as e:
        check(e.sqlstate != "57014" and "Compiler cancelled" in str(e),
              f"no cancel sent: the server text, not a timeout: {e.sqlstate} {e}")
    check(not conn._closed, "the connection stays open")


# ---- the hold: no cancel after the complete answer -------------------------

async def t_timeout_complete_answer_no_cancel(conn, nps):
    """query_timeout fires while the reader still decodes a complete answer
    in a transaction: no cancel, the rows come back, COMMIT works."""
    with slow_rows(0.00005), Patch(_LATE_CANCEL_MAX_READ=30.0):
        await conn.begin()
        await conn.execute("INSERT 1")
        conn.query_timeout = 0.2
        t = time.monotonic()
        r = await conn.query("BIG 20000")
        dt = time.monotonic() - t
        conn.query_timeout = 0
    check(dt > 0.3, f"the read lasted past the timeout, so the timeout fired: {dt:.2f} s")
    check(len(r.rows) == 20000, f"all rows: {len(r.rows)}")
    await no_cancel_commit_works(conn, nps, 1)


async def t_task_cancel_complete_answer_no_cancel(conn, nps):
    """The #188 path: the caller's task is cancelled (asyncio.wait_for)
    while the reader decodes a complete answer in a transaction."""
    with slow_rows(0.00005), Patch(_LATE_CANCEL_MAX_READ=30.0):
        await conn.begin()
        await conn.execute("INSERT 2")
        try:
            await asyncio.wait_for(conn.query("BIG 20000"), 0.2)
            check(False, "the caller's timeout must fire")
        except asyncio.TimeoutError:
            pass
        await conn._wait_recovery()
    await no_cancel_commit_works(conn, nps, 2)


async def t_stream_complete_answer_no_cancel(conn, nps):
    """A stream timeout while the reader decodes a complete answer in a
    transaction: the rows come, no cancel, COMMIT works."""
    with slow_rows(0.00005), Patch(_LATE_CANCEL_MAX_READ=30.0):
        await conn.begin()
        await conn.execute("INSERT 3")
        got = 0
        async with conn.stream("BIG 20000", fetch_size=10 ** 6, timeout=0.2) as st:
            async for _ in st:
                got += 1
    check(got == 20000, f"all rows: {got}")
    await no_cancel_commit_works(conn, nps, 3)


# ---- the hold: when the cancel goes out ------------------------------------

async def timeout_57014(conn, sql, limit, within):
    conn.query_timeout = limit
    t = time.monotonic()
    try:
        await conn.query(sql)
        check(False, f"{sql}: the statement must time out")
    except SmartWireError as e:
        check(e.sqlstate == "57014", f"{sql}: sqlstate 57014: {e.sqlstate} {e}")
    finally:
        conn.query_timeout = 0
    dt = time.monotonic() - t
    check(dt < within, f"{sql}: the cancel went out in time: {dt:.2f} s (limit {within} s)")
    check(not conn._closed, f"{sql}: the connection stays open")
    r = await conn.query("SELECT 7")
    check(r.rows == [["7"]], f"{sql}: the next statement reads its own answer: {r.rows}")


async def t_reader_waits_sends_at_once(conn, nps):
    """The reader waits on the server at the deadline: the cancel goes out
    at once, with no probe wait (a 2 s probe here would show)."""
    with Patch(_LATE_CANCEL_PROBE=2.0):
        await timeout_57014(conn, "HANG", 0.2, 1.0)
    c = nps.cancels()
    check(len(c) == 1, f"one cancel: {c}")


async def t_probe_finds_no_byte(conn, nps):
    """The reader is busy at the deadline; then the server sends no more
    (the statement runs on). The first probe window with no byte sends
    the cancel; the time and byte bounds are far away."""
    with slow_rows(0.00005), Patch(_LATE_CANCEL_MAX_READ=30.0, _LATE_CANCEL_CAP=60.0):
        await timeout_57014(conn, "PAUSE 20000", 0.2, 20.0)
    check(len(nps.cancels()) == 1, f"one cancel: {nps.cancels()}")


async def t_bytes_bound(conn, nps):
    """The server sends rows without an end: the cancel goes out after
    _LATE_CANCEL_MAX_BYTES of the hold, not at the time bound."""
    with slow_rows(0.00002), Patch(_LATE_CANCEL_MAX_BYTES=512 << 10, _LATE_CANCEL_MAX_READ=30.0,
                                   _LATE_CANCEL_CAP=60.0):
        await timeout_57014(conn, "FOREVER 0", 0.2, 20.0)


async def t_time_bound(conn, nps):
    """The server sends a row every 2 ms (fewer bytes than the byte bound):
    the cancel goes out after _LATE_CANCEL_MAX_READ of the hold."""
    # A long probe window: no gap between the rows may send the cancel.
    with Patch(_LATE_CANCEL_MAX_READ=0.3, _LATE_CANCEL_CAP=60.0,
               _LATE_CANCEL_PROBE=0.1), always_probe():
        await timeout_57014(conn, "FOREVER 0.002", 0.2, 3.0)


async def t_second_cancel_at_once(conn, nps):
    """The first cancel is lost; the server then sends rows. The second
    cancel (at half the drain time) goes out at once: a cancel already
    went out for the statement, so there is nothing to hold."""
    nps.ignore_first = True

    async def hang_then_rows(sql, reader, writer, real=nps.answer):
        if sql != "LOSTCANCEL":
            return await real(sql, reader, writer)
        writer.write(desc())
        while len(nps.cancels()) < 1:
            await asyncio.sleep(0.001)
        i = 0
        while not nps.cancel_now.is_set():
            writer.write(rows(1, i))
            i += 1
            await writer.drain()
            await asyncio.sleep(0.002)
        await nps.cancelled_answer(writer)
    nps.answer = hang_then_rows
    # A long probe window and no wait seen: only the sent first cancel may
    # let the second one go at once.
    with Patch(_DRAIN_SECONDS=1.0, _LATE_CANCEL_MAX_READ=30.0, _LATE_CANCEL_CAP=60.0,
               _LATE_CANCEL_PROBE=0.1), always_probe():
        await timeout_57014(conn, "LOSTCANCEL", 0.2, 3.0)
    c = nps.cancels()
    check(len(c) == 2 and c[1][0] - c[0][0] < 1.0,
          f"two cancels, the second at half the drain time: {c}")


async def t_ext_send_at_once(conn, nps):
    """An external-table load sends a file (the server does not read it):
    the cancel goes out at once, with no probe wait (10 s here)."""
    d = tempfile.mkdtemp()
    path = os.path.join(d, "i1051.dat")
    with open(path, "wb") as f:
        f.write(b"0123456789abcdef" * (2 << 20))     # 32 MiB: more than the socket buffers
    try:
        with Patch(_LATE_CANCEL_PROBE=10.0):
            await timeout_57014(conn, f"LOAD {path}", 0.3, 5.0)
    finally:
        os.unlink(path)
        os.rmdir(d)


# ---- a cancel that crosses the 'Z' ------------------------------------------

def crossing():
    """Test scaffolding for the race: the hold lets every cancel go out at
    once, and the server applies it after the statement ended."""
    async def at_once(self, work, until=None):
        return True
    return Patch(_hold_cancel=at_once)


async def t_late_error_raises_57014(conn, nps):
    """The cancel crosses the 'Z' in a transaction: the driver reads the
    late 'E', raises 57014, marks the transaction failed and keeps the
    connection. COMMIT rolls back and raises; nothing is committed."""
    nps.cancel_delay = 0.15
    with crossing():
        await conn.begin()
        await conn.execute("INSERT 4")
        conn.query_timeout = 0.2
        try:
            await conn.query("QUICK 0.25")
            check(False, "the call must fail: the server aborted the transaction")
        except SmartWireError as e:
            check(e.sqlstate == "57014" and "aborted the open transaction" in str(e),
                  f"57014 that says the transaction is aborted: {e}")
            check(e.results and e.results[0].rows, f"the rows are in e.results: {e.results}")
        conn.query_timeout = 0
    check(conn.transaction_failed and not conn._closed,
          "the transaction is failed and the connection stays open")
    try:
        await conn.commit()
        check(False, "commit() must raise")
    except SmartWireError as e:
        check(e.sqlstate == "40000", f"commit() raises 40000: {e.sqlstate} {e}")
    check("COMMIT" not in nps.sql(), f"no COMMIT was sent: {nps.sql()}")
    check(nps.committed == [], f"nothing is committed: {nps.committed}")
    r = await conn.query("SELECT 8")
    check(r.rows == [["8"]] and not conn._closed, f"the connection is usable: {r.rows}")


async def t_late_error_read_before_next_statement(conn, nps):
    """The late 'E' comes after the drain stopped to wait for it: the next
    statement (here COMMIT) reads it first. Before #1051, the #739 check
    closed the connection and COMMIT raised an unknown outcome (08007)."""
    nps.cancel_delay = 0.15

    async def none(self):
        return None
    with crossing(), Patch(_read_late_cancel=none):
        await conn.begin()
        await conn.execute("INSERT 5")
        conn.query_timeout = 0.2
        r = await conn.query("QUICK 0.25")
        conn.query_timeout = 0
        check(r.rows, f"the statement ended by itself: {r.rows}")
    check(("late E" in [e[1] for e in nps.events]), f"the server sent a late E: {nps.events}")
    try:
        await conn.commit()
        check(False, "commit() must raise")
    except SmartWireError as e:
        check(e.sqlstate == "40000", f"commit() raises 40000, never 08007: {e.sqlstate} {e}")
    check(not conn._closed, "the connection stays open")
    check(nps.committed == [], f"nothing is committed: {nps.committed}")
    r = await conn.query("SELECT 9")
    check(r.rows == [["9"]], f"the connection is usable: {r.rows}")


# ---- the wall-clock cap (the Go review) -------------------------------------

async def t_late_error_still_on_the_network(conn, nps):
    # A cancel went out, the statement ended without an error, and no path
    # waited for the late answer (a send that failed after its write). The
    # late 'E' arrives 0.1 s after the server closed the cancel socket. The
    # next statement must wait for it: before, COMMIT went out at once, the
    # server answered it for the aborted transaction, and the driver
    # reported a commit that never happened.
    nps.late_delay = 0.1
    await conn.begin()
    await conn.execute("INSERT 5")
    await conn._send_cancel()          # reaches the session idle in the transaction
    check(conn._late_unread, "the driver knows that a late answer can come")
    try:
        await conn.commit()
        check(False, "commit() of the aborted transaction reported success")
    except SmartWireError as e:
        check(e.sqlstate == "40000", f"commit() raises 40000 (rolled back): {e.sqlstate} {e}")
    check(nps.committed == [], f"nothing is committed: {nps.committed}")
    check(not conn._closed, "the connection stays open")
    check((await conn.query("SELECT 7")).rows == [["7"]], "the next statement reads its own answer")
    # Outside a transaction NPS sends nothing: no wait at the next statement.
    await conn._send_cancel()
    t0 = time.monotonic()
    check((await conn.query("SELECT 8")).rows == [["8"]], "a statement after a cancel outside a transaction")
    check(time.monotonic() - t0 < 0.3, "no wait for a late answer outside a transaction")


async def stream_open(conn, sql):
    st = conn.stream(sql, fetch_size=5, timeout=0.001)
    return st, st.__aiter__()


async def t_cap_slow_consumer(conn, nps):
    """A caller that works slowly on each row of a still-running answer
    never waits for the server, so the hold bounds never pass. The cap
    timer sends the cancel; the stream raises 57014."""
    t = time.monotonic()
    with always_probe(), Patch(_LATE_CANCEL_CAP=0.3, _LATE_CANCEL_MAX_READ=30.0,
                               _LATE_CANCEL_MAX_BYTES=1 << 40, _LATE_CANCEL_PROBE=0.25):
        st, it = await stream_open(conn, "FOREVER 0.002")
        try:
            # The first rows fast: the caller waits for the server, the
            # timeout passes, and a hold starts (the rows keep coming).
            for _ in range(30):
                await it.__anext__()
            while True:                        # then slow work on each row
                await it.__anext__()
                await asyncio.sleep(0.01)
        except SmartWireError as e:
            check(e.sqlstate == "57014", f"the stream raises 57014: {e.sqlstate} {e}")
        finally:
            await st.aclose()
    c = nps.cancels()
    check(len(c) == 1 and c[0][0] >= 0.25, f"one cancel, at the cap: {c}")
    check(time.monotonic() - t < 5, "the stream ended soon after the cap")
    r = await conn.query("SELECT 1")
    check(r.rows == [["1"]] and not conn._closed, f"the connection is usable: {r.rows}")


async def t_cap_idle_consumer(conn, nps):
    """A caller that stops reading (and does not close the stream) gets
    the held cancel at the cap: a timer sends it, not the caller."""
    with always_probe(), Patch(_LATE_CANCEL_CAP=0.5, _LATE_CANCEL_MAX_READ=30.0,
                               _LATE_CANCEL_MAX_BYTES=1 << 40, _LATE_CANCEL_PROBE=0.25):
        st, it = await stream_open(conn, "FOREVER 0.001")
        try:
            for _ in range(30):
                await it.__anext__()
            t = time.monotonic() - nps.t0
            await asyncio.sleep(1.5)          # the caller is idle
            c = nps.cancels()
            check(len(c) == 1 and t < c[0][0] < t + 1.0,
                  f"the cap sent the cancel while the caller was idle: {c} (idle from {t:.2f})")
            while True:
                await it.__anext__()
        except SmartWireError as e:
            check(e.sqlstate == "57014", f"the stream raises 57014: {e.sqlstate} {e}")
        finally:
            await st.aclose()
    r = await conn.query("SELECT 2")
    check(r.rows == [["2"]] and not conn._closed, f"the connection is usable: {r.rows}")


async def t_held_cancel_goes_out_before_a_drain_close(conn, nps):
    """The timeout of a stream holds a cancel. The caller then closes the
    stream early, and the server goes silent: the drain ends at
    drain_timeout and the socket closes. The held cancel must go out before
    that close (a close mid-query restarts NPS 7.2)."""
    conn._drain_timeout = 0.3
    with always_probe(), Patch(_LATE_CANCEL_CAP=30.0, _LATE_CANCEL_MAX_READ=30.0,
                               _LATE_CANCEL_MAX_BYTES=1 << 40, _LATE_CANCEL_PROBE=0.25):
        st, it = await stream_open(conn, "FLOWSTALL 0.002 0.4")
        for _ in range(30):
            await it.__anext__()
        check(conn._cap_timer is not None, "the timeout of the stream holds a cancel")
        try:
            await st.aclose()
            check(False, "a drain that ends at drain_timeout must raise")
        except SmartWireError as e:
            check(e.sqlstate == "08006", f"the drain error: {e.sqlstate} {e}")
    kinds = [e[1] for e in nps.events if e[1] in ("cancel", "eof")]
    check(kinds[:1] == ["cancel"], f"the held cancel went out before the socket closed: {kinds}")
    check(conn._closed, "the connection is closed, as the error says")


async def t_cap_crosses_complete_answer(conn, nps, rows_after=3000, row_pause=0.0):
    """The cap cancel goes out while the complete answer waits in the
    buffers of an idle caller (in a transaction). The late 'E' makes it
    visible: 57014, the transaction is failed, the connection stays."""
    with always_probe(), Patch(_LATE_CANCEL_CAP=0.5, _LATE_CANCEL_MAX_READ=30.0,
                               _LATE_CANCEL_PROBE=0.25):
        await conn.begin()
        await conn.execute("INSERT 6")
        st, it = await stream_open(conn, f"TRICKLE 40 {rows_after}")
        try:
            for _ in range(41):
                await it.__anext__()
            await asyncio.sleep(1.5)          # the caller is idle; the 'Z' is in the buffers
            check(len(nps.cancels()) == 1, f"the cap sent the cancel: {nps.cancels()}")
            while True:
                await it.__anext__()
                if row_pause:
                    await asyncio.sleep(row_pause)
        except SmartWireError as e:
            check(e.sqlstate == "57014" and "aborted the open transaction" in str(e),
                  f"57014 that says the transaction is aborted: {e}")
        finally:
            await st.aclose()
    check(conn.transaction_failed and not conn._closed,
          "the transaction is failed and the connection stays open")
    try:
        await conn.commit()
        check(False, "commit() must raise")
    except SmartWireError as e:
        check(e.sqlstate == "40000", f"commit() raises 40000: {e}")
    check(nps.committed == [], f"nothing is committed: {nps.committed}")


async def t_cap_crosses_reader_ahead(conn, nps):
    """As above, but the caller reads slowly after the idle time, so the
    reader reads the 'Z' before the caller needs to wait: the end of the
    stream reads the late 'E' and raises 57014 (never a plain end)."""
    await t_cap_crosses_complete_answer(conn, nps, rows_after=300, row_pause=0.002)


TESTS = [t_timeout_complete_answer_no_cancel, t_task_cancel_complete_answer_no_cancel,
         t_stream_complete_answer_no_cancel, t_reader_waits_sends_at_once, t_compiler_cancel_text_is_a_timeout,
         t_probe_finds_no_byte, t_bytes_bound, t_time_bound, t_second_cancel_at_once,
         t_ext_send_at_once, t_late_error_raises_57014,
         t_late_error_read_before_next_statement, t_late_error_still_on_the_network, t_cap_slow_consumer, t_cap_idle_consumer,
         t_held_cancel_goes_out_before_a_drain_close,
         t_cap_crosses_complete_answer, t_cap_crosses_reader_ahead]


async def main():
    only = sys.argv[1:]
    failed = 0
    for t in TESTS:
        if only and t.__name__ not in only:
            continue
        try:
            await with_conn(t)
            print(f"ok {t.__name__}")
        except Exception as e:
            failed += 1
            print(f"FAIL {t.__name__}: {type(e).__name__}: {e}")
    if failed:
        raise SystemExit(f"[FAIL] late_cancel_1051_test: {failed} test(s) failed")
    print(f"[OK] late_cancel_1051_test: {checks} checks passed")


if __name__ == "__main__":
    asyncio.run(main())
