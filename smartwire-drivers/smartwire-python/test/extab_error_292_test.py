"""Offline: the EXTAB_ERROR frame of a failed local-file load (issue #292).

NPS reads exactly 8 bytes after the int32 EXTAB_ERROR status. Before, the
driver sent the status, the message and the file name (each with an int16
length). The server read byte 13 of that frame as a new command, sent
"FATAL 1:  Socket command type g unknown" and closed the session, and the
driver closed the connection too.

The fake NPS below reads the frame as the real server does (live, NPS 11.2
and 7.2, the raw probes in issue #292): 8 bytes after the status, then
'x', the log-file exchange 'e', 'E' "Transaction rolled back by client"
and 'Z'. A byte after the 12 bytes is a stray command: the fake server
answers FATAL and ends the session.

Runs the REAL Cursor.execute and Connection.execute. No appliance is
necessary. Run: python3 test/extab_error_292_test.py
"""
import errno
import io
import logging
import os
import socket
import struct
import sys
import tempfile
import threading
import time
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from transactions_146_test import FakeNps, _connection  # noqa: E402
from cancel_188_test import CancelListener, PID, KEY  # noqa: E402
from smartwire import core  # noqa: E402

# #889: the missing path is inside a fresh temporary directory, so no other
# process on a shared host can have created it.
import atexit as _atexit, tempfile as _tempfile  # noqa: E402
MISSING_DIR = _tempfile.mkdtemp(prefix="sw292_")
_atexit.register(os.rmdir, MISSING_DIR)
MISSING = os.path.join(MISSING_DIR, "x.dat")

i32 = core.i_pack
MARK = b"\x00\x00\x00\x00"
FRAME_12 = bytes.fromhex("000000020002455200024f52")
ROLLED_BACK = "Transaction rolled back by client"
LOAD_SQL = ("insert into sw292_t select * from external '%s' "
            "using (remotesource 'python')")


class LoadNps(FakeNps):
    """FakeNps plus the client-file load: 'l', then the frames of the
    driver. `answer` False: the server waits for ever after the ERROR frame
    (the wait of probes E and I in issue #292)."""

    def __init__(self, path, log_dir, answer=True, block=65536):
        FakeNps.__init__(self)
        self.path = path
        self.log_dir = log_dir
        self.answer = answer
        self.block = block
        self.loading = False
        self.inbuf = bytearray()
        self.frames = []          # (status, payload) of each client frame
        self.stray = None         # bytes after the 12-byte ERROR frame
        self.closed = False
        self.usock = None

    def _run(self, stmt):
        if "external" in stmt.lower():
            p = self.path.encode()
            self.out += (b"l" + MARK + MARK + p + b"\x00" + i32(1) + i32(0)
                         + i32(self.block))
            self.loading = True
            self.inbuf = bytearray()
            return False          # the answer comes after the client frames
        return FakeNps._run(self, stmt)

    def write(self, buf):
        if self.closed:
            raise core.ConnectionClosedError()
        if not self.loading:
            FakeNps.write(self, buf)
            if self.loading:
                del self.out[-9:]  # no 'Z' yet: the load runs
            return
        self.inbuf += bytes(buf)
        self._parse()

    def _parse(self):
        # The first 4 bytes are the client version.
        if not self.frames and len(self.inbuf) >= 4 and not getattr(
                self, "_version_read", False):
            del self.inbuf[:4]
            self._version_read = True
        while self.loading and len(self.inbuf) >= 4:
            status = struct.unpack("!i", bytes(self.inbuf[:4]))[0]
            if status == core.EXTAB_SOCK_DATA:
                if len(self.inbuf) < 8:
                    return
                n = struct.unpack("!i", bytes(self.inbuf[4:8]))[0]
                if len(self.inbuf) < 8 + n:
                    return
                self.frames.append((status, bytes(self.inbuf[8:8 + n])))
                del self.inbuf[:8 + n]
            elif status == core.EXTAB_SOCK_DONE:
                self.frames.append((status, b""))
                del self.inbuf[:4]
                self.loading = False
                self._tag("INSERT 0 1")
                self.out += b"Z" + MARK + MARK
            elif status == core.EXTAB_SOCK_ERROR:
                if len(self.inbuf) < 12:
                    return
                self.frames.append((status, bytes(self.inbuf[4:12])))
                del self.inbuf[:12]
                self.loading = False
                if not self.answer:
                    return
                self._answer_error()
            else:
                raise AssertionError("unknown client frame %r" % self.inbuf)
        if not self.loading and self.inbuf and self.frames and \
                self.frames[-1][0] == core.EXTAB_SOCK_ERROR:
            self._stray()

    def _answer_error(self):
        # 'x' (+4), the log file 'e', 'E' and 'Z' (live, NPS 11.2).
        self.out += b"x" + MARK + MARK
        d = self.log_dir.encode() + b"\x00"
        data = b"load log\n"
        self.out += (b"e" + MARK + i32(len(d)) + d + b"sw292\x00" + i32(1)
                     + i32(len(data)) + data + i32(0))
        self._error(ROLLED_BACK)
        if self.in_tx:
            self.aborted = True
        self.out += b"Z" + MARK + MARK
        if self.inbuf:
            self._stray()

    def _stray(self):
        # The server reads the next byte as a command type and ends the
        # session (probes A to D, G and H).
        self.stray = bytes(self.inbuf)
        self.out += (b"E" + MARK + i32(40)
                     + b"FATAL 1:  Socket command type unknown\n\x00\x00")
        self.closed = True

    def read(self, n):
        if self.usock is not None:
            # The wait of probes E and I: no byte until the socket is shut
            # down. Fail the test after 15 s instead of a hang.
            end = time.monotonic() + 15
            while len(self.out) < n:
                if time.monotonic() > end:
                    raise AssertionError("the driver waited for ever")
                self.usock.settimeout(0.05)
                try:
                    if self.usock.recv(1) == b"":
                        raise core.ConnectionClosedError()
                except socket.timeout:
                    pass
        if self.closed and not self.out:
            raise core.ConnectionClosedError()
        return FakeNps.read(self, n)


def _setup(path, autocommit=True, answer=True, block=65536):
    log_dir = tempfile.mkdtemp(prefix="py292_log_")
    srv = LoadNps(path, log_dir, answer=answer, block=block)
    conn = _connection(srv, autocommit=autocommit)
    return srv, conn


def _load(conn, path):
    cur = core.Cursor(conn)
    try:
        cur.execute(LOAD_SQL % path)
    except core.ProgrammingError as exc:
        return exc
    raise AssertionError("the failed load raised no ProgrammingError")


def test_missing_file_sends_the_12_byte_frame():
    missing = MISSING
    srv, conn = _setup(missing)
    exc = _load(conn, missing)
    assert srv.frames == [(core.EXTAB_SOCK_ERROR, FRAME_12[4:])], srv.frames
    assert srv.stray is None, "bytes after the 12-byte frame: %r" % srv.stray
    # The local reason and the server text are in the error; the server
    # got no path and no errno text (#51).
    text = str(exc)
    assert "No such file" in text and ROLLED_BACK in text, text
    assert missing in text, text
    print("ok   a missing file sends exactly 000000020002455200024f52")


def test_connection_stays_open_after_a_failed_load():
    missing = MISSING
    srv, conn = _setup(missing)
    _load(conn, missing)
    assert conn._sock is not None, "the driver closed the connection"
    cur = core.Cursor(conn)
    cur.execute("select 7")
    assert list(cur.fetchall()) == [[7]], "the next statement failed"
    # A second statement on the kept connection must not report the old
    # load reason.
    cur.execute("select 8")
    assert list(cur.fetchall()) == [[8]]
    print("ok   the connection stays open and runs the next statement")


def test_old_load_reason_is_not_reported_later():
    # A load reason that an earlier call left behind (for example an
    # exception before 'Z') must not fail a healthy statement.
    srv, conn = _setup(MISSING)
    conn._extab_load_error = FileNotFoundError("stale reason")
    conn._extab_load_path = "/stale"
    cur = core.Cursor(conn)
    cur.execute("select 3")
    assert list(cur.fetchall()) == [[3]]
    print("ok   a stale load reason does not fail the next statement")


def test_refused_path_sends_the_12_byte_frame():
    root = tempfile.mkdtemp(prefix="py292_root_")
    outside = os.path.join(tempfile.mkdtemp(prefix="py292_out_"), "f.dat")
    with open(outside, "wb") as f:
        f.write(b"1\n")
    srv, conn = _setup(outside)
    conn._local_data_dir = root
    exc = _load(conn, outside)
    assert srv.frames == [(core.EXTAB_SOCK_ERROR, FRAME_12[4:])], srv.frames
    assert srv.stray is None, srv.stray
    assert "outside" in str(exc) and ROLLED_BACK in str(exc), exc
    assert conn._sock is not None
    cur = core.Cursor(conn)
    cur.execute("select 5")
    assert list(cur.fetchall()) == [[5]]
    print("ok   a local_data_dir refusal sends the 12-byte frame, kept")


def test_read_error_after_one_block():
    path = "/py292/mid.dat"
    srv, conn = _setup(path, block=4)

    class Broken(io.RawIOBase):
        calls = 0

        def read(self, n=-1):
            Broken.calls += 1
            if Broken.calls == 1:
                return b"1\n2\n"
            raise OSError(errno.EIO, "Input/output error")

    real_open = open

    def fake_open(name, *a, **k):
        if name == path:
            return Broken()
        return real_open(name, *a, **k)
    with mock.patch("builtins.open", fake_open):
        exc = _load(conn, path)
    assert srv.frames == [(core.EXTAB_SOCK_DATA, b"1\n2\n"),
                          (core.EXTAB_SOCK_ERROR, FRAME_12[4:])], srv.frames
    assert srv.stray is None, srv.stray
    assert "Input/output error" in str(exc), exc
    cur = core.Cursor(conn)
    cur.execute("select 9")
    assert list(cur.fetchall()) == [[9]]
    print("ok   a read error after one DATA block: 12-byte frame, kept")


def test_transaction_is_failed_after_a_failed_load():
    missing = MISSING
    srv, conn = _setup(missing, autocommit=False)
    _load(conn, missing)
    assert conn._sock is not None
    # The statement failed inside the transaction: the driver must ask
    # for a rollback, as for any failed statement (#146/#154).
    assert conn._tx_failed, "the failed load did not mark the transaction"
    print("ok   a failed load in a transaction marks it failed")


def test_watchdog_cancels_twice_then_closes():
    """The server may wait for frame bytes, and a cancel alone does not
    end that wait (issue #292, probe I). The driver sends a cancel at half
    the drain deadline and at the full deadline, then closes."""
    missing = MISSING
    srv, conn = _setup(missing, answer=False)
    listener = CancelListener()
    a, b = socket.socketpair()
    srv.usock = b
    conn._usock = b
    conn._backend_key_data = (PID, KEY)
    conn._cancel_target = ("127.0.0.1", listener.port)
    conn._cancel_lock = threading.Lock()
    conn._running = None
    conn._running_cursor = None
    conn._statement_seq = 0
    conn._timed_out = None
    old = core.DRAIN_SECONDS
    core.DRAIN_SECONDS = 1.0
    try:
        t0 = time.monotonic()
        cur = core.Cursor(conn)
        try:
            cur.execute(LOAD_SQL % missing)
        except core.Error as exc:
            text = str(exc)
        else:
            raise AssertionError("no error")
        took = time.monotonic() - t0
    finally:
        core.DRAIN_SECONDS = old
        listener.close()
        a.close()
    assert len(listener.packets) == 2, listener.packets
    assert listener.packets[0] == struct.pack("!iiii", 16, 80877102, PID,
                                              KEY)
    assert conn._sock is None, "the connection must be closed"
    assert "No such file" in text and "after 2 cancel(s)" in text, text
    assert took < 8, took
    print("ok   no answer: a cancel at 1/2 and at 1/1 deadline, then close")


def _waiting_run(key=True, send_fails=False):
    """A load whose answer never comes; returns (error text, cancels,
    connection, log records)."""
    missing = MISSING
    srv, conn = _setup(missing, answer=False)
    listener = CancelListener()
    a, b = socket.socketpair()
    srv.usock = b
    conn._usock = b
    conn._backend_key_data = (PID, KEY) if key else None
    port = listener.port
    if send_fails:
        def _refused(ticket):
            raise core.InterfaceError("cancel request failed",
                                      ConnectionRefusedError())
        conn._send_cancel = _refused
    conn._cancel_target = ("127.0.0.1", port)
    conn._cancel_lock = threading.Lock()
    conn._running = None
    conn._running_cursor = None
    conn._statement_seq = 0
    conn._timed_out = None
    records = []

    class Grab(logging.Handler):
        def emit(self, rec):
            records.append(rec.getMessage())
    h = Grab()
    conn.log.addHandler(h)
    old_level = conn.log.level
    conn.log.setLevel(logging.WARNING)
    old = core.DRAIN_SECONDS
    core.DRAIN_SECONDS = 1.0
    logging.disable(logging.NOTSET)
    try:
        try:
            core.Cursor(conn).execute(LOAD_SQL % missing)
        except core.Error as exc:
            text = str(exc)
        else:
            raise AssertionError("no error")
    finally:
        logging.disable(logging.CRITICAL)
        core.DRAIN_SECONDS = old
        conn.log.removeHandler(h)
        conn.log.setLevel(old_level)
        listener.close()
        a.close()
    return text, listener.packets, conn, records


def test_watchdog_without_cancel_key_warns_then_closes():
    text, packets, conn, logs = _waiting_run(key=False)
    assert packets == [], packets
    assert conn._sock is None
    assert "after 0 cancel(s)" in text, text
    assert any("no cancel key" in m for m in logs), logs
    assert any("last resort" in m and "#188" in m for m in logs), logs
    print("ok   no cancel key: WARNINGs name it, close only as last resort")


def test_watchdog_failed_cancel_sends_warn_then_close():
    text, packets, conn, logs = _waiting_run(send_fails=True)
    assert conn._sock is None
    assert "after 0 cancel(s)" in text, text
    assert sum("was not sent" in m for m in logs) == 2, logs
    assert any("last resort" in m for m in logs), logs
    print("ok   both cancel sends fail: WARNINGs, close as last resort")


def test_old_guard_never_shuts_a_later_statement():
    srv, conn = _setup("/x")
    a, b = socket.socketpair()
    conn._usock = b
    conn._cancel_lock = threading.Lock()
    conn._running = 1
    conn._running_cursor = None
    conn._statement_seq = 5
    conn._timed_out = None
    old = core.DRAIN_SECONDS
    core.DRAIN_SECONDS = 0.4
    try:
        conn._start_load_guard()         # the guard of statement 1
        old_guard = conn._load_guard
        conn._running = 2                # a later statement runs
        time.sleep(0.8)
    finally:
        core.DRAIN_SECONDS = old
    assert not old_guard["fired"].is_set(), "old guard acted on statement 2"
    b.settimeout(0.05)
    try:
        b.recv(1)
    except socket.timeout:
        pass                             # still open: no EOF
    else:
        raise AssertionError("the socket was shut down")
    conn._stop_load_guard()
    # execute stops a guard that an earlier call left.
    conn._running = None
    conn._start_load_guard()
    g = conn._load_guard
    cur = core.Cursor(conn)
    cur.execute("select 4")
    assert g["stopped"] and conn._load_guard is None
    a.close()
    b.close()
    print("ok   an old guard never shuts down a later statement")


def test_socket_error_in_data_write_is_not_a_load_error():
    path = "/py292/ok.dat"
    srv, conn = _setup(path, block=4)

    def broken_write(buf):
        if bytes(buf[:4]) == i32(core.EXTAB_SOCK_DATA):
            raise ConnectionResetError(errno.ECONNRESET, "reset by peer")
        return LoadNps.write(srv, buf)
    conn._write = broken_write
    with mock.patch("builtins.open",
                    lambda n, *a, **k: io.BytesIO(b"1\n2\n")):
        try:
            core.Cursor(conn).execute(LOAD_SQL % path)
        except core.ProgrammingError as exc:
            raise AssertionError("reported as a load error: %s" % exc)
        except (OSError, core.Error) as exc:
            assert "external table load failed" not in str(exc), exc
    assert conn._sock is None, "a lost link must close the connection"
    assert conn._extab_load_error is None
    assert not any(f[0] == core.EXTAB_SOCK_ERROR for f in srv.frames)
    print("ok   a socket error in a DATA write is a lost link, not a "
          "load error")


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    failed = 0
    for t in tests:
        try:
            t()
        except Exception as exc:  # report every test, then fail
            failed += 1
            print("FAIL %s: %r" % (t.__name__, exc))
    if failed:
        sys.exit("extab_error_292_test: %d of %d failed" % (failed,
                                                            len(tests)))
    print("extab_error_292_test: %d passed" % len(tests))
