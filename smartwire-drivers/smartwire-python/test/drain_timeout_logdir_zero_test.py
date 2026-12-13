"""Offline: (1) the read after a server error has a time limit; (2) a log
folder name of length 0 in an 'e' frame is accepted (no folder).

(1) The fake server sends 'E' and then nothing (no 'Z'). Before the fix the
driver waited without end. Now it closes the connection after DRAIN_SECONDS
and raises ConnectionClosedError. (2) Length 0 sends no bytes after the
length word; before the fix the driver refused it. A negative length and a
length above the cap are still refused.
Run: python3 test/drain_timeout_logdir_zero_test.py
"""
import os
import struct
import sys
import tempfile
import time
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import hostile_frames_739_test as h  # noqa: E402
from hostile_frames_739_test import core, smartwire  # noqa: E402


def _e_len0(cname=b"T", data=b"LOG"):
    return (b"e" + b"\0" * 4 + struct.pack("!i", 0) + cname + b"\0"
            + struct.pack("!i", 1) + struct.pack("!i", len(data)) + data
            + struct.pack("!i", 0))


def _e_len(n, body=b""):
    return b"e" + b"\0" * 4 + struct.pack("!i", n) + body


def test_error_without_z_is_bounded():
    err = h.fr(b"E", b"ERROR:  load failed\n\0")
    with mock.patch.object(core, "DRAIN_SECONDS", 0.6):
        t0 = time.monotonic()
        out, conn = h.run([err], sqls=("insert 1",))
        took = time.monotonic() - t0
    kind, text = out[0]
    assert kind is core.ConnectionClosedError, out
    assert "no ReadyForQuery within" in text, text
    assert conn._sock is None, "the connection must be closed"
    assert 0.5 <= took < 2.5, took
    print("ok   error with no 'Z': closed after the limit (%.1f s), clear "
          "error" % took)


def test_error_with_z_is_not_cut():
    err = h.fr(b"E", b"ERROR:  load failed\n\0")
    good = h.P + h.ONE + h.fr(b"D", b"\x80" + h.val(b"r2")) + \
        h.tag(b"SELECT") + h.Z
    with mock.patch.object(core, "DRAIN_SECONDS", 0.6):
        out, conn = h.run([err + h.Z, good], sqls=("insert 1", "select 2"))
        time.sleep(0.9)    # a watchdog that was not stopped would fire here
    assert "load failed" in out[0][1], out
    assert out[1] == ("ok", (["r2"],)), out
    assert conn._sock is not None
    print("ok   error then 'Z': the limit stops, connection usable")


def test_log_dir_length_zero_is_accepted():
    good = h.P + h.ONE + h.fr(b"D", b"\x80" + h.val(b"r2")) + \
        h.tag(b"SELECT") + h.Z
    old = os.getcwd()
    with tempfile.TemporaryDirectory() as d:
        os.chdir(d)
        try:
            for frames in (
                    _e_len0(),
                    _e_len(1, b"\0T\0" + struct.pack("!i", 1)
                           + struct.pack("!i", 0))):
                out, conn = h.run([h.P + frames + h.Z, good],
                                  sqls=("select 1", "select 2"))
                assert out[0][0] == "ok", out
                assert out[1] == ("ok", (["r2"],)), out
                assert conn._sock is not None
        finally:
            os.chdir(old)
    print("ok   log folder length 0 (and 1, empty name): accepted")


def test_log_dir_length_zero_in_drain():
    err = h.fr(b"E", b"ERROR:  load failed\n\0")
    good = h.P + h.ONE + h.fr(b"D", b"\x80" + h.val(b"r2")) + \
        h.tag(b"SELECT") + h.Z
    old = os.getcwd()
    with tempfile.TemporaryDirectory() as d:
        os.chdir(d)     # the reader writes the log file to the folder
        try:
            out, conn = h.run([err + _e_len0() + h.Z, good],
                              sqls=("insert 1", "select 2"))
        finally:
            os.chdir(old)
    assert "load failed" in out[0][1], out
    assert out[1] == ("ok", (["r2"],)), out
    assert conn._sock is not None
    print("ok   log folder length 0 after an error: read on to Z")


def test_invalid_log_dir_lengths_are_refused():
    for n in (-1, core._MAX_EXT_NAME + 1):
        out, conn = h.run([h.P + _e_len(n) + h.Z], sqls=("select 1",))
        kind, text = out[0]
        assert kind is not None and kind != "ok", out
        assert "log directory length" in text, out
        assert conn._sock is None, n
    print("ok   log folder length -1 and above the cap: refused, closed")


if __name__ == "__main__":
    test_error_without_z_is_bounded()
    test_error_with_z_is_not_cut()
    test_log_dir_length_zero_is_accepted()
    test_log_dir_length_zero_in_drain()
    test_invalid_log_dir_lengths_are_refused()
