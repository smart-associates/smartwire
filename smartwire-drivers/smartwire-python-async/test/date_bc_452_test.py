"""Offline: BC dates and years 1 to 99 (issue #452).

Runs the real _Dbos.decode on in-memory DATE and TIMESTAMP records,
with text_values=True semantics checked in #453. No appliance needed.
Run: python3 test/date_bc_452_test.py
"""
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402

EPOCH = sa._date2j(2000, 1, 1)


def decode(ftype, raw, text=True):
    d = object.__new__(sa._Dbos)
    d.nulls_allowed, d.fixed_fields_size, d.num_fields = 0, 2 + len(raw), 1
    d.ftype, d.fsize, d.foffset, d.fphys, d.ffixed = [ftype], [len(raw)], [2], [0], [True]
    if hasattr(d, "text_values"):
        d.text_values = text
    rec = b"\0\0" + raw
    return d.decode(struct.pack(">i", len(rec)) + rec, 1)[0]


def date_raw(y, m, dd):
    return struct.pack("<i", sa._date2j(y, m, dd) - EPOCH)


def ts_raw(y, m, dd, sec):
    days = sa._date2j(y, m, dd) - EPOCH
    return struct.pack("<q", days * 86_400_000_000 + sec * 1_000_000)


def main():
    # astronomical year -43 is 44 BC
    assert decode(sa._T_DATE, date_raw(-43, 3, 15)) == "0044-03-15 BC", decode(sa._T_DATE, date_raw(-43, 3, 15))
    assert decode(sa._T_DATE, date_raw(0, 12, 31)) == "0001-12-31 BC"
    assert decode(sa._T_DATE, date_raw(1, 1, 1)) == "0001-01-01"
    assert decode(sa._T_DATE, date_raw(99, 7, 4)) == "0099-07-04"
    assert decode(sa._T_DATE, date_raw(2024, 1, 2)) == "2024-01-02"
    got = decode(sa._T_TIMESTAMP, ts_raw(-43, 3, 15, 36000))
    assert got == "0044-03-15 10:00:00 BC", got
    assert decode(sa._T_TIMESTAMP, ts_raw(5, 6, 7, 1)) == "0005-06-07 00:00:01"
    print("all ok")


main()
