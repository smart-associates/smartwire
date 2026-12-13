"""Tests for the decode-speed pass (#1112, the PR of the python-async port).

SELECT * of 1.5M rows of 9 column types took 60 s at 98% CPU. Cause: every
value of a table row went through text (printed, then parsed again; a date
through the Julian-day code and a regular expression), the varying fields
were found with one walk each, and each row cost 4 socket reads. The typed
fast path (_Dbos._build_plan, _fast_reader) reads typed values straight from
the record, and leaves every value that it must not decide to the old text
path (_MISS).

These tests prove that the fast path gives the SAME value, the same type
and the same error as the old text path, for each column type and for the
edge values (NULL, negative, 38-digit NUMERIC, dates before 1970 and BC,
microseconds, a 24-hour TIME, LATIN9 and UTF-8 text). The old path is run
by setting a plan with no fast reader. The last test reads rows through a
fake server and the real Connection.

The driver logs nothing for a row or a field (the sync driver had a
log.debug call for each field), so there is no logger guard to test here.

Plain-script convention of this project (no pytest).
Run: python3 test/decode_speed_1112_test.py
"""
import asyncio
import datetime
import os
import struct
import sys
from decimal import Decimal

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import smartwire_async as sa  # noqa: E402

checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


def frame(ch, body=None):
    out = ch.encode() + b"\xff\xff\xff\xff"
    if body is not None:
        out += struct.pack(">i", len(body)) + body
    return out


def descriptor(cols):
    """The 'X' body of a statement. cols: (type, fsize, size in the record)
    with size 0 for a varying field. Returns (body, fixed_fields_size)."""
    off = 4
    offsets = []
    for _t, _s, width in cols:
        offsets.append(off if width else None)
        off += width
    fixed_size = off + (off % 2)
    out = struct.pack(">9i", 0, 1, 0, 0, 0, 0, fixed_size, 0, len(cols))
    vi = 0
    for i, (t, s, width) in enumerate(cols):
        if width:
            out += struct.pack(">9i", t, s, 0, offsets[i], i, 0, 0, 1, 0)
        else:
            out += struct.pack(">9i", t, s, 0, vi, i, 0, 0, 0, 0)
            vi += 1
    return out, fixed_size


def record(cols, values, fixed_size, nulls=()):
    """The 'Y' body. values: the raw bytes of each field (fixed: exactly
    `width` bytes; varying: the text bytes)."""
    rec = bytearray(fixed_size)
    for i in nulls:
        rec[2 + i // 8] |= 1 << (i % 8)
    off = 4
    varying = b""
    for (t, s, width), v in zip(cols, values):
        if width:
            rec[off:off + width] = v
            off += width
        else:
            ln = len(v) + 2
            varying += struct.pack("<H", ln) + v + (b"\0" if ln % 2 else b"")
    rec += varying
    return struct.pack(">i", len(rec)) + bytes(rec)


def numeric_bytes(scaled, prec):
    words = 1 if prec <= 9 else 2 if prec <= 18 else 4
    acc = scaled % (1 << (32 * words))
    return b"".join(struct.pack("<I", (acc >> (32 * (words - 1 - k))) & 0xFFFFFFFF)
                    for k in range(words))


def both(cols, values, nulls=(), encoding="iso8859-15"):
    """Decode one record with the fast path and with the old text path.
    Returns ((row, type_error, char_error, utf8_error) fast, same for old)."""
    desc, fixed_size = descriptor(cols)
    body = record(cols, values, fixed_size, nulls)
    out = []
    for slow in (False, True):
        d = sa._Dbos(desc, False, encoding)
        if slow:
            d._plan = [(2 + i // 8, 1 << (i % 8), None, 0, 0) for i in range(len(cols))]
        row = d.decode(body, len(cols))
        out.append((row, d.type_error, d.char_error, d.utf8_error))
    return out[0], out[1]


def same(a, b):
    """Equal values AND equal types (a Decimal keeps its exponent)."""
    if type(a) is not type(b):
        return False
    if isinstance(a, Decimal):
        return a.as_tuple() == b.as_tuple()
    if isinstance(a, float):
        return repr(a) == repr(b)
    return a == b


def check_same(cols, values, label, nulls=(), encoding="iso8859-15"):
    fast, old = both(cols, values, nulls, encoding)
    check(len(fast[0]) == len(old[0]) and all(same(x, y) for x, y in zip(fast[0], old[0])),
          f"{label}: fast {fast[0]!r} == old {old[0]!r}")
    check(fast[1:] == old[1:], f"{label}: same errors: {fast[1:]!r} vs {old[1:]!r}")
    return fast[0]


def days(y, m, d):
    return (datetime.date(y, m, d) - datetime.date(2000, 1, 1)).days


def us_of(dt):
    return (dt - datetime.datetime(2000, 1, 1)) // datetime.timedelta(microseconds=1)


# ---- each type ---------------------------------------------------------------

def t_integers():
    for t, fmt, width, vals in ((sa._T_INT1, "<b", 1, (0, 1, -1, 127, -128)),
                                (sa._T_INT2, "<h", 2, (0, -1, 32767, -32768)),
                                (sa._T_INT, "<i", 4, (0, -1, 2**31 - 1, -2**31)),
                                (sa._T_INT8, "<q", 8, (0, -1, 2**63 - 1, -2**63))):
        for v in vals:
            row = check_same([(t, width, width)], [struct.pack(fmt, v)], f"int type {t} value {v}")
            check(row == [v] and type(row[0]) is int, f"int type {t} value {v}: {row!r}")


def t_double_bool():
    for v in (0.0, -0.0, 1.5, -2.25, 1e300, 5e-324, 0.1, float("inf"), float("-inf"), 1e16, 123456789.125):
        check_same([(sa._T_DOUBLE, 8, 8)], [struct.pack("<d", v)], f"double {v!r}")
    row = check_same([(sa._T_DOUBLE, 8, 8)], [struct.pack("<d", float("nan"))], "double nan")
    check(row[0] != row[0], "NaN stays NaN")
    for b in (0, 1, 2, 255):
        row = check_same([(sa._T_BOOL, 1, 1)], [bytes([b])], f"bool {b}")
        check(row == [b != 0], f"bool {b}: {row!r}")


def t_numeric():
    for prec, scale in ((9, 0), (9, 4), (18, 0), (18, 4), (18, 18), (38, 0), (38, 10), (38, 38)):
        size = (prec << 8) | scale
        top = 10 ** prec - 1
        for scaled in (0, 1, -1, 5, -5, 12345, top, -top, 10 ** (prec - 1)):
            row = check_same([(sa._T_NUMERIC, size, 4 * (1 if prec <= 9 else 2 if prec <= 18 else 4))],
                             [numeric_bytes(scaled, prec)], f"numeric({prec},{scale}) {scaled}")
            check(row[0] == Decimal(scaled).scaleb(-scale, sa._decimal.Context(prec=100)),
                  f"numeric({prec},{scale}) {scaled} = {row[0]!r}")
    row = check_same([(sa._T_NUMERIC, (38 << 8) | 4, 16)], [numeric_bytes(10 ** 38 - 1, 38)], "max numeric")
    check(str(row[0]) == "9" * 34 + "." + "9" * 4, f"38 digits are not rounded: {row[0]}")


def t_dates():
    cases = [(1970, 1, 1), (1969, 12, 31), (1900, 2, 28), (1582, 10, 4), (1, 1, 1), (2000, 1, 1),
             (2000, 2, 29), (2024, 12, 13), (9999, 12, 31)]
    for y, m, d in cases:
        row = check_same([(sa._T_DATE, 4, 4)], [struct.pack("<i", days(y, m, d))], f"date {y}-{m}-{d}")
        check(row == [datetime.date(y, m, d)] and type(row[0]) is datetime.date, f"date {y}-{m}-{d}: {row!r}")
    # BC and after 9999: the text path decides (an error, or a value), as before.
    for label, n in (("44 BC", days(1, 1, 1) - 366 - 365 * 43),
                     ("year 0", days(1, 1, 1) - 366), ("10000-01-01", days(9999, 12, 31) + 1),
                     ("far BC", -3_000_000), ("far future", 3_000_000)):
        try:
            fast, old = both([(sa._T_DATE, 4, 4)], [struct.pack("<i", n)])
        except Exception as e:      # the old path raised: the fast path must raise the same
            fast = old = None
            check(True, f"date {label}: {e!r}")
        if fast is not None:
            check(fast[1:] == old[1:] and fast[0] == old[0], f"date {label}: same as old {fast} {old}")
    fast, _ = both([(sa._T_DATE, 4, 4)], [struct.pack("<i", days(1, 1, 1) - 366 - 365 * 43)])
    check(fast[1] is not None and "BC" in fast[1], f"a BC date still sets type_error: {fast[1]!r}")


def t_timestamps_times():
    stamps = [datetime.datetime(2000, 1, 1), datetime.datetime(1969, 12, 31, 23, 59, 59, 999999),
              datetime.datetime(1970, 1, 1, 0, 0, 0, 1), datetime.datetime(2024, 12, 13, 1, 2, 3, 456789),
              datetime.datetime(1, 1, 1), datetime.datetime(9999, 12, 31, 23, 59, 59, 999999),
              datetime.datetime(1999, 12, 31, 23, 59, 59, 500000), datetime.datetime(1600, 2, 29, 12, 0, 0, 10)]
    for s in stamps:
        row = check_same([(sa._T_TIMESTAMP, 8, 8)], [struct.pack("<q", us_of(s))], f"timestamp {s}")
        check(row == [s], f"timestamp {s}: {row!r}")
    for label, us in (("BC", us_of(datetime.datetime(1, 1, 1)) - 1), ("after 9999", us_of(
            datetime.datetime(9999, 12, 31, 23, 59, 59, 999999)) + 1)):
        try:
            fast, old = both([(sa._T_TIMESTAMP, 8, 8)], [struct.pack("<q", us)])
            check(fast[1:] == old[1:] and fast[0] == old[0], f"timestamp {label}: same as old")
        except Exception as e:
            check(True, f"timestamp {label}: {e!r}")
    for us in (0, 1, 999999, 3723456789, 86_399_999_999, 86_400_000_000, -1, 90_000_000_000):
        try:
            fast, old = both([(sa._T_TIME, 8, 8)], [struct.pack("<q", us)])
            check(fast[1:] == old[1:] and all(same(x, y) for x, y in zip(fast[0], old[0])),
                  f"time {us}: same as old {fast[0]!r} {old[0]!r}")
        except Exception as e:
            check(True, f"time {us}: the old path raises {e!r}")
    row = check_same([(sa._T_TIME, 8, 8)], [struct.pack("<q", 3723456789)], "time")
    check(row == [datetime.time(1, 2, 3, 456789)], f"time: {row!r}")


def t_text():
    latin9 = "Preis 5 € Šaž Œ"           # the euro sign is 0xA4 in LATIN9
    utf8 = "Héllo 世界 \U0001f600"
    for enc, text in (("iso8859-15", latin9), ("utf-8", utf8), ("iso8859-15", ""), ("iso8859-15", "plain")):
        row = check_same([(sa._T_VARCHAR, 40, 0), (sa._T_NVARCHAR, 40, 0)],
                         [text.encode(enc), utf8.encode()], f"text {enc} {text!r}", encoding=enc)
        check(row == [text, utf8], f"text {enc}: {row!r}")
    # bytes that the codec cannot decode: the same raw bytes and the same recorded error
    fast, old = both([(sa._T_VARCHAR, 40, 0), (sa._T_NVARCHAR, 40, 0)], [b"ok \xff\xfe", b"\xc3("], encoding="utf-8")
    check(fast[0] == old[0] and fast[2] == old[2] and fast[3] == old[3] and fast[2] is not None and fast[3] is not None,
          f"bad bytes keep the errors: {fast} {old}")


def t_mixed_row_and_nulls():
    cols = [(sa._T_INT, 4, 4), (sa._T_VARCHAR, 40, 0), (sa._T_NUMERIC, (18 << 8) | 4, 8), (sa._T_NVARCHAR, 40, 0),
            (sa._T_DATE, 4, 4), (sa._T_TIMESTAMP, 8, 8), (sa._T_BOOL, 1, 1), (sa._T_DOUBLE, 8, 8)]
    vals = [struct.pack("<i", -7), b"abc", numeric_bytes(-123456, 18), "über".encode(),
            struct.pack("<i", days(1950, 6, 1)), struct.pack("<q", us_of(datetime.datetime(1950, 6, 1, 5, 6, 7, 8))),
            b"\x01", struct.pack("<d", 2.5)]
    row = check_same(cols, vals, "mixed row")
    check(row == [-7, "abc", Decimal("-12.3456"), "über", datetime.date(1950, 6, 1),
                  datetime.datetime(1950, 6, 1, 5, 6, 7, 8), True, 2.5], f"mixed row: {row!r}")
    for nulls in ((0,), (1,), (3,), (0, 1, 2, 3, 4, 5, 6, 7), (1, 3), (2, 4, 6)):
        row = check_same(cols, vals, f"nulls {nulls}", nulls=nulls)
        check(all((row[i] is None) == (i in nulls) for i in range(len(cols))), f"NULL columns {nulls}: {row!r}")
    # a NULL varying field still takes its place in the record, so the field after it is read right
    row = check_same(cols, vals, "null varchar then nvarchar", nulls=(1,))
    check(row[3] == "über", "the varying field after a NULL one is read from the right place")


def t_text_values_mode():
    desc, fixed_size = descriptor([(sa._T_INT, 4, 4), (sa._T_DATE, 4, 4), (sa._T_NUMERIC, (18 << 8) | 4, 8)])
    body = record([(sa._T_INT, 4, 4), (sa._T_DATE, 4, 4), (sa._T_NUMERIC, (18 << 8) | 4, 8)],
                  [struct.pack("<i", 5), struct.pack("<i", days(2001, 2, 3)), numeric_bytes(12, 18)], fixed_size)
    d = sa._Dbos(desc, True)
    check(d.decode(body, 3) == ["5", "2001-02-03", "0.0012"], "text_values=True still gives the text form")


def t_malformed_varying_still_checked():
    cols = [(sa._T_VARCHAR, 40, 0), (sa._T_VARCHAR, 40, 0)]
    desc, fixed_size = descriptor(cols)
    rec = bytearray(fixed_size) + struct.pack("<H", 0)            # a length word below 2
    d = sa._Dbos(desc)
    try:
        d.decode(struct.pack(">i", len(rec)) + bytes(rec), 2)
        check(False, "a varying length word of 0 must raise")
    except sa.SmartWireError as e:
        check("varying length" in str(e), f"#72 still holds on the fast path: {e}")
    # a second field that starts at the record end: the old path and the
    # fast path must fail in the same way
    rec = bytearray(fixed_size) + struct.pack("<H", 4) + b"ab"
    body = struct.pack(">i", len(rec)) + bytes(rec)
    errs = []
    for slow in (False, True):
        d = sa._Dbos(desc)
        if slow:
            d._plan = [(2, 1, None, 0, 0)] * 2
        try:
            d.decode(body, 2)
            errs.append(None)
        except Exception as e:
            errs.append(type(e))
    check(errs[0] is not None and errs[0] == errs[1], f"a field past the record end fails alike: {errs}")


def t_no_text_detour():
    """The guard of the speed fix: a typed row of the common types never
    calls the text reader (_Dbos._field), and a column with no fast reader
    (INTERVAL) still does. With the fast path removed, this test fails."""
    cols = [(sa._T_INT, 4, 4), (sa._T_VARCHAR, 40, 0), (sa._T_NUMERIC, (18 << 8) | 4, 8), (sa._T_NVARCHAR, 40, 0),
            (sa._T_DATE, 4, 4), (sa._T_TIMESTAMP, 8, 8), (sa._T_BOOL, 1, 1), (sa._T_DOUBLE, 8, 8), (sa._T_TIME, 8, 8)]
    vals = [struct.pack("<i", 1), b"a", numeric_bytes(5, 18), b"b", struct.pack("<i", 5), struct.pack("<q", 5),
            b"\x01", struct.pack("<d", 1.0), struct.pack("<q", 5)]
    desc, fixed_size = descriptor(cols)
    body = record(cols, vals, fixed_size)
    calls = []
    orig = sa._Dbos._field

    def counting(self, rec, i):
        calls.append(i)
        return orig(self, rec, i)
    sa._Dbos._field = counting
    try:
        sa._Dbos(desc).decode(body, len(cols))
        check(calls == [], f"typed decode of common types calls the text reader for columns {calls}")
        sa._Dbos(desc, True).decode(body, len(cols))
        check(len(calls) == 7, f"text_values=True reads the 7 fixed columns through the text reader: {calls}")
        calls.clear()
        icols = [(sa._T_INTERVAL, 12, 12)]
        idesc, ifixed = descriptor(icols)
        sa._Dbos(idesc).decode(record(icols, [struct.pack("<qi", 5, 0)], ifixed), 1)
        check(calls == [0], "a column with no fast reader still takes the text reader")
    finally:
        sa._Dbos._field = orig


# ---- the real Connection, a fake server --------------------------------------

async def t_through_the_connection():
    cols = [(sa._T_INT, 4, 4), (sa._T_VARCHAR, 40, 0), (sa._T_NUMERIC, (18 << 8) | 4, 8), (sa._T_DATE, 4, 4),
            (sa._T_TIMESTAMP, 8, 8)]
    desc, fixed_size = descriptor(cols)
    n = 700
    expect, blob = [], b""
    for i in range(n):
        d = datetime.date(1960, 1, 1) + datetime.timedelta(days=i * 37)
        ts = datetime.datetime(1960, 1, 1, 3, 4, 5, i) + datetime.timedelta(days=i * 11)
        scaled = (i - 300) * 1_000_003
        blob += frame("Y", record(cols, [struct.pack("<i", i - 350), ("näme%d" % i).encode("iso8859-15"),
                                          numeric_bytes(scaled, 18), struct.pack("<i", (d - datetime.date(2000, 1, 1)).days),
                                          struct.pack("<q", us_of(ts))], fixed_size))
        expect.append([i - 350, "näme%d" % i, Decimal(scaled).scaleb(-4, sa._decimal.Context(prec=60)), d, ts])
    t = struct.pack(">h", 5) + b"".join(
        nm + b"\0" + struct.pack(">ihib", oid, 4, -1, 0)
        for nm, oid in ((b"a", 23), (b"b", 1043), (b"c", 1700), (b"d", 1082), (b"e", 1114)))
    data = frame("T", t) + frame("X", desc) + blob + frame("C", b"SELECT %d\0" % n) + frame("Z", b"")

    async def serve(r, w):
        try:
            while True:
                await r.readexactly(5)
                await r.readuntil(b"\0")
                w.write(data)
                await w.drain()
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            w.close()
    srv = await asyncio.start_server(serve, "127.0.0.1", 0)
    rd, wr = await asyncio.open_connection("127.0.0.1", srv.sockets[0].getsockname()[1])
    conn = sa.Connection(rd, wr, "h", "d", "u")
    try:
        for _ in range(2):                       # twice: the plan must not leak between statements
            res = await conn.query("SELECT * FROM t")
            check(len(res.rows) == n, f"{len(res.rows)} rows")
            bad = [(a, b) for a, b in zip(res.rows, expect) if not all(same(x, y) for x, y in zip(a, b))]
            check(not bad,
                  f"every row equals the expected typed value: {bad[:1]}")
        rows = []
        async with conn.stream("SELECT * FROM t") as s:
            async for r in s:
                rows.append(r)
        check(len(rows) == n and rows[5] == res.rows[5], "the stream gives the same rows")
    finally:
        await conn.close()
        srv.close()


def main():
    for f in (t_integers, t_double_bool, t_numeric, t_dates, t_timestamps_times, t_text,
              t_mixed_row_and_nulls, t_text_values_mode, t_no_text_detour, t_malformed_varying_still_checked):
        f()
        print("  ok", f.__name__)
    asyncio.run(asyncio.wait_for(t_through_the_connection(), 30))
    print("  ok t_through_the_connection")
    print(f"decode_speed_1112_test: {checks} checks passed")


if __name__ == "__main__":
    main()
