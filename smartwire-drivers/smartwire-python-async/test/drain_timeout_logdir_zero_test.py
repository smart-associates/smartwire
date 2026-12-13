"""Offline: (1) the drain after a server error has a time limit; (2) a log
folder name of length 0 in an 'e' frame of a drain is accepted.

(1) The fake server sends 'E' and then nothing (no 'Z'). Before the fix the
driver waited without end. Now it closes the connection after drain_timeout
and raises SmartWireError. (2) Length 0 sends no bytes after the length
word; before the fix the drain refused it as malformed. A negative length
is still refused.
Run: python3 test/drain_timeout_logdir_zero_test.py
"""
import asyncio
import os
import struct
import sys
import time
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hostile_frames_739_test as h  # noqa: E402
from smartwire_async import Connection  # noqa: E402

ERR = h.frame(b"E", b"ERROR:  load failed\n\0")
GOOD = h.ONE + h.frame(b"D", b"\x80" + h.val(b"r2")) + h.SEL + h.Z


def e_len0():
    return (b"e" + b"\xff" * 4 + struct.pack(">i", 0) + b"T\0"
            + struct.pack(">i", 1) + struct.pack(">i", 3) + b"LOG"
            + struct.pack(">i", 0))


def test_error_without_z_is_bounded():
    with mock.patch.object(Connection, "_drain_timeout", 0.6):
        t0 = time.monotonic()
        out = asyncio.run(h.run([ERR, GOOD], ["select 1", "select 2"]))
        took = time.monotonic() - t0
    assert out[0][0] == "err", out
    assert "no ReadyForQuery within" in out[0][1], out
    assert "connection is closed" in out[0][1], out
    assert out[1][0] == "err", ("the connection must stay closed", out)
    assert took < 3, took
    print(f"ok   error with no 'Z': closed after the limit ({took:.1f} s)")


def test_error_with_z_is_not_cut():
    with mock.patch.object(Connection, "_drain_timeout", 0.6):
        out = asyncio.run(h.run([ERR + h.Z, GOOD + h.Z[:0]],
                                ["select 1", "select 2"]))
    assert out[0][0] == "err" and "load failed" in out[0][1], out
    assert out[1][0] == "ok", out
    print("ok   error then 'Z': connection usable")


def test_log_dir_length_zero_in_drain():
    out = asyncio.run(h.run([ERR + e_len0() + h.Z, GOOD],
                            ["select 1", "select 2"]))
    assert out[0][0] == "err" and "load failed" in out[0][1], out
    assert out[1][0] == "ok", out
    print("ok   log folder length 0 after an error: read on to Z")


def test_negative_log_dir_length_is_refused():
    bad = b"e" + b"\xff" * 4 + struct.pack(">i", -1)
    out = asyncio.run(h.run([ERR + bad + h.Z, GOOD],
                            ["select 1", "select 2"]))
    assert out[0][0] == "err" and "log directory length" in out[0][1], out
    assert out[1][0] == "err", out
    print("ok   log folder length -1: refused, connection closed")


if __name__ == "__main__":
    test_error_without_z_is_bounded()
    test_error_with_z_is_not_cut()
    test_log_dir_length_zero_in_drain()
    test_negative_log_dir_length_is_refused()
