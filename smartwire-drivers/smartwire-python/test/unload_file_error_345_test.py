"""Offline: local file errors of an unload or a load log file raise after
'Z' with a clear text, and the stream is read to its end (issue #345).

Runs the real receiveAndWriteDatatoExternal and getFileFromBE on in-memory
streams. No appliance is necessary.
Run: python3 test/unload_file_error_345_test.py
"""
import errno
import io
import logging
import os
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402

i32 = core.i_pack


class _Full(object):
    """A file on a full disk: write or close raises ENOSPC."""

    def __init__(self, fail_write):
        self.fail_write = fail_write

    def write(self, b):
        if self.fail_write:
            raise OSError(errno.ENOSPC, "No space left on device")
        return len(b)

    def close(self):
        raise OSError(errno.ENOSPC, "No space left on device")


def conn_for(stream_bytes):
    stream = io.BytesIO(stream_bytes)
    conn = object.__new__(core.Connection)
    conn._read = stream.read
    conn.log = logging.getLogger("unload-345-test")
    conn._extab_refused = None
    conn._local_data_dir = None
    conn.autocommit = True
    conn.cancels = 0

    def cancel(cursor):
        conn.cancels += 1
        return True
    conn._cancel_run = cancel
    return conn, stream


def unload_stream(blocks):
    out = i32(0)
    for b in blocks:
        out += i32(core.EXTAB_SOCK_DATA) + i32(len(b)) + b
    return out + i32(core.EXTAB_SOCK_DONE) + b"TAIL"


def test_close_error_is_not_swallowed():
    conn, stream = conn_for(unload_stream([b"1\n"]))
    core.Connection.receiveAndWriteDatatoExternal(conn, "/dev/full",
                                                  _Full(False))
    assert conn._extab_refused and "incomplete" in conn._extab_refused, \
        conn._extab_refused
    assert stream.read() == b"TAIL", "stream not read to the end"
    print("ok   ENOSPC from close: recorded, raised after 'Z'")


def test_write_error_cancels_and_drains():
    conn, stream = conn_for(unload_stream([b"a" * 10, b"b" * 10, b"c"]))
    core.Connection.receiveAndWriteDatatoExternal(conn, "/dev/full",
                                                  _Full(True))
    assert "No space" in (conn._extab_refused or ""), conn._extab_refused
    assert conn.cancels == 1, conn.cancels
    assert stream.read() == b"TAIL", "stream not read to the end"
    print("ok   ENOSPC from write: no raw raise, one cancel, stream drained")


def test_log_file_open_error_says_committed():
    d = tempfile.mkdtemp(prefix="sw345_")
    # #656: an existing name gets a fresh name, so the open error comes
    # from a log directory that is a regular file (ENOTDIR).
    os.mkdir(os.path.join(d, "T.nzlog"))
    notdir = os.path.join(d, "T.nzlog", "f")
    open(notdir, "w").close()
    body = i32(5) + b"hello" + i32(0)
    conn, stream = conn_for(body + b"TAIL")
    ok = core.Connection.getFileFromBE(conn, notdir, "T", 1)
    assert ok is False
    assert "committed" in (conn._extab_refused or ""), conn._extab_refused
    assert stream.read() == b"TAIL", "stream not read to the end"
    os.remove(notdir)
    os.rmdir(os.path.join(d, "T.nzlog"))
    os.rmdir(d)
    print("ok   log file open error: no raw raise, text says committed")


if __name__ == "__main__":
    test_close_error_is_not_swallowed()
    test_write_error_cancels_and_drains()
    test_log_file_open_error_says_committed()
    print("all ok")
