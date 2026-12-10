"""Regression tests for issue #816: a SELECT result can stream.

Before the fix, query() read the whole result into memory, so 1M rows
cost about 138 MB. conn.stream(sql) must give the rows as the caller reads
them, with a bounded buffer. The rules (owner, 2026-12-09, and the wave-1
reviews):
  - an early close never cancels (owner decision): it reads the rest and
    drops it; it never closes the socket mid-answer (NPS 7.2 restarts,
    #188); a silent server ends the drain at the grace time;
  - a second call while a stream is open fails with "connection busy";
  - a task cancel during a stream cancels and drains;
  - the timeout counts only the time spent waiting for the server: a slow
    consumer reads every row, a real server stall gives 57014;
  - a network fault mid-stream raises SmartWireError and closes the
    connection; a hostile frame (#739) still closes it.
The fake server applies a CancelRequest that carries the session key.

Run: python3 test/stream_816_test.py
"""
import asyncio
import gc
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import time  # noqa: E402

import smartwire_async  # noqa: E402
from smartwire_async import Connection, SmartWireError  # noqa: E402

checks = 0
PID, KEY = 816, 4242


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


def frame(ch, body):
    return ch.encode() + b"\xff\xff\xff\xff" + struct.pack(">i", len(body)) + body


DESC = frame("T", struct.pack(">h", 1) + b"x\0" + struct.pack(">ihib", 20, 8, -1, 0))


def row(i):
    v = str(i).encode()
    return frame("D", b"\x80" + struct.pack(">i", len(v) + 4) + v)


def z():
    return frame("Z", b"")


def cancelled():
    return frame("E", b"ERROR:  Query was cancelled.\n\0") + z()


class FakeNps:
    def __init__(self):
        self.events = []
        self.cancel = asyncio.Event()

    async def rows(self, writer, n, start=0):
        """Write n rows in chunks; stop early when a cancel came. True when
        all rows went out."""
        for lo in range(start, start + n, 500):
            if self.cancel.is_set():
                return False
            writer.write(b"".join(row(i) for i in range(lo, min(lo + 500, start + n))))
            await writer.drain()
        return True

    async def serve(self, reader, writer):
        try:
            first = await reader.readexactly(1)
            if first == b"\0":                       # CancelRequest
                _, _, pid, key = struct.unpack(">iiii", first + await reader.readexactly(15))
                self.events.append(("cancel", pid, key))
                if (pid, key) == (PID, KEY):
                    self.cancel.set()
                return
            await reader.readexactly(4)
            while True:
                sql = (await reader.readuntil(b"\0"))[:-1].decode()
                self.events.append(("sql", sql))
                self.cancel.clear()
                word, _, arg = sql.partition(" ")
                n = int(arg) if arg.isdigit() else 0
                if word in ("BEGIN", "ROLLBACK", "COMMIT"):
                    writer.write(frame("C", word.encode() + b"\0") + z())
                elif word == "ROWS":
                    writer.write(DESC)
                    if await self.rows(writer, n):
                        writer.write(frame("C", b"SELECT\0") + z())
                    else:
                        writer.write(cancelled())
                elif word == "PACED":                # #856: 100 rows each 10 ms until a cancel
                    writer.write(DESC)
                    for lo in range(0, n, 100):
                        if self.cancel.is_set():
                            break
                        writer.write(b"".join(row(i) for i in range(lo, min(lo + 100, n))))
                        await writer.drain()
                        await asyncio.sleep(0.01)
                    writer.write(cancelled() if self.cancel.is_set() else frame("C", b"SELECT\0") + z())
                elif word == "STALL":                # n rows, then silence until a cancel
                    writer.write(DESC)
                    await self.rows(writer, n)
                    await asyncio.wait_for(self.cancel.wait(), 30)
                    writer.write(cancelled())
                elif word == "DEAF":                 # n rows, then silence; ignores a cancel
                    writer.write(DESC)
                    await self.rows(writer, n)
                    await writer.drain()
                    await asyncio.sleep(30)
                elif word == "NOTICES":              # 5 rows, then notices only, then the end
                    writer.write(DESC)
                    await self.rows(writer, 5)
                    for _ in range(8):
                        await asyncio.sleep(0.2)
                        writer.write(frame("N", b"NOTICE:  still working\n\0"))
                        await writer.drain()
                    writer.write(frame("C", b"SELECT\0") + z())
                elif word == "SORT":                 # silent for 1 s (a sort), then rows
                    await asyncio.sleep(1.0)
                    writer.write(DESC)
                    await self.rows(writer, 100)
                    writer.write(frame("C", b"SELECT\0") + z())
                elif word == "SLOWROWS":             # n rows, 50 ms apart
                    writer.write(DESC)
                    for i in range(n):
                        writer.write(row(i))
                        await writer.drain()
                        await asyncio.sleep(0.05)
                    writer.write(frame("C", b"SELECT\0") + z())
                elif word == "DROP":                 # n rows, then the link dies
                    writer.write(DESC)
                    await self.rows(writer, n)
                    await writer.drain()
                    writer.transport.abort()
                    return
                elif word == "BAD":                  # #739: a row longer than its body
                    writer.write(DESC + row(1) + frame("D", b"\x80" + struct.pack(">i", 99) + b"1"))
                    writer.write(frame("C", b"SELECT\0") + z())
                elif word == "ERR":                  # n rows, then a server error
                    writer.write(DESC)
                    await self.rows(writer, n)
                    writer.write(frame("E", b"ERROR:  Divide by 0\n\0") + z())
                elif word == "TWO":
                    writer.write(DESC + row(1) + frame("C", b"SELECT\0")
                                 + DESC + row(2) + frame("C", b"SELECT\0") + z())
                else:
                    writer.write(DESC + row(7) + frame("C", b"SELECT\0") + z())
                await writer.drain()
                await reader.readexactly(5)
        except (asyncio.IncompleteReadError, ConnectionError, asyncio.TimeoutError):
            self.events.append(("eof",))
        finally:
            writer.close()


async def with_conn(fn):
    nps = FakeNps()
    server = await asyncio.start_server(nps.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, "127.0.0.1", "SWTEST", "u")
    conn._text_values = True
    conn.port = port
    conn._backend_key = (PID, KEY)
    try:
        await asyncio.wait_for(fn(conn, nps), 30)
    finally:
        await conn.close()
        server.close()
    print(f"  ok {fn.__name__}")


def ncancels(nps):
    return sum(e[0] == "cancel" for e in nps.events)


async def t_reads_all_rows(conn, nps):
    got = []
    async with conn.stream("ROWS 12345") as s:
        async for r in s:
            got.append(r[0])
    check(got == [str(i) for i in range(12345)], f"every row in order: {len(got)}")
    check(s.columns == [("x", 20)], f"columns: {s.columns}")
    check(s.result is not None and s.result.command_tag == "SELECT", "the command tag is kept")
    check(s.result.rows == [], "the stream keeps no rows in its Result")
    r = await conn.query("ONE")
    check(r.rows == [["7"]], "the connection is free after the stream")


async def t_plain_async_for(conn, nps):
    n = 0
    async for _ in conn.stream("ROWS 3000"):
        n += 1
    check(n == 3000, f"async for without a context reads every row: {n}")
    check((await conn.query("ONE")).rows == [["7"]], "the connection is free at the end")


async def t_bounded_buffer(conn, nps):
    async with conn.stream("ROWS 200000", fetch_size=1000) as s:
        await s.__anext__()
        await asyncio.sleep(0.5)        # the reader runs ahead as far as it may
        held = s._buffered()
        check(held <= 3 * 1000, f"the driver holds at most three batches, not the result: {held}")
        n = 1
        async for _ in s:
            n += 1
    check(n == 200000, f"every row: {n}")


async def t_early_close_drains_no_cancel(conn, nps):
    async with conn.stream("ROWS 100000") as s:
        for _ in range(10):
            await s.__anext__()
    check(ncancels(nps) == 0, f"owner rule: an early close sends no cancel: {nps.events}")
    check(("eof",) not in nps.events, "the socket stays open (#188)")
    check((await conn.query("ONE")).rows == [["7"]], "the next query gets its own answer")


async def t_early_close_in_tx_drains(conn, nps):
    await conn.begin()
    async with conn.stream("ROWS 20000") as s:
        for _ in range(10):
            await s.__anext__()
    check(ncancels(nps) == 0, "inside a transaction the early close sends no cancel")
    check(conn.in_transaction and not conn.transaction_failed, "the transaction stays open and good")
    check((await conn.query("ONE")).rows == [["7"]], "the next query gets its own answer")
    await conn.rollback()


async def t_busy_while_open(conn, nps):
    async with conn.stream("ROWS 50000") as s:
        await s.__anext__()
        try:
            await conn.query("ONE")
            check(False, "a query while a stream is open must fail")
        except SmartWireError as e:
            check("busy" in str(e) and "stream" in str(e), f"says busy, names the stream: {e}")
        try:
            async with conn.stream("ROWS 1"):
                pass
            check(False, "a second stream must fail")
        except SmartWireError as e:
            check("busy" in str(e), f"second stream: {e}")
    check((await conn.query("ONE")).rows == [["7"]], "free after the close")


async def t_task_cancel(conn, nps):
    async def consume():
        async with conn.stream("STALL 20") as s:
            async for _ in s:
                pass
    task = asyncio.ensure_future(consume())
    await asyncio.sleep(0.3)
    task.cancel()
    try:
        await task
    except asyncio.CancelledError:
        pass
    check((await conn.query("ONE")).rows == [["7"]], "after a task cancel the next query works")
    check(ncancels(nps) == 1, f"the task cancel sent one cancel: {nps.events}")
    check(("eof",) not in nps.events and not conn._closed, "the socket stays open (#188)")


async def t_slow_consumer_not_timed_out(conn, nps):
    n = 0
    # The result (5000 rows) is far larger than the buffer (3 x 100 rows),
    # so the reader must wait for the caller, and the caller then waits
    # for the reader again: only that second kind of wait may count.
    async with conn.stream("ROWS 5000", fetch_size=100, timeout=0.3) as s:
        async for _ in s:
            n += 1
            if n % 500 == 0:
                await asyncio.sleep(0.2)   # 10 x 200 ms = 2 s, far over the timeout
    check(n == 5000, f"a slow consumer reads every row: {n}")
    check(ncancels(nps) == 0, "no cancel for the caller's own time")


async def t_slow_server_within_budget(conn, nps):
    n = 0
    async for _ in conn.stream("SLOWROWS 4", timeout=2):
        n += 1
    check(n == 4, f"a server within the timeout: {n}")


async def t_stall_times_out(conn, nps):
    n = 0
    try:
        async with conn.stream("STALL 5", timeout=0.3) as s:
            async for _ in s:
                n += 1
        check(False, "a server stall must time out")
    except SmartWireError as e:
        check(e.sqlstate == "57014", f"sqlstate 57014: {e.sqlstate} {e}")
    check(n == 5, f"the rows before the stall arrived: {n}")
    check(ncancels(nps) == 1, "the timeout sent a cancel")
    check((await conn.query("ONE")).rows == [["7"]], "the connection stays usable")


async def t_network_fault(conn, nps):
    n = 0
    try:
        async for _ in conn.stream("DROP 3000"):
            n += 1
        check(False, "a dead link must raise")
    except SmartWireError as e:
        check("connection" in str(e), f"says the connection failed: {e}")
    check(conn._closed, "a read error mid-stream marks the connection closed")
    try:
        await conn.query("ONE")
        check(False, "a closed connection refuses the next call")
    except SmartWireError as e:
        check("closed" in str(e), f"refused: {e}")


async def t_hostile_frame(conn, nps):
    try:
        async for _ in conn.stream("BAD"):
            pass
        check(False, "a malformed row must raise")
    except SmartWireError as e:
        check("malformed" in str(e), f"malformed: {e}")
    check(conn._closed, "#739: the connection is closed")


async def t_server_error_mid_stream(conn, nps):
    n = 0
    try:
        async for _ in conn.stream("ERR 10"):
            n += 1
        check(False, "a server error must raise")
    except SmartWireError as e:
        check(e.sqlstate == "22012", f"#817 sqlstate on a stream error: {e.sqlstate}")
    check(not conn._closed, "the connection stays usable after a server error")
    check((await conn.query("ONE")).rows == [["7"]], "next query")


async def t_two_statements_refused(conn, nps):
    got = []
    try:
        async for r in conn.stream("TWO"):
            got.append(r)
        check(False, "stream() runs one statement")
    except SmartWireError as e:
        check("query_all" in str(e), f"names the cause: {e}")
    check(got == [["1"]], f"no rows of a second statement mix in: {got}")


async def t_conn_close_mid_stream(conn, nps):
    s = conn.stream("ROWS 100000")
    for _ in range(10):
        await s.__anext__()
    await conn.close()
    check(ncancels(nps) == 0, f"owner rule: close() with an open stream sends no cancel: {nps.events}")
    check(("eof",) not in nps.events[:-1], f"close() drained first (#188): {nps.events}")
    try:
        await s.__anext__()
        check(False, "a read after the close must raise, never end as normal")
    except SmartWireError as e:
        check("closed before the end of the stream" in str(e), f"says so: {e}")
    except StopAsyncIteration:
        check(False, "the close read as a normal end of the rows")


async def timed_close(s):
    t = time.monotonic()
    err = None
    try:
        await asyncio.wait_for(s.aclose(), 10)
    except SmartWireError as e:
        err = e
    return time.monotonic() - t, err


async def t_task_cancel_in_caller_code(conn, nps):
    # #856: the server paces its rows, so only a short tail is in flight
    # when the cancel comes. With "ROWS 500000" the server had sent about
    # 478000 rows before the cancel reached it; the drain of that tail took
    # 3 to 5 s, and at 5 s (half of _DRAIN_SECONDS) the driver correctly
    # sends the cancel once more (#188, lost cancel). The test then saw 2.
    # The caller sleeps longer than the server needs for a row, so the
    # cancel lands in the caller's code, not in the driver's wait.
    async def consume():
        async with conn.stream("PACED 500000") as s:
            async for _ in s:
                await asyncio.sleep(0.01)  # the cancel lands here, in the caller's code
    task = asyncio.ensure_future(consume())
    await asyncio.sleep(0.3)
    task.cancel()
    try:
        await task
    except asyncio.CancelledError:
        pass
    check((await conn.query("ONE")).rows == [["7"]] and not conn._closed, "the next query works")
    check(ncancels(nps) == 1, f"a task cancel in the caller's code still cancels: {nps.events}")


async def t_dropped_stream_drains(conn, nps):
    n = 0
    async for _ in conn.stream("ROWS 100000"):
        n += 1
        if n == 10:
            break            # no aclose(): the caller drops the stream
    gc.collect()
    r = await conn.query("ONE")
    check(r.rows == [["7"]], "a dropped stream drains; the connection is not busy for ever")
    check(ncancels(nps) == 0 and not conn._closed, f"no cancel, no close: {nps.events}")


async def t_notices_keep_drain_alive(conn, nps):
    conn._drain_timeout = 0.5
    s = conn.stream("NOTICES")
    await s.__anext__()
    dt, err = await timed_close(s)      # 1.6 s of notices, no rows
    check(err is None and not conn._closed, f"notices keep the drain alive: {err!r} {dt:.1f} s")
    check((await conn.query("ONE")).rows == [["7"]], "the connection works")


async def t_slow_server_within_drain_limit(conn, nps):
    # Gaps (50 ms) below the limit (0.3 s), total (1 s) above it: no error.
    conn._drain_timeout = 0.3
    s = conn.stream("SLOWROWS 20")
    await s.__anext__()
    dt, err = await timed_close(s)
    check(err is None and not conn._closed, f"a slow but live server drains: {err!r} {dt:.1f} s")
    check(dt > 0.5, f"the drain read the whole answer: {dt:.2f} s")
    check((await conn.query("ONE")).rows == [["7"]], "the connection works")


async def t_close_during_sort_fails(conn, nps):
    conn._drain_timeout = 0.3
    try:
        async with conn.stream("SORT"):
            pass                            # close before the first message
        check(False, "a sort longer than drain_timeout must fail (owner rule)")
    except SmartWireError as e:
        check(e.sqlstate == "08006" and "may still run" in str(e) and "rolls back" in str(e),
              f"the error names the risks: {e}")
        check(conn._closed and ncancels(nps) == 0, "the connection is closed, with no cancel")


async def t_close_silent_server_in_tx(conn, nps):
    conn._drain_timeout = 0.5
    await conn.begin()
    s = conn.stream("DEAF 5")
    for _ in range(5):
        await s.__anext__()
    dt, err = await timed_close(s)
    check(dt < 1.5, f"the close ends near the grace time on a silent server: {dt:.2f} s")
    check(err is not None and err.sqlstate == "08006" and "rolls back" in str(err),
          f"the caller gets the failed drain as an error: {err!r}")
    check(ncancels(nps) == 0, "inside a transaction no cancel")
    check(conn._closed, "a silent server costs the connection, as the last resort")


async def t_close_deaf_server(conn, nps):
    conn._drain_timeout = 0.5
    s = conn.stream("DEAF 5")
    for _ in range(5):
        await s.__anext__()
    dt, err = await timed_close(s)
    check(dt < 1.5, f"the close ends near the grace time on a silent server: {dt:.2f} s")
    check(err is not None and err.sqlstate == "08006", f"aclose raises: {err!r}")
    check(ncancels(nps) == 0, "owner rule: an early close sends no cancel")
    check(conn._closed, "then the connection closes")


async def t_drain_option_checked():
    for bad in (0, -1, "60", True, float("nan")):
        try:
            await smartwire_async.connect(host="127.0.0.1", database="d", user="u",
                                          drain_timeout=bad)
            check(False, f"drain_timeout={bad!r} must be refused")
        except ValueError:
            check(True, "refused before any I/O")
    check(Connection._drain_timeout == 60.0, "the default is 60 s (owner decision)")


async def main():
    await t_drain_option_checked()
    for t in (t_reads_all_rows, t_plain_async_for, t_bounded_buffer,
              t_early_close_drains_no_cancel, t_early_close_in_tx_drains,
              t_busy_while_open, t_task_cancel, t_slow_consumer_not_timed_out,
              t_slow_server_within_budget, t_stall_times_out, t_network_fault,
              t_hostile_frame, t_server_error_mid_stream, t_two_statements_refused,
              t_conn_close_mid_stream, t_close_silent_server_in_tx, t_close_deaf_server,
              t_dropped_stream_drains, t_task_cancel_in_caller_code,
              t_slow_server_within_drain_limit, t_notices_keep_drain_alive, t_close_during_sort_fails):
        await with_conn(t)


if __name__ == "__main__":
    asyncio.run(main())
    print(f"stream_816_test: {checks} checks passed")
