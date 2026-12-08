"""Offline: the log text after a lost connection (issue #244).

When the peer closed the socket at a message boundary, the driver logged
"statement interrupted by ConnectionClosedError(...) and the stream
position is unknown". The real cause is the closed connection. Now the
text says that the connection was closed or lost. A timeout inside a
message keeps "the stream position is unknown": that is true there.

Run: python3 test/closed_log_text_244_test.py
"""
import logging
import os
import socket
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, HERE)
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402
import transactions_146_test as t146  # noqa: E402


class _Capture(logging.Handler):
    def __init__(self):
        super().__init__(logging.WARNING)
        self.lines = []

    def emit(self, record):
        self.lines.append(record.getMessage())


def _run_with_read_error(make, nbytes=1):
    """Run SELECT 7; the first read of nbytes after the send raises."""
    srv = t146.FakeNps()
    c = t146._connection(srv)
    cap = _Capture()
    c.log.setLevel(logging.WARNING)
    c.log.addHandler(cap)
    real_write = c._write
    state = {"armed": False}

    def write(buf):
        real_write(buf)
        state["armed"] = True
    c._write = write

    def on_read(s, n):
        if state["armed"] and n == nbytes:
            state["armed"] = False
            s.on_read = None
            raise make()
    srv.on_read = on_read
    try:
        c.cursor().execute("SELECT 7")
    except Exception:
        pass
    else:
        raise AssertionError("no error")
    c.log.removeHandler(cap)
    assert c._sock is None
    return cap.lines


def test_peer_close_logs_closed_connection():
    for name, make in (
            ("EOF", lambda: core.ConnectionClosedError(
                "server closed the connection (wanted 1 bytes, got 0)")),
            ("reset", lambda: ConnectionResetError(104, "reset by peer")),
            ("EOFError", EOFError)):
        lines = [l for l in _run_with_read_error(make)
                 if "statement interrupted" in l]
        assert len(lines) == 1, (name, lines)
        line = lines[0]
        assert "stream position is unknown" not in line, (name, line)
        assert "connection was closed or lost" in line, (name, line)
    print("ok   EOF, reset and EOFError: the log says the connection was "
          "closed or lost")


def test_local_file_error_is_not_a_lost_connection():
    """Review NOTE1: a local OSError (for example ENOSPC from an unload
    write) is not a lost connection. The log names the local error."""
    import errno
    for err in (OSError(errno.ENOSPC, "No space left on device"),
                PermissionError(errno.EACCES, "Permission denied",
                                "/data/out.csv")):
        lines = [l for l in _run_with_read_error(lambda: err)
                 if "statement interrupted" in l]
        assert len(lines) == 1, lines
        assert "closed or lost" not in lines[0], lines[0]
        assert "local file error" in lines[0], lines[0]
    print("ok   a local file error: the log names it, not a lost link")


def test_timeout_inside_message_keeps_position_text():
    """Guard: a timeout inside a message really leaves the position
    unknown; that text stays."""
    lines = [l for l in _run_with_read_error(
        lambda: socket.timeout("timed out"), nbytes=4)
        if "statement interrupted" in l]
    assert len(lines) == 1 and "stream position is unknown" in lines[0], \
        lines
    print("ok   timeout inside a message: 'stream position is unknown'")


if __name__ == "__main__":
    tests = [v for k, v in sorted(globals().items())
             if k.startswith("test_") and callable(v)]
    failed = 0
    for t in tests:
        try:
            t()
        except Exception as exc:  # report every test, then fail
            failed += 1
            print("FAIL %s: %s: %s" % (t.__name__, type(exc).__name__, exc))
    if failed:
        print("%d of %d log text tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d log text tests passed" % len(tests))
