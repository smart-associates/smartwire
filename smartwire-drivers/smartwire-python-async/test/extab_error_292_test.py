"""Offline: a failed client-file load sends the fixed 12-byte EXTAB_ERROR
frame and keeps the connection (issue #292).

The old driver sent status + message + file name. NPS reads exactly 8 bytes
after the int32 status, so byte 13 was read as a new command ("FATAL 1:
Socket command type g unknown") and the session ended. The new frame is
000000020002455200024f52. The server answers 'x', 'e', 'E' "Transaction
rolled back by client", 'Z', and the session stays usable. The frame has no
path and no errno (#51); the local reason stays in the local error.

A fake NPS on a loopback socket drives the REAL Connection. It checks:
 - the frame, byte for byte, and no byte after it (the next statement works);
 - the error = local reason + server text; the old reason is cleared at the
   next statement;
 - a refused path and a read error in the middle of a file send the frame;
 - an open transaction is marked failed;
 - the guard: a cancel at half and at the full drain deadline, then the
   close; a WARNING without a cancel key; the guard stops at 'Z' and an old
   guard never acts on a later statement.

Plain-script convention of this project (no pytest).
Run: python3 test/extab_error_292_test.py
"""
import asyncio
import errno
import logging
import os
import struct
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import smartwire_async as sw  # noqa: E402
from smartwire_async import Connection, SmartWireError  # noqa: E402

# #889: the missing path is inside a fresh temporary directory, so no other
# process on a shared host can have created it.
import atexit as _atexit  # noqa: E402
MISSING_DIR = tempfile.mkdtemp(prefix="sw292_")
_atexit.register(os.rmdir, MISSING_DIR)
MISSING = os.path.join(MISSING_DIR, "missing.dat")

i32 = lambda n: struct.pack(">i", n)  # noqa: E731
MARK = b"\0\0\0\0"
FRAME_12 = bytes.fromhex("000000020002455200024f52")
ROLLED_BACK = "Transaction rolled back by client"
checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


def ready():
    return b"Z" + MARK + i32(0)


def command(tag):
    b = tag.encode() + b"\0"
    return b"C" + MARK + i32(len(b)) + b + ready()


def error(text):
    b = text.encode() + b"\0"
    return b"E" + MARK + i32(len(b)) + b


class FakeNps:
    """One session. A query whose text starts with LOAD makes the server
    send an 'l' frame for `path`, read the client version and 12 bytes, and
    answer by `mode`: "answer" = x, e, E, Z (as the live server); "silent" =
    nothing. Another query gets its tag as a command. A query SLOW is never
    answered until `release` is set. A connection that sends a cancel
    request (16 bytes, code 80877102) is counted."""

    def __init__(self, path=MISSING, mode="answer", block=65536,
                 log_dir="/tmp"):
        self.path, self.mode, self.block, self.log_dir = path, mode, block, log_dir
        self.frames = []
        self.blocks = 0
        self.raw = b""
        self.cancels = []        # loop time of each cancel request
        self.closed = asyncio.Event()
        self.release = asyncio.Event()
        self.queries = []

    async def serve(self, reader, writer):
        loop = asyncio.get_running_loop()
        try:
            first = await reader.readexactly(1)
            if first == b"\0":                      # a cancel request: int32 16 ...
                rest = await reader.readexactly(15)
                if struct.unpack(">i", rest[3:7])[0] == 80877102:
                    self.cancels.append(loop.time())
                writer.close()
                return
            while True:
                sql = (first + await reader.readuntil(b"\0"))[5:-1].decode()
                self.queries.append(sql)
                if sql.startswith("LOAD"):
                    writer.write(b"l\xff\xff\xff\xff" + MARK + self.path.encode() + b"\0"
                                 + struct.pack(">iii", 1, 0, self.block))
                    await writer.drain()
                    await reader.readexactly(4)          # client version
                    while True:                          # DATA blocks, then the ERROR frame
                        head = await reader.readexactly(4)
                        if struct.unpack(">i", head)[0] == 1:
                            await reader.readexactly(struct.unpack(">i", await reader.readexactly(4))[0])
                            self.blocks += 1
                            continue
                        self.frames.append(head + await reader.readexactly(8))
                        break
                    if self.mode == "answer":
                        d = self.log_dir.encode() + b"\0"
                        writer.write(b"x" + MARK + MARK
                                     + b"e" + MARK + i32(len(d)) + d + b"sw292\0" + i32(1)
                                     + i32(9) + b"load log\n" + i32(0)
                                     + error(ROLLED_BACK) + ready())
                        await writer.drain()
                elif sql.startswith("RAW"):
                    writer.write(self.raw)               # raw bytes, then silence
                    await writer.drain()
                elif sql == "SLOW":
                    await self.release.wait()
                    writer.write(command("SELECT 1"))
                    await writer.drain()
                else:
                    writer.write(command(sql if sql.startswith("BEGIN") else "SELECT 1"))
                    await writer.drain()
                first = await reader.readexactly(1)
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            self.closed.set()
            writer.close()


class Session:
    def __init__(self, nps, key=True, local_data_dir=None):
        self.nps, self.key, self.local_data_dir = nps, key, local_data_dir

    async def __aenter__(self):
        self.server = await asyncio.start_server(self.nps.serve, "127.0.0.1", 0)
        port = self.server.sockets[0].getsockname()[1]
        r, w = await asyncio.open_connection("127.0.0.1", port)
        self.conn = Connection(r, w, "127.0.0.1", "SWTEST", "u")
        self.conn.port = port
        self.conn._backend_key = (1, 2) if self.key else None
        self.conn._local_data_dir = self.local_data_dir
        return self.conn

    async def __aexit__(self, *a):
        self.nps.release.set()
        self.conn._abandon()
        self.server.close()
        await self.server.wait_closed()


async def failure(conn, sql="LOAD 1"):
    try:
        await asyncio.wait_for(conn.query(sql), 15)
    except SmartWireError as e:
        return str(e)
    raise AssertionError(f"{sql}: the statement must fail")


async def t_missing_file():
    nps = FakeNps()
    async with Session(nps) as conn:
        msg = await failure(conn)
        check(f"cannot read {MISSING}" in msg and "No such file" in msg,
              f"the local reason is in the error: {msg}")
        check(ROLLED_BACK in msg, f"the server text is in the error: {msg}")
        check(nps.frames == [FRAME_12], f"the frame is the 12 bytes: {nps.frames}")
        check(os.path.basename(MISSING_DIR).encode() not in nps.frames[0] and b"No such" not in nps.frames[0],
              "no path and no errno in the frame")
        check(not conn._closed, "the connection stays open")
        # The next statement runs on the same session. A longer frame would
        # leave bytes that the fake reads as part of this query.
        res = await asyncio.wait_for(conn.query("SELECT 1"), 5)
        check(res.command_tag == "SELECT 1", "the next statement runs")
        check(nps.queries == ["LOAD 1", "SELECT 1"], f"queries: {nps.queries}")
        # The old reason must never fail a later statement.
        res = await asyncio.wait_for(conn.query("SELECT 2"), 5)
        check(conn._ext_load_error is None, "the old reason is cleared")
        check(conn._load_guard is None, "the guard ended at 'Z'")


async def t_refused_path():
    with tempfile.TemporaryDirectory() as tmp:
        tmp = os.path.realpath(tmp)
        root = os.path.join(tmp, "root")
        os.mkdir(root)
        outside = os.path.join(tmp, "victim.txt")
        open(outside, "w").write("secret\n")
        link = os.path.join(root, "link.txt")
        os.symlink(outside, link)
        nps = FakeNps(path=link, log_dir=tmp)
        async with Session(nps, local_data_dir=root) as conn:
            msg = await failure(conn)
            check("symlink" in msg, f"the refusal reason is in the error: {msg}")
            check(nps.frames == [FRAME_12], f"refused path: the 12-byte frame: {nps.frames}")
            check(not conn._closed, "refused path: the connection stays open")
            res = await asyncio.wait_for(conn.query("SELECT 1"), 5)
            check(res.command_tag == "SELECT 1", "refused path: the next statement runs")


class _Eio:
    """A file that gives one block, then an I/O error."""
    def __init__(self):
        self.n = 0

    def read(self, n=-1):
        self.n += 1
        if self.n == 1:
            return b"x" * n
        raise OSError(errno.EIO, "Input/output error")

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


async def t_read_error_mid_file():
    nps = FakeNps(path=os.path.join(MISSING_DIR, "mid.dat"), block=4096)
    real_open = open

    def fake_open(name, mode="r", *a, **k):
        # only the file of the load; the log file stays real
        return _Eio() if mode == "rb" else real_open(name, mode, *a, **k)
    sw.open = fake_open
    try:
        async with Session(nps) as conn:
            msg = await failure(conn)
            check("Input/output error" in msg and ROLLED_BACK in msg, f"mid-file error: {msg}")
            check(nps.blocks == 1, f"mid-file: one block came first: {nps.blocks}")
            check(nps.frames == [FRAME_12], f"mid-file: the 12-byte frame: {nps.frames}")
            check(not conn._closed, "mid-file: the connection stays open")
            res = await asyncio.wait_for(conn.query("SELECT 1"), 5)
            check(res.command_tag == "SELECT 1", "mid-file: the next statement runs")
    finally:
        del sw.open


async def t_transaction_failed():
    nps = FakeNps()
    async with Session(nps) as conn:
        await conn.begin()
        await failure(conn)
        check(conn.in_transaction and conn.transaction_failed,
              "an open transaction is marked failed after a failed load")


async def t_guard_cancels_then_closes():
    saved, sw._DRAIN_SECONDS = sw._DRAIN_SECONDS, 1.0
    nps = FakeNps(mode="silent")
    try:
        async with Session(nps) as conn:
            loop = asyncio.get_running_loop()
            t0 = loop.time()
            msg = await failure(conn)
            took = loop.time() - t0
            check(len(nps.cancels) == 2, f"two cancels: {len(nps.cancels)}")
            half, full = nps.cancels[0] - t0, nps.cancels[1] - t0
            check(0.4 < half < 0.8 and 0.9 < full < 1.5, f"cancel times {half:.2f} {full:.2f}")
            check(conn._closed, "the connection is closed after the full deadline")
            check("2 cancel(s)" in msg and "cannot read" in msg, f"the error says why: {msg}")
            check(took < 5, f"no wait for ever: {took:.1f} s")
    finally:
        sw._DRAIN_SECONDS = saved


class _Records(logging.Handler):
    def __init__(self):
        super().__init__(logging.WARNING)
        self.msgs = []

    def emit(self, rec):
        self.msgs.append(rec.getMessage())


async def t_guard_without_key():
    saved, sw._DRAIN_SECONDS = sw._DRAIN_SECONDS, 1.0
    h = _Records()
    sw._log.addHandler(h)
    nps = FakeNps(mode="silent")
    try:
        async with Session(nps, key=False) as conn:
            msg = await failure(conn)
            check(nps.cancels == [], "no key: no cancel is sent")
            check(conn._closed, "no key: the last resort is the close")
            check(any("no cancel could be sent" in m and "#188" in m for m in h.msgs),
                  f"no key: a WARNING names the risk: {h.msgs}")
            check("0 cancel(s)" in msg, f"no key: {msg}")
    finally:
        sw._log.removeHandler(h)
        sw._DRAIN_SECONDS = saved


async def t_guard_stops_at_z_and_never_acts_later():
    saved, sw._DRAIN_SECONDS = sw._DRAIN_SECONDS, 1.0
    nps = FakeNps()
    try:
        async with Session(nps) as conn:
            await failure(conn)                  # the answer came: the guard ended
            slow = asyncio.ensure_future(conn.query("SLOW"))
            await asyncio.sleep(1.6)             # more than the drain time
            check(nps.cancels == [], f"an old guard sent a cancel: {nps.cancels}")
            check(not conn._closed, "an old guard closed a later statement")
            nps.release.set()
            res = await asyncio.wait_for(slow, 5)
            check(res.command_tag == "SELECT 1", "the later statement ran to its end")
    finally:
        sw._DRAIN_SECONDS = saved


async def t_second_failure_replaces_guard():
    saved, sw._DRAIN_SECONDS = sw._DRAIN_SECONDS, 1.0
    nps = FakeNps()
    try:
        async with Session(nps) as conn:
            await failure(conn)
            await failure(conn)
            check(nps.frames == [FRAME_12, FRAME_12], "two failed loads on one session")
            check(conn._load_guard is None, "no guard stays after the second failure")
    finally:
        sw._DRAIN_SECONDS = saved


async def t_x_without_load_frame_raises():
    """'x' with no load frame sent keeps the old error. #477: the driver
    reads on under the guard, so a silent server ends after the cancels."""
    saved, sw._DRAIN_SECONDS = sw._DRAIN_SECONDS, 1.0
    nps = FakeNps()
    nps.raw = b"x" + MARK + MARK
    try:
        async with Session(nps) as conn:
            msg = await failure(conn, "RAW")
            check("cancelled by server (parser abort)" in msg, f"x alone raises: {msg}")
    finally:
        sw._DRAIN_SECONDS = saved


async def t_x_after_unload_refusal_does_not_hang():
    """An unload refusal sends no ERROR frame and starts no guard. A real 'x'
    then silence must end with an error, not block for ever."""
    with tempfile.TemporaryDirectory() as tmp:
        tmp = os.path.realpath(tmp)
        root = os.path.join(tmp, "root")
        os.mkdir(root)
        p = os.path.join(tmp, "outside.out").encode()
        saved, sw._DRAIN_SECONDS = sw._DRAIN_SECONDS, 1.0
        nps = FakeNps()
        nps.raw = (b"u" + MARK + b"\0" * 26 + i32(len(p)) + p + b"x" + MARK + MARK)
        async with Session(nps, local_data_dir=root) as conn:
            check(conn._load_guard is None, "no guard before the statement")
            loop = asyncio.get_running_loop()
            t0 = loop.time()
            msg = await failure(conn, "RAW")
            # #477: the guard ends the silent wait; the refusal is the reason.
            check("outside the configured local_data_dir" in msg, f"unload refusal then x: {msg}")
            check(loop.time() - t0 < 5, "it did not wait for the silent server")
        sw._DRAIN_SECONDS = saved


async def t_wait_for_timeout_while_guard_runs():
    saved, sw._DRAIN_SECONDS = sw._DRAIN_SECONDS, 1.0
    nps = FakeNps(mode="silent")
    try:
        async with Session(nps) as conn:
            try:
                await asyncio.wait_for(conn.query("LOAD 1"), 0.3)
                check(False, "the timeout must fire")
            except asyncio.TimeoutError:
                pass
            # #380: _abandon sets _closed first. The guard is cleared a few
            # loop turns later, when _run ends and the recovery task finishes
            # (_busy goes False). Wait for that settled state, not for _closed
            # alone, or the check below races with the cleanup.
            for _ in range(60):                             # the drain ends and closes
                if conn._closed and not conn._busy:
                    break
                await asyncio.sleep(0.1)
            check(conn._closed, "the connection is closed after the drain")
            check(conn._load_guard is None, "no guard is left")
            check(len(nps.cancels) >= 1, "a cancel was sent first (#188)")
            others = [t for t in asyncio.all_tasks() if t is not asyncio.current_task()
                      and not t.done() and "_load_guard_run" in repr(t)]
            check(not others, f"no guard task is left: {others}")
    finally:
        sw._DRAIN_SECONDS = saved


async def t_close_while_guard_runs():
    saved, sw._DRAIN_SECONDS = sw._DRAIN_SECONDS, 1.0
    nps = FakeNps(mode="silent")
    try:
        async with Session(nps) as conn:
            task = asyncio.ensure_future(conn.query("LOAD 1"))
            await asyncio.sleep(0.3)
            await asyncio.wait_for(conn.close(), 8)
            check(conn._closed and conn._load_guard is None, "closed, and no guard is left")
            try:
                await asyncio.wait_for(task, 5)
            except (SmartWireError, asyncio.CancelledError):
                pass
            others = [t for t in asyncio.all_tasks() if t is not asyncio.current_task()
                      and not t.done() and "_load_guard_run" in repr(t)]
            check(not others, f"no guard task is left: {others}")
    finally:
        sw._DRAIN_SECONDS = saved


async def t_no_stale_reason_after_success():
    nps = FakeNps()
    async with Session(nps) as conn:
        await failure(conn)
        res = await asyncio.wait_for(conn.query("SELECT 1"), 5)
        check(res.command_tag == "SELECT 1", "a statement that succeeds after a failure")
        check(conn._ext_load_error is None and conn._ext_refused is None, "no stale reason")
        res = await asyncio.wait_for(conn.query("SELECT 2"), 5)
        check(res.command_tag == "SELECT 1", "and again, with no error")


async def main():
    logging.disable(logging.NOTSET)
    for t in (t_missing_file, t_refused_path, t_read_error_mid_file, t_transaction_failed,
              t_guard_cancels_then_closes, t_guard_without_key,
              t_guard_stops_at_z_and_never_acts_later, t_second_failure_replaces_guard,
              t_x_without_load_frame_raises, t_x_after_unload_refusal_does_not_hang,
              t_wait_for_timeout_while_guard_runs, t_close_while_guard_runs,
              t_no_stale_reason_after_success):
        await t()
    print(f"ok extab_error_292_test: {checks} checks")


asyncio.run(main())
