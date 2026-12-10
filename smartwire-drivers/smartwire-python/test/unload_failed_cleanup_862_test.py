"""Offline: issue #862. A failed unload left a 0-byte or partial file.

The #656 rule (no overwrite) then refused the retry of the same unload. Now
the driver removes the file that it created by an exclusive create in this
statement when the statement fails. It removes it only when the name still
points at the same file (device and inode). Overwrite mode and a FIFO keep
their behaviour. The test runs the REAL Cursor.execute against the scripted
server of the #195 test.
Run: python3 test/unload_failed_cleanup_862_test.py
"""
import os
import struct
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from unload_open_195_test import (  # noqa: E402
    FakeNps, UNLOAD_SQL, _connection, _select, core)

SERVER_ERROR = b"ERROR:  External Table : count of bad input rows reached maxerrors limit\x00"


class FailingNps(FakeNps):
    """Sends one data block, then an unload error, 'E' and 'Z', while
    fail is True. on_data runs after the client has opened the file."""

    def __init__(self, path, fail=True, on_data=None):
        FakeNps.__init__(self, path)
        self.fail = fail
        self.on_data = on_data

    def _send_data(self):
        if self.on_data is not None:
            self.on_data()
        if not self.fail:
            return FakeNps._send_data(self)
        self.out += b"U\x00\x00\x00\x00" + b"\x00\x00\x00\x00"
        self.out += struct.pack("!ii", core.EXTAB_SOCK_DATA, 4) + b"1|a\n"
        msg, obj = b"bad row", b"T862"
        self.out += (struct.pack("!i", core.EXTAB_SOCK_ERROR)
                     + struct.pack("!h", len(msg)) + msg
                     + struct.pack("!h", len(obj)) + obj)
        self._frame(b"E", SERVER_ERROR)
        self._z()


def _fails(c):
    try:
        c.cursor().execute(UNLOAD_SQL)
    except core.Error as exc:
        return str(exc)
    raise AssertionError("the failed unload did not raise")


def _check_retry(ldd):
    base = os.path.realpath(tempfile.mkdtemp())
    target = os.path.join(base, "unload.dat")
    srv = FailingNps(target)
    c = _connection(srv)
    c._local_data_dir = ldd and base
    text = _fails(c)
    assert "maxerrors" in text, "the server error is not the error: " + text
    assert not os.path.lexists(target), \
        "the failed unload left the file %s" % os.listdir(base)
    srv.fail = False
    c.cursor().execute(UNLOAD_SQL)  # the retry must succeed
    with open(target, "rb") as f:
        assert f.read() == b"1|a\n2|b\n"
    assert _select(c, 42) == [[42]], "the connection is out of step"
    os.remove(target)
    os.rmdir(base)


def test_failed_unload_removed_then_retry_succeeds():
    _check_retry(False)
    print("ok   failed unload: file removed, retry succeeds")


def test_failed_unload_removed_with_local_data_dir():
    _check_retry(True)
    print("ok   failed unload, local_data_dir: file removed, retry succeeds")


def test_swapped_name_is_not_removed():
    base = os.path.realpath(tempfile.mkdtemp())
    target = os.path.join(base, "unload.dat")

    def swap():
        os.rename(target, target + ".moved")
        with open(target, "wb") as f:
            f.write(b"other file\n")

    c = _connection(FailingNps(target, on_data=swap))
    _fails(c)
    with open(target, "rb") as f:
        assert f.read() == b"other file\n", "the swapped file was changed"
    assert os.path.exists(target + ".moved")
    for n in os.listdir(base):
        os.remove(os.path.join(base, n))
    os.rmdir(base)
    print("ok   swapped name: the other file stays")


def test_overwrite_mode_keeps_file():
    base = os.path.realpath(tempfile.mkdtemp())
    target = os.path.join(base, "unload.dat")
    with open(target, "wb") as f:
        f.write(b"old\n")
    c = _connection(FailingNps(target))
    c._unload_overwrite = True
    _fails(c)
    assert os.path.exists(target), "overwrite mode removed the file"
    os.remove(target)
    os.rmdir(base)
    print("ok   unload_overwrite=True: the file is not removed")


def test_failed_removal_is_in_the_error():
    base = os.path.realpath(tempfile.mkdtemp())
    target = os.path.join(base, "unload.dat")
    c = _connection(FailingNps(target))
    real = os.unlink

    def refuse(p, *a, **k):
        if p == target:
            raise PermissionError(13, "Permission denied", p)
        return real(p, *a, **k)

    os.unlink = refuse
    try:
        text = _fails(c)
    finally:
        os.unlink = real
    assert "maxerrors" in text, text
    assert "could not remove" in text and target in text, text
    os.remove(target)
    os.rmdir(base)
    print("ok   failed removal: the server error stays, the error names it")


def test_success_keeps_file():
    base = os.path.realpath(tempfile.mkdtemp())
    target = os.path.join(base, "unload.dat")
    c = _connection(FailingNps(target, fail=False))
    c.cursor().execute(UNLOAD_SQL)
    assert os.path.exists(target)
    os.remove(target)
    os.rmdir(base)
    print("ok   success: the file stays")


if __name__ == "__main__":
    tests = [v for k, v in sorted(globals().items())
             if k.startswith("test_") and callable(v)]
    failed = 0
    for t in tests:
        try:
            t()
        except Exception as exc:
            failed += 1
            print("FAIL %s: %r" % (t.__name__, exc))
    sys.exit(1 if failed else 0)
