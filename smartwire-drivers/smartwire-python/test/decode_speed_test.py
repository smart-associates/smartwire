"""Offline: the fast row decode gives the values of the old decode, and it
does no logging work when DEBUG is off.

Speed pass of Res_read_dbos_tuple. Every shortcut is checked against the old
code path that it replaces (NUMERIC through 128-bit digit arrays, DATE and
TIMESTAMP through text). No appliance is necessary.
Run: python3 test/decode_speed_test.py
"""
import datetime
import io
import logging
import os
import random
import struct
import sys
import types
from collections import deque
from decimal import Decimal

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core, numeric  # noqa: E402


def old_numeric(words, prec, scale):
    buf = numeric.PYTHON_numeric_load_var(list(words), prec, scale,
                                          len(words))
    return numeric.get_str_from_var(buf, buf.rscale)


def num_parts_of(prec):
    return 1 if prec <= 9 else 2 if prec <= 18 else 4


def words_of(value, parts):
    v = value & ((1 << (32 * parts)) - 1)
    return [(v >> (32 * (parts - 1 - i))) & 0xffffffff for i in range(parts)]


def test_numeric_equals_old_path():
    rnd = random.Random(7)
    checked = 0
    for prec in (1, 4, 9, 10, 18, 19, 30, 38):
        parts = num_parts_of(prec)
        limit = min(10 ** prec - 1, (1 << (32 * parts - 1)) - 1)
        values = [0, 1, -1, limit, -limit, 10, -10, 12345, -12345]
        values += [rnd.randint(-limit, limit) for _ in range(300)]
        for value in values:
            for scale in sorted({0, 1, prec // 2, prec - 1, prec} & set(
                    range(0, 38))):
                words = words_of(value, parts)
                raw = b"".join(struct.pack("<I", w) for w in words)
                want = old_numeric(words, prec, scale)
                got = numeric.fast_numeric_text(raw, parts, parts, scale)
                assert got == want, (prec, scale, value, got, want)
                assert Decimal(got) == Decimal(want)
                checked += 1
    print("ok   numeric: %d values equal the old path" % checked)


def test_numeric_falls_back_when_unsure():
    raw = struct.pack("<II", 5, 0)
    assert numeric.fast_numeric_text(raw, 2, 4, 2) is None  # count differs
    assert numeric.fast_numeric_text(raw[:4], 2, 2, 2) is None  # short field
    assert numeric.fast_numeric_text(raw, 2, 2, 38) is None  # scale
    big = b"".join(struct.pack("<I", w)
                   for w in words_of(10 ** 38 + 5, 4))
    assert numeric.fast_numeric_text(big, 4, 4, 0) is None  # 39 digits
    print("ok   numeric: unusual input takes the old path")


def test_date_equals_text_path():
    j2000 = core.date2j(2000, 1, 1)
    days = list(range(-800000, -700000, 997)) + list(range(-720000, 3000000,
                                                          1511))
    days += [0, 1, -1, -j2000, -j2000 - 1, 2900000, 2958465, 2958466]
    for n in days:
        for _ in (0, 1):  # the second pass reads the cache
            try:
                want = core._typed_date(core._dbos_date_text(n))
            except Exception as e:  # noqa: BLE001
                want = type(e)
            try:
                got = core._typed_date_of_days(n)
            except Exception as e:  # noqa: BLE001
                got = type(e)
            assert got == want and type(got) is type(want), (n, got, want)
    print("ok   date: typed value equals the text path, BC still raises")


def test_timestamp_equals_text_path():
    rnd = random.Random(11)
    j2000 = core.date2j(2000, 1, 1)
    day = 86400000000
    values = [0, 1, -1, 999999, day, -day, 12 * 3600 * 10 ** 6 + 345678]
    values += [rnd.randint(-210000000000 * 10 ** 6 // 1000, 10 ** 17)
               for _ in range(3000)]
    values += [(-j2000 - 1) * day, -j2000 * day, (-j2000 * day) - 1,
               (2958466 - 100) * day]
    checked = 0
    for n in values:
        try:
            ts = core.timestamp2struct(n)
            want = core._typed_timestamp(core._dbos_timestamp_text(ts))
        except Exception as e:  # noqa: BLE001
            want = type(e)
        fast = core._typed_datetime_of_micros(n)
        if fast is None:
            # The text path decides. The caller then runs the old code.
            continue
        assert not isinstance(want, type), (n, fast, want)
        assert fast == want and type(fast) is type(want), (n, fast, want)
        checked += 1
    assert checked > 1000
    print("ok   timestamp: %d values equal the text path" % checked)


def test_bitmap_table():
    for b in range(256):
        assert core._BYTE_BITS[b] == core.decimalToBinary(b, 8)
    print("ok   null bitmap table equals decimalToBinary")


class CountingLog:
    """A logger that counts debug calls and reports its level."""

    def __init__(self, debug_on):
        self.debug_on = debug_on
        self.calls = 0

    def isEnabledFor(self, level):
        return self.debug_on or level > logging.DEBUG

    def debug(self, *a, **k):
        self.calls += 1


COLS = [  # (type, fldlen, raw field bytes, typed value)
    (core.NzTypeInt, 4, struct.pack("<i", -7), -7),
    (core.NzTypeInt8, 8, struct.pack("<q", 10000000001), 10000000001),
    (core.NzTypeDouble, 8, struct.pack("<d", -2.5e10), -2.5e10),
    (core.NzTypeBool, 1, b"\x01", True),
    (core.NzTypeDate, 4, struct.pack("<i", -365), datetime.date(1999, 1, 1)),
    (core.NzTypeTimestamp, 8, struct.pack("<q", 86400000000 + 3661000042),
     datetime.datetime(2000, 1, 2, 1, 1, 1, 42)),
    (core.NzTypeNumeric, 8, struct.pack("<II", 0xffffffff, 0xfffffff0 + 0),
     Decimal("-0.0016")),
]


def decode(cols, debug_on, text_values=False, null_cols=()):
    # One row with all columns; fixed offsets are the running sum.
    body = b""
    offsets = []
    for _, _, raw, _ in cols:
        offsets.append(len(body))
        body += raw
    bits = bytearray((len(cols) + 7) // 8)
    for c in null_cols:
        bits[c // 8] |= 1 << (c % 8)
    data = b"\x00\x00" + bytes(bits) + body
    base = 2 + (len(cols) + 7) // 8
    stream = io.BytesIO(core.i_pack(0) + core.i_pack(len(data)) + data)
    log = CountingLog(debug_on)
    conn = object.__new__(core.Connection)
    conn._read = stream.read
    conn.log = log
    conn._char_varchar_encoding = "latin9"
    conn._client_encoding = "utf8"
    conn._text_values = text_values
    conn.CTable_FieldAt = lambda t, d, i: d[base + offsets[i]:]
    conn.CTable_i_fieldSize = lambda t, i: cols[i][1]
    conn.CTable_i_fieldType = lambda t, i: cols[i][0]
    conn.CTable_i_fieldPrecision = lambda t, i: 18
    conn.CTable_i_fieldScale = lambda t, i: 4
    conn.CTable_i_fieldNumericDigit32Count = lambda t, i: 2
    tupdesc = types.SimpleNamespace(
        numFields=len(cols), field_physField=list(range(len(cols))),
        nullsAllowed=1 if null_cols else 0)
    cursor = types.SimpleNamespace(_cached_rows=deque())
    core.Connection.Res_read_dbos_tuple(conn, cursor, tupdesc)
    return cursor._cached_rows[0], log


def test_row_values():
    row, _ = decode(COLS, False)
    want = [c[3] for c in COLS]
    assert row == want and [type(x) for x in row] == [type(x) for x in want], row
    row, _ = decode(COLS, True)
    assert row == want
    row, _ = decode(COLS, False, text_values=True)
    assert row[4] == "1999-01-01" and row[5] == "2000-01-02 01:01:01.000042"
    assert row[6] == "-0.0016"
    print("ok   a row of 7 types decodes to the expected values")


def test_null_bitmap_in_a_row():
    cols = COLS + COLS[:2]          # 9 columns: the bitmap is 2 bytes
    row, _ = decode(cols, False, null_cols=(1, 8))
    want = [c[3] for c in cols]
    want[1] = want[8] = None
    assert row == want, row
    print("ok   null bitmap: columns 2 and 9 are NULL, the rest keep values")


def test_debug_off_does_no_log_work():
    _, log = decode(COLS, False)
    assert log.calls == 0, "debug was called %d times with DEBUG off" % log.calls
    _, log = decode(COLS, True)
    assert log.calls == 3 + len(COLS), log.calls
    print("ok   DEBUG off: 0 log calls; DEBUG on: %d" % log.calls)


if __name__ == "__main__":
    for name, fn in sorted(globals().items()):
        if name.startswith("test_"):
            fn()
    print("all ok")
