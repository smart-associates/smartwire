"""Offline: VARBINARY and ST_GEOMETRY results are bytes (issue #341).

Runs the real Connection.Res_read_dbos_tuple on an in-memory row.
No appliance is necessary.
Run: python3 test/varbinary_bytes_341_test.py
"""
import io
import logging
import os
import sys
import types
from collections import deque

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402


def decode(fldtype, payload, encoding="latin9"):
    field = (len(payload) + 2).to_bytes(2, "little") + payload
    data = b"\x00\x00\x00" + field          # 2 length bytes + 1 null bitmap
    stream = io.BytesIO(core.i_pack(0) + core.i_pack(len(data)) + data)
    conn = object.__new__(core.Connection)
    conn._read = stream.read
    conn.log = logging.getLogger("varbinary-341-test")
    conn._char_varchar_encoding = encoding
    conn._client_encoding = "utf8"
    conn.CTable_FieldAt = lambda tupdesc, d, i: field
    conn.CTable_i_fieldSize = lambda tupdesc, i: len(field)
    conn.CTable_i_fieldType = lambda tupdesc, i: fldtype
    tupdesc = types.SimpleNamespace(numFields=1, field_physField=[0],
                                    nullsAllowed=0)
    cursor = types.SimpleNamespace(_cached_rows=deque())
    core.Connection.Res_read_dbos_tuple(conn, cursor, tupdesc)
    return cursor._cached_rows[0][0]


def test_all_256_byte_values():
    data = bytes(range(256))
    for fldtype in (core.NzTypeVarBinary, core.NzTypeGeometry):
        for enc in ("latin9", "utf8"):
            got = decode(fldtype, data, enc)
            assert isinstance(got, bytes), (fldtype, enc, type(got))
            assert got == data, (fldtype, enc)
    print("ok   VARBINARY and ST_GEOMETRY: bytes, all 256 values intact")


def test_empty():
    got = decode(core.NzTypeVarBinary, b"")
    assert got == b"" and isinstance(got, bytes), repr(got)
    print("ok   empty VARBINARY is b''")


def test_varchar_still_str():
    got = decode(core.NzTypeVarChar, "a€".encode("latin9"))
    assert got == "a€", repr(got)
    print("ok   VARCHAR is still str")


def test_bytes_parameter_renders_hex():
    conn = object.__new__(core.Connection)
    sql = core.Connection.Prepare(conn, None, "INSERT INTO t VALUES (?)",
                                  (bytes(range(256)),))
    assert sql.endswith("(x'" + bytes(range(256)).hex() + "')"), sql[:60]
    print("ok   bytes parameter goes as x'..'")


if __name__ == "__main__":
    test_all_256_byte_values()
    test_empty()
    test_varchar_still_str()
    test_bytes_parameter_renders_hex()
    print("all ok")
