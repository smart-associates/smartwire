"""Offline: typed result values and NCHAR padding (issue #453).

Runs the real _Dbos.decode (table path) and _typed_text (no-table path)
on in-memory data. No appliance needed.
Run: python3 test/typed_values_453_test.py
"""
import datetime as dt
import os
import struct
import sys
from decimal import Decimal

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402

EPOCH = sa._date2j(2000, 1, 1)


def dbos(ftype, fsize, raw, fixed=True, text=False):
    """One-field record through the real decoder."""
    d = sa._Dbos.__new__(sa._Dbos)
    d.nulls_allowed, d.num_fields = 0, 1
    d.ftype, d.fsize, d.fphys, d.ffixed = [ftype], [fsize], [0], [fixed]
    if fixed:
        d.foffset, d.fixed_fields_size = [2], 2 + len(raw)
        rec = b"\0\0" + raw
    else:
        d.foffset, d.fixed_fields_size = [0], 2
        rec = b"\0\0" + struct.pack("<H", len(raw) + 2) + raw
    d.text_values = text
    d.type_error = None
    out = d.decode(struct.pack(">i", len(rec)) + rec, 1)[0]
    return out, d.type_error


def main():
    day = struct.pack("<i", sa._date2j(2024, 1, 2) - EPOCH)
    ts = struct.pack("<q", (sa._date2j(2024, 1, 2) - EPOCH) * 86_400_000_000 + 11_045_600_000)
    num = struct.pack("<I", 1230)                       # 12.30 as NUMERIC(9,2)
    prec_scale = (9 << 8) | 2
    cases = [
        (sa._T_INT1, 1, struct.pack("b", -5), -5, "-5"),
        (sa._T_INT2, 2, struct.pack("<h", 2), 2, "2"),
        (sa._T_INT, 4, struct.pack("<i", 3), 3, "3"),
        (sa._T_INT8, 8, struct.pack("<q", 2**40), 2**40, str(2**40)),
        (sa._T_DOUBLE, 8, struct.pack("<d", 2.5), 2.5, "2.5"),
        (sa._T_FLOAT, 4, struct.pack("<f", 1.5), 1.5, "1.5"),
        (sa._T_BOOL, 1, b"\1", True, "true"),
        (sa._T_BOOL, 1, b"\0", False, "false"),
        (sa._T_NUMERIC, prec_scale, num, Decimal("12.30"), "12.30"),
        (sa._T_DATE, 4, day, dt.date(2024, 1, 2), "2024-01-02"),
        (sa._T_TIME, 8, struct.pack("<q", 36_672_500_000), dt.time(10, 11, 12, 500000), "10:11:12.5"),
        (sa._T_TIMESTAMP, 8, ts, dt.datetime(2024, 1, 2, 3, 4, 5, 600000), "2024-01-02 03:04:05.6"),
    ]
    for t, size, raw, typed, text in cases:
        got, err = dbos(t, size, raw)
        assert err is None and got == typed and type(got) is type(typed), (t, got, typed)
        got, err = dbos(t, size, raw, text=True)
        assert got == text, (t, got, text)

    # A BC date cannot be a Python date: the value stays text and the error
    # is recorded, so the caller raises after the answer ends.
    bc = struct.pack("<i", sa._date2j(-43, 3, 15) - EPOCH)
    got, err = dbos(sa._T_DATE, 4, bc)
    assert got == "0044-03-15 BC" and err and "BC" in err, (got, err)
    assert dbos(sa._T_DATE, 4, bc, text=True) == ("0044-03-15 BC", None)

    # #453/#376: NCHAR(n) pads to n code points; the field size is n.
    for text in (False, True):
        got, _ = dbos(sa._T_NCHAR, 4, "ab".encode(), fixed=False, text=text)
        assert got == "ab  ", repr(got)
        got, _ = dbos(sa._T_NCHAR, 4, "é€".encode(), fixed=False, text=text)
        assert got == "é€  ", repr(got)
    got, _ = dbos(sa._T_NVARCHAR, 4, b"ab", fixed=False)
    assert got == "ab"

    # The no-table path: text by type OID (measured on NPS 7.2 and 11.2).
    T = sa._typed_text
    assert T(2500, "1") == 1 and T(21, "2") == 2 and T(23, "3") == 3 and T(20, "4") == 4
    assert T(700, "1.5") == 1.5 and T(701, "2.5") == 2.5
    assert T(16, "t") is True and T(16, "f") is False
    assert T(1700, "12.30") == Decimal("12.30") and isinstance(T(1700, "12.30"), Decimal)
    assert T(1082, "2024-01-02") == dt.date(2024, 1, 2)
    assert T(1083, "10:11:12.5") == dt.time(10, 11, 12, 500000)
    assert T(1184, "2024-01-02 03:04:05.6") == dt.datetime(2024, 1, 2, 3, 4, 5, 600000)
    assert T(1114, "2024-01-02 03:04") == dt.datetime(2024, 1, 2, 3, 4)
    assert T(1043, "v") == "v" and T(1186, "1 day") == "1 day" and T(1266, "10:00:00+02") == "10:00:00+02"
    try:
        T(1082, "0044-03-15 BC")
        raise AssertionError("BC date did not raise")
    except sa._TypedValueError as e:
        assert "BC" in str(e)
    try:
        T(1184, "0044-03-15 10:00 BC")
        raise AssertionError("BC timestamp did not raise")
    except sa._TypedValueError:
        pass

    # connect() validates text_values before any network I/O.
    import asyncio
    try:
        asyncio.run(sa.connect(host="127.0.0.1", database="x", user="u", password="p",
                               text_values="yes"))
        raise AssertionError("bad text_values accepted")
    except sa.SmartWireError as e:
        assert "text_values" in str(e)
    print("all ok")


main()
