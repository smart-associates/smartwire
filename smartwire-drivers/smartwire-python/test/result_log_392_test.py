"""Offline: the DEBUG log never shows result values (issue #392).

Before the fix Res_read_dbos_tuple logged "field=N ... value=<value>" for
every field and "Actual message is: <the record bytes>". Runs the real
Connection.Res_read_dbos_tuple on an in-memory row with logLevel DEBUG.
No appliance is necessary. Run: python3 test/result_log_392_test.py
"""
import io
import logging
import os
import struct
import sys
import types
from collections import deque

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402

SECRET = "Tok3n-s3cret-392"


def decode(fldtype, field):
    data = b"\x00\x00\x00" + field          # 2 length bytes + 1 null bitmap
    stream = io.BytesIO(core.i_pack(0) + core.i_pack(len(data)) + data)
    log = logging.getLogger("result-log-392-%d" % fldtype)
    log.setLevel(logging.DEBUG)
    log.propagate = False
    buf = io.StringIO()
    log.addHandler(logging.StreamHandler(buf))
    conn = object.__new__(core.Connection)
    conn._read = stream.read
    conn.log = log
    conn._char_varchar_encoding = "latin9"
    conn._client_encoding = "utf8"
    conn._text_values = False
    conn.CTable_FieldAt = lambda tupdesc, d, i: field
    conn.CTable_i_fieldSize = lambda tupdesc, i: len(field)
    conn.CTable_i_fieldType = lambda tupdesc, i: fldtype
    tupdesc = types.SimpleNamespace(numFields=1, field_physField=[0],
                                    nullsAllowed=0)
    cursor = types.SimpleNamespace(_cached_rows=deque())
    core.Connection.Res_read_dbos_tuple(conn, cursor, tupdesc)
    return cursor._cached_rows[0][0], buf.getvalue()


def _varying(text):
    payload = text.encode("latin9")
    return (len(payload) + 2).to_bytes(2, "little") + payload


def test_varchar_value_not_logged():
    value, log = decode(core.NzTypeVarChar, _varying(SECRET))
    assert value == SECRET            # the result itself is unchanged
    assert SECRET not in log, log
    assert SECRET.encode() not in log.encode()
    assert "Actual message is" in log and "bytes" in log
    assert "len=%d" % len(SECRET) in log, log


def test_char_value_not_logged():
    value, log = decode(core.NzTypeChar, SECRET.encode("latin9"))
    assert value == SECRET
    assert SECRET not in log, log


def test_int_value_not_logged():
    value, log = decode(core.NzTypeInt, struct.pack("<i", 424242392))
    assert value == 424242392
    assert "424242392" not in log, log


def test_record_bytes_not_logged():
    # The old line was "Actual message is: b'...'" with the record bytes.
    _, log = decode(core.NzTypeVarChar, _varying(SECRET))
    assert "b'" not in log, log


if __name__ == "__main__":
    for name, fn in sorted(globals().items()):
        if name.startswith("test_"):
            fn()
            print("ok", name)
