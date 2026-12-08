"""Offline: table results are typed, as the text path gives (issue #342).

Runs the real Connection.Res_read_dbos_tuple, handle_ROW_DESCRIPTION and
Cursor description on in-memory data. No appliance is necessary.
Run: python3 test/typed_values_342_test.py
"""
import datetime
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

J2000 = core.date2j(2000, 1, 1)


def decode(fldtype, field, fldlen=None, text_values=False):
    data = b"\x00\x00\x00" + field
    stream = io.BytesIO(core.i_pack(0) + core.i_pack(len(data)) + data)
    conn = object.__new__(core.Connection)
    conn._read = stream.read
    conn.log = logging.getLogger("typed-342-test")
    conn._char_varchar_encoding = "latin9"
    conn._client_encoding = "utf8"
    if text_values:
        conn._text_values = True
    conn.CTable_FieldAt = lambda tupdesc, d, i: field
    conn.CTable_i_fieldSize = lambda tupdesc, i: (
        len(field) if fldlen is None else fldlen)
    conn.CTable_i_fieldType = lambda tupdesc, i: fldtype
    tupdesc = types.SimpleNamespace(numFields=1, field_physField=[0],
                                    nullsAllowed=0)
    cursor = types.SimpleNamespace(_cached_rows=deque())
    core.Connection.Res_read_dbos_tuple(conn, cursor, tupdesc)
    return cursor._cached_rows[0][0]


def i32(v):
    return struct.pack("<i", v)


def i64(v):
    return struct.pack("<q", v)


def days(y, m, d):
    return core.date2j(y, m, d) - J2000


def test_date_time_timestamp_typed():
    d = decode(core.NzTypeDate, i32(days(2024, 1, 2)))
    assert d == datetime.date(2024, 1, 2), repr(d)
    t = decode(core.NzTypeTime, i64(((10 * 60 + 11) * 60 + 12) * 10 ** 6))
    assert t == datetime.time(10, 11, 12), repr(t)
    us = days(2024, 1, 2) * 86400 * 10 ** 6 + (10 * 3600 + 5) * 10 ** 6 + 7
    ts = decode(core.NzTypeTimestamp, i64(us))
    assert ts == datetime.datetime(2024, 1, 2, 10, 0, 5, 7), repr(ts)
    print("ok   DATE, TIME, TIMESTAMP from a table: date, time, datetime")


def test_bc_raises_when_typed():
    for fldtype, raw in ((core.NzTypeDate, i32(days(-43, 3, 15))),
                         (core.NzTypeTimestamp,
                          i64(days(-43, 3, 15) * 86400 * 10 ** 6))):
        try:
            got = decode(fldtype, raw)
        except core.DataError:
            continue
        raise AssertionError("BC value decoded as %r" % (got,))
    print("ok   BC DATE and TIMESTAMP raise DataError when typed")


def test_text_values_option_keeps_str():
    d = decode(core.NzTypeDate, i32(days(2024, 1, 2)), text_values=True)
    assert d == "2024-01-02", repr(d)
    d = decode(core.NzTypeDate, i32(days(-43, 3, 15)), text_values=True)
    assert d == "0044-03-15 BC", repr(d)
    print("ok   text_values=True: str, BC keeps its marker")


def test_nchar_padded():
    body = "ab".encode("utf8")
    field = (len(body) + 2).to_bytes(2, "little") + body
    assert decode(core.NzTypeNChar, field, fldlen=4) == "ab  "
    assert decode(core.NzTypeNVarChar, field, fldlen=4) == "ab"
    print("ok   NCHAR(4) 'ab' is 'ab  ' as on the text path; NVARCHAR is not")


def test_text_path_timestamp():
    f = core._typed_timestamp
    assert f("2024-01-02 10:11:12") == datetime.datetime(2024, 1, 2, 10, 11, 12)
    assert f("0099-01-01 01:02:03.5") == \
        datetime.datetime(99, 1, 1, 1, 2, 3, 500000)
    try:
        f("0044-03-15 10:00 BC")
    except core.DataError:
        pass
    else:
        raise AssertionError("BC timestamp text did not raise")
    print("ok   text-path TIMESTAMP: datetime; BC raises")


def test_description_has_7_items():
    cur = object.__new__(core.Cursor)
    cur._c = types.SimpleNamespace(_client_encoding="utf8")
    cur.ps = {"row_desc": [{"name": b"N", "type_oid": 1700}]}
    desc = core.Cursor._getDescription(cur)
    assert len(desc[0]) == 7 and desc[0][:2] == ("N", 1700), desc
    print("ok   description items have 7 fields")


if __name__ == "__main__":
    test_date_time_timestamp_typed()
    test_bc_raises_when_typed()
    test_text_values_option_keeps_str()
    test_nchar_padded()
    test_text_path_timestamp()
    test_description_has_7_items()
    print("all ok")
