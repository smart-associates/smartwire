"""Offline regression test for #123: a server-sent external-table file name
with no NUL terminator must fail at _MAX_EXT_NAME bytes and close the
connection, not buffer without bound. Runs the REAL Connection.xferTable and
_read_ext_cname. No appliance, no network.
Run: python3 test/exttab_name_cap_123_test.py   (or pytest)
"""
import logging
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402


def _conn(stream):
    def read(n):
        if n > len(stream):
            raise core.ConnectionClosedError("end of test stream")
        out = bytes(stream[:n])
        del stream[:n]
        return out

    conn = core.Connection.__new__(core.Connection)
    conn._usock = None
    conn._read, conn._write = read, bytearray().extend
    conn._flush = lambda: None
    conn._client_encoding = "utf8"
    conn._extab_load_error = None
    conn._extab_refused = None
    conn._local_data_dir = None
    conn.log = logging.getLogger("sec-123")
    closed = []
    conn.close = lambda: closed.append(True)
    return conn, closed


def test_load_name_without_nul_is_capped():
    total = 4 + 4 * core._MAX_EXT_NAME
    stream = bytearray(b"\0" * 4 + b"A" * (4 * core._MAX_EXT_NAME))
    conn, closed = _conn(stream)
    try:
        conn.xferTable()
        raise AssertionError("no error for an unterminated name")
    except core.InterfaceError as e:
        assert "external table file name" in str(e), e
    consumed = total - len(stream)
    assert consumed <= 4 + core._MAX_EXT_NAME, consumed
    assert closed, "connection not closed"
    print("ok   'l' name capped after %d bytes, connection closed" % consumed)


def test_name_below_cap_is_accepted():
    name = b"B" * (core._MAX_EXT_NAME - 1)
    conn, closed = _conn(bytearray(name + b"\0"))
    assert conn._read_ext_cname() == name
    assert not closed
    print("ok   name of %d bytes accepted" % len(name))


if __name__ == "__main__":
    test_load_name_without_nul_is_capped()
    test_name_below_cap_is_accepted()
    print("PASS exttab_name_cap_123_test")
