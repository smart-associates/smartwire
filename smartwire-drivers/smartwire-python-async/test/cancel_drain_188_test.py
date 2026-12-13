"""Regression tests for issue #188: cancel and drain before closing.

NPS 7.2 aborts the backend and restarts the whole system when a client
closes its socket while a query runs. On a cancel or a timeout the driver
must therefore: 1. send the NPS CancelRequest (a new connection, 16 bytes:
int32 16, int32 80877102, int32 pid, int32 key from BackendKeyData);
2. read the answer to 'Z' for a bounded time; 3. close only if that fails.
A protocol or decode error still closes at once.

The fake server answers "HANG" only after a CancelRequest with the right
key arrives ("Query was cancelled.", as NPS 7.2 and 11.2 answer), and
records the order of events: the test proves that no socket closes before
the drain. Plain-script convention (no pytest).

Run: python3 test/cancel_drain_188_test.py
"""
import asyncio
import os
import struct
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import smartwire_async  # noqa: E402
from smartwire_async import Connection, SmartWireError  # noqa: E402

checks = 0
PID, KEY = 4242, -559038737


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


def frame(ch, body=None):
    out = ch.encode() + b"\xff\xff\xff\xff"
    if body is not None:
        out += struct.pack(">i", len(body)) + body
    return out


def z():
    return frame("Z", b"")


def tag(t):
    return frame("C", t.encode() + b"\0")


def select(value):
    t = struct.pack(">h", 1) + b"x\0" + struct.pack(">ihib", 23, 4, -1, 0)
    v = value.encode()
    return frame("T", t) + frame("D", b"\x80" + struct.pack(">i", len(v) + 4) + v) + tag("SELECT")


class FakeNps:
    def __init__(self):
        self.events = []          # ("sql", text) / ("cancel", pid, key) / ("eof",)
        self.cancelled = asyncio.Event()
        self.ignore_cancel = False
        self.ignore_first_cancel = False   # a lost cancel: obey only the second
        self.late_cancel = False     # apply the cancel late, as a busy server can
        self.pending_cancel = False
        self.hang_rollback = False
        self.slow_begin = False      # BEGIN answers after 0.3 s
        self.hang_seconds = 30       # HANG answers "late" after this with no cancel

    async def serve(self, reader, writer):
        try:
            first = await reader.readexactly(1)
            if first == b"\0":    # a CancelRequest starts with int32 16
                rest = await reader.readexactly(15)
                length, code, pid, key = struct.unpack(">iiii", first + rest)
                check(length == 16 and code == 80877102, f"CancelRequest header: {length} {code}")
                self.events.append(("cancel", pid, key))
                lost = self.ignore_first_cancel and sum(e[0] == "cancel" for e in self.events) == 1
                if (pid, key) == (PID, KEY) and not self.ignore_cancel and not lost:
                    self.cancelled.set()
                if self.late_cancel:
                    # The cancel is still in progress for 0.3 s; a statement
                    # that arrives in that time is cancelled. The server
                    # closes the cancel socket when it is done.
                    self.pending_cancel = True
                    await asyncio.sleep(0.3)
                    self.pending_cancel = False
                    self.events.append(("cancel done",))
                return
            await reader.readexactly(4)
            while True:
                sql = (await reader.readuntil(b"\0"))[:-1].decode()
                self.events.append(("sql", sql))
                u = sql.upper()
                if self.pending_cancel:
                    writer.write(frame("E", b"ERROR:  Query was cancelled.\n\0") + z())
                elif u == "QUICK":   # ends by itself just after the caller's timeout
                    await asyncio.sleep(0.15)
                    writer.write(select("quick") + z())
                elif u == "BEGIN" and self.slow_begin:
                    await asyncio.sleep(0.3)
                    writer.write(tag(u) + z())
                elif u == "ROLLBACK" and self.hang_rollback:
                    await asyncio.sleep(30)
                elif u == "HANG":
                    self.cancelled.clear()
                    try:
                        await asyncio.wait_for(self.cancelled.wait(), self.hang_seconds)
                        writer.write(frame("E", b"ERROR:  Query was cancelled.\n\0") + z())
                    except asyncio.TimeoutError:
                        writer.write(select("late") + z())
                elif u == "BADUTF":
                    # A decode error that loses the stream position: a dbos
                    # tuple with no descriptor. (#997: a value that is not
                    # UTF-8 is now an in-step data error, so it cannot serve
                    # here any more.)
                    t = struct.pack(">h", 1) + b"c\0" + struct.pack(">ihib", 23, 4, -1, 0)
                    writer.write(frame("T", t) + frame("Y", b"\0" * 8) + tag("SELECT") + z())
                elif u in ("BEGIN", "COMMIT", "ROLLBACK"):
                    writer.write(tag(u) + z())
                elif u.startswith("SELECT "):
                    writer.write(select(sql.split()[1]) + z())
                else:
                    writer.write(tag("INSERT 0 1") + z())
                await writer.drain()
                head = await reader.readexactly(5)
                assert head == b"P\xff\xff\xff\xff", head
        except (asyncio.IncompleteReadError, ConnectionError):
            self.events.append(("eof",))
        finally:
            writer.close()


async def with_conn(fn, key=True, host="127.0.0.1"):
    nps = FakeNps()
    server = await asyncio.start_server(nps.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, host, "SWTEST", "test-user")
    conn._text_values = True   # #453: these tests check the protocol, not types
    conn.port = port
    if key:
        conn._backend_key = (PID, KEY)
    try:
        await asyncio.wait_for(fn(conn, nps), 40)
    finally:
        await conn.close()
        server.close()
        await server.wait_closed()


async def timed_out(conn, sql, after=0.2):
    t = time.monotonic()
    try:
        await asyncio.wait_for(conn.query(sql), after)
        check(False, f"{sql}: the timeout must fire")
    except asyncio.TimeoutError:
        pass
    return time.monotonic() - t


async def t_cancel_request_then_drain(conn, nps):
    dt = await timed_out(conn, "HANG")
    check(dt < 0.5, f"the caller gets the timeout at once: {dt:.2f} s")
    r = await conn.query("SELECT 42")
    check(r.rows == [["42"]], f"the next query gets its own answer: {r.rows}")
    check(("cancel", PID, KEY) in nps.events, f"a CancelRequest with the session key: {nps.events}")
    check(nps.events.index(("cancel", PID, KEY)) < nps.events.index(("sql", "SELECT 42")),
          "the cancel request comes before the next statement")
    check(not conn._closed and ("eof",) not in nps.events[:-1], "the connection stays open")


async def t_busy_until_drained(conn, nps):
    await timed_out(conn, "HANG")
    check(conn._busy, "the connection is busy while it drains")
    task = asyncio.ensure_future(conn.query("SELECT 7"))
    r = await task
    check(r.rows == [["7"]], "a call after the cancel waits for the drain, then runs")


async def t_drain_timeout_closes(conn, nps):
    nps.ignore_cancel = True
    old = smartwire_async._DRAIN_SECONDS
    smartwire_async._DRAIN_SECONDS = 0.5
    try:
        await timed_out(conn, "HANG")
        try:
            await conn.query("SELECT 42")
            check(False, "after a failed drain the connection must be closed")
        except SmartWireError as e:
            check("closed" in str(e), f"says closed: {e}")
        check(("cancel", PID, KEY) in nps.events, "the cancel request was sent before the close")
        check(not conn.in_transaction, "flags cleared")
    finally:
        smartwire_async._DRAIN_SECONDS = old


async def t_no_key_drains(conn, nps):
    # No BackendKeyData: no cancel request; the drain reads the answer.
    # #978 review M1 (docs/session-settings.md 9.10 step 3): only a sent
    # cancel starts the drain deadline. With no cancel the statement runs
    # on, and the driver reads its answer to the end: a close at a deadline
    # would close the socket mid-query, and NPS 7.2 restarts.
    old = smartwire_async._DRAIN_SECONDS
    smartwire_async._DRAIN_SECONDS = 0.5
    nps.hang_seconds = 1.5
    try:
        await timed_out(conn, "HANG")
        r = await conn.query("SELECT 1")      # waits for the drain
        check(r.rows == [["1"]], f"the next statement reads its own answer: {r.rows}")
        check(not any(e[0] == "cancel" for e in nps.events), "no cancel request without a key")
        check(("eof",) not in nps.events and not conn._closed,
              f"no close mid-query: {nps.events}")
    finally:
        smartwire_async._DRAIN_SECONDS = old


async def t_close_during_query(conn, nps):
    task = asyncio.ensure_future(conn.query("HANG"))
    await asyncio.sleep(0.1)
    await conn.close()
    try:
        await task
        check(False, "the running statement must end with an error")
    except SmartWireError as e:
        check("cancelled" in str(e), f"the running statement is cancelled: {e}")
    check(("cancel", PID, KEY) in nps.events, "close() sends the cancel request first")
    check(conn._closed, "then closes")


async def t_transaction_block_cancel(conn, nps):
    async def body():
        async with conn.transaction():
            await conn.query("HANG")
    try:
        await asyncio.wait_for(body(), 0.2)
    except asyncio.TimeoutError:
        pass
    r = await conn.query("SELECT 5")
    check(r.rows == [["5"]], "in step after the cancelled block")
    sqls = [e[1] for e in nps.events if e[0] == "sql"]
    check(sqls[-2] == "ROLLBACK" and not conn.in_transaction, f"the block is rolled back: {sqls}")


async def t_transaction_block_task_cancel(conn, nps):
    # TRANSACTION GUARD RULE (review of go #1113): a task cancel inside the
    # block, while a statement runs. The driver's own ROLLBACK after the
    # drain must never meet the COMMIT/ROLLBACK guard of the block.
    async def body():
        async with conn.transaction():
            await conn.query("HANG")
    task = asyncio.ensure_future(body())
    while ("sql", "HANG") not in nps.events:
        await asyncio.sleep(0.005)
    task.cancel()
    try:
        await task
        check(False, "the block must end with CancelledError")
    except asyncio.CancelledError:
        pass
    await conn._wait_recovery()
    sqls = [e[1] for e in nps.events if e[0] == "sql"]
    check(sqls[-1] == "ROLLBACK", f"the driver sent its ROLLBACK: {sqls}")
    check(not conn._closed and not conn.in_transaction and not conn._tx_block,
          "the connection is usable and no transaction is open")
    r = await conn.query("SELECT 6")
    check(r.rows == [["6"]], "in step after the cancelled block")


async def t_new_block_while_the_rollback_drains(conn, nps):
    # TRANSACTION GUARD RULE (review of go #1113): block A is cancelled
    # during its BEGIN. The drain task reads the late BEGIN and then sends
    # the driver's own ROLLBACK. Block B starts before the drain ends, so
    # the guard flag of a block is set when that ROLLBACK goes out. The
    # ROLLBACK must never meet the guard: else A's transaction stays open,
    # and B runs inside it.
    nps.slow_begin = True

    async def block_a():
        async with conn.transaction():
            check(False, "block A must not run")
    task = asyncio.ensure_future(block_a())
    while ("sql", "BEGIN") not in nps.events:
        await asyncio.sleep(0.005)
    task.cancel()
    try:
        await task
        check(False, "block A must end with CancelledError")
    except asyncio.CancelledError:
        pass
    nps.slow_begin = False
    check(conn._recovery is not None and not conn._recovery.done(),
          "the drain of A's BEGIN still runs when block B starts")
    async with conn.transaction():
        r = await conn.query("SELECT 9")
        check(r.rows == [["9"]], "block B runs")
    sqls = [e[1] for e in nps.events if e[0] == "sql"]
    check(sqls == ["BEGIN", "ROLLBACK", "BEGIN", "SELECT 9", "COMMIT"],
          f"A is rolled back before B begins: {sqls}")
    check(not conn._closed and not conn.in_transaction and not conn._tx_block,
          "the connection is usable and no transaction is open")


async def t_transaction_block_cancel_outside_a_statement(conn, nps):
    # The cancel lands while the block awaits other code (no drain): the
    # block rolls back itself, and the guard must not refuse it.
    async def body():
        async with conn.transaction():
            await conn.query("SELECT 1")
            await asyncio.sleep(30)
    task = asyncio.ensure_future(body())
    while ("sql", "SELECT 1") not in nps.events:
        await asyncio.sleep(0.005)
    await asyncio.sleep(0.05)
    task.cancel()
    try:
        await task
        check(False, "the block must end with CancelledError")
    except asyncio.CancelledError:
        pass
    sqls = [e[1] for e in nps.events if e[0] == "sql"]
    check(sqls == ["BEGIN", "SELECT 1", "ROLLBACK"], f"the driver sent its ROLLBACK: {sqls}")
    check(not conn._closed and not conn.in_transaction, "the connection is usable")
    r = await conn.query("SELECT 7")
    check(r.rows == [["7"]], "in step after the cancelled block")


async def t_transaction_block_query_timeout(conn, nps):
    # query_timeout fires inside the block (57014): the block rolls back,
    # and the connection stays usable.
    conn._query_timeout = 0.2
    try:
        try:
            async with conn.transaction():
                await conn.query("HANG")
            check(False, "the timeout must raise")
        except SmartWireError as e:
            check(e.sqlstate == "57014", f"57014: {e.sqlstate} {e}")
    finally:
        conn._query_timeout = 0
    sqls = [e[1] for e in nps.events if e[0] == "sql"]
    check(sqls[-1] == "ROLLBACK", f"the driver sent its ROLLBACK: {sqls}")
    check(not conn._closed and not conn.in_transaction, "the connection is usable")
    r = await conn.query("SELECT 8")
    check(r.rows == [["8"]], "in step after the timeout")


async def t_protocol_error_closes_at_once(conn, nps):
    try:
        await conn.query("BADUTF")
        check(False, "bad UTF-8 must raise")
    except Exception:
        pass
    check(conn._closed, "a decode error closes at once")
    check(not any(e[0] == "cancel" for e in nps.events), "no cancel request for a decode error")


async def t_lost_cancel(conn, nps):
    # The server ignores the first cancel (it was lost). At half the drain
    # deadline the driver sends it again; the second is obeyed, so the
    # connection stays open and never closes mid-query.
    nps.ignore_first_cancel = True
    old = smartwire_async._DRAIN_SECONDS
    smartwire_async._DRAIN_SECONDS = 1.0
    try:
        await timed_out(conn, "HANG")
        r = await conn.query("SELECT 42")
        check(r.rows == [["42"]], f"the next query gets its own answer: {r.rows}")
        check(sum(e[0] == "cancel" for e in nps.events) == 2, f"two cancel requests: {nps.events}")
        check(not conn._closed, "the connection stays open")
    finally:
        smartwire_async._DRAIN_SECONDS = old


async def t_cancel_dials_peer(conn, nps):
    old = smartwire_async._DRAIN_SECONDS
    smartwire_async._DRAIN_SECONDS = 1.0
    try:
        await timed_out(conn, "HANG")
        r = await conn.query("SELECT 42")
        check(r.rows == [["42"]], f"in step after the cancel: {r.rows}")
        check(("cancel", PID, KEY) in nps.events, f"the cancel reached the peer address: {nps.events}")
    finally:
        smartwire_async._DRAIN_SECONDS = old


async def t_late_cancel(conn, nps):
    # The timeout fires while QUICK ends by itself. The cancel request must
    # not cancel the NEXT statement: the driver reads the cancel socket to
    # its end (the server is done) before the next statement may run.
    nps.late_cancel = True
    await timed_out(conn, "QUICK", 0.1)
    r = await conn.query("SELECT 42")
    check(r.rows == [["42"]], f"the next statement gets its own answer: {r.rows}")
    check(nps.events.index(("cancel done",)) < nps.events.index(("sql", "SELECT 42")),
          f"the next statement waits for the cancel to end: {nps.events}")


async def t_cancel_after_begin_completed(conn, nps):
    # A cancel that lands in the same step as BEGIN's 'Z': no drain runs,
    # but the transaction is open. transaction() must roll it back.
    real_begin = conn.begin

    async def begin_then_cancelled():
        await real_begin()
        raise asyncio.CancelledError()
    conn.begin = begin_then_cancelled
    try:
        async with conn.transaction():
            check(False, "the block must not run")
    except asyncio.CancelledError:
        pass
    sqls = [e[1] for e in nps.events if e[0] == "sql"]
    check(sqls == ["BEGIN", "ROLLBACK"] and not conn.in_transaction, f"rolled back: {sqls}")


async def t_recovery_rollback_deadline(conn, nps):
    # The ROLLBACK after a cancelled transaction() block has a deadline.
    nps.hang_rollback = True
    old = smartwire_async._DRAIN_SECONDS
    smartwire_async._DRAIN_SECONDS = 0.5

    async def body():
        async with conn.transaction():
            await conn.query("HANG")
    try:
        try:
            await asyncio.wait_for(body(), 0.2)
        except asyncio.TimeoutError:
            pass
        try:
            await asyncio.wait_for(conn.query("SELECT 1"), 5)
            check(False, "a ROLLBACK that does not end closes the connection")
        except SmartWireError as e:
            check("closed" in str(e), str(e))
        except asyncio.TimeoutError:
            check(False, "the recovery ROLLBACK has no deadline")
        check(not conn.in_transaction, "flags cleared")
    finally:
        smartwire_async._DRAIN_SECONDS = old


async def main():
    tests = [(t_lost_cancel, True), (t_cancel_dials_peer, True),
             (t_late_cancel, True), (t_cancel_after_begin_completed, True),
             (t_recovery_rollback_deadline, True),
             (t_cancel_request_then_drain, True), (t_busy_until_drained, True),
             (t_drain_timeout_closes, True), (t_no_key_drains, False),
             (t_close_during_query, True), (t_transaction_block_cancel, True),
             (t_transaction_block_task_cancel, True),
             (t_new_block_while_the_rollback_drains, True),
             (t_transaction_block_cancel_outside_a_statement, True),
             (t_transaction_block_query_timeout, True),
             (t_protocol_error_closes_at_once, True)]
    failed = 0
    only = sys.argv[1:]
    for t, key in tests:
        if only and t.__name__ not in only:
            continue
        try:
            # t_cancel_dials_peer: a host name that does not resolve; the
            # cancel must dial the connected peer address instead.
            host = "cancel-peer.invalid" if t is t_cancel_dials_peer else "127.0.0.1"
            await with_conn(t, key, host)
            print(f"ok {t.__name__}")
        except Exception as e:
            failed += 1
            print(f"FAIL {t.__name__}: {type(e).__name__}: {e}")
    if failed:
        raise SystemExit(f"[FAIL] cancel_drain_188_test: {failed} test(s) failed")
    print(f"[OK] cancel_drain_188_test: {checks} checks passed")


if __name__ == "__main__":
    asyncio.run(main())
