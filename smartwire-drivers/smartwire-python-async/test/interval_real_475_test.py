"""Offline: INTERVAL sign and form, REAL precision from a table (issue
#475). Runs the real _Dbos.decode; the expected text is the server text
of the literal path, measured on NPS 7.2 and 11.2.
Run: python3 test/interval_real_475_test.py
"""
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402

H = 3_600_000_000
DAY = 24 * H


def dbos(ftype, raw, text=True):
    d = sa._Dbos.__new__(sa._Dbos)
    d.nulls_allowed, d.num_fields = 0, 1
    d.ftype, d.fsize, d.fphys, d.ffixed = [ftype], [len(raw)], [0], [True]
    d.foffset, d.fixed_fields_size = [2], 2 + len(raw)
    d.text_values, d.type_error = text, None
    rec = b"\0\0" + raw
    return d.decode(struct.pack(">i", len(rec)) + rec, 1)[0]


def iv(us, months):
    return dbos(sa._T_INTERVAL, struct.pack("<qi", us, months))


CASES = [
    ((-H, 0), "-01:00:00"),
    ((0, -1), "-1 mon"),
    ((0, -13), "-1 year -1 mon"),
    ((0, 12), "1 year"),
    ((0, 24), "2 years"),
    ((DAY, 0), "1 day"),
    ((2 * DAY, 0), "2 days"),
    ((-22 * H, 0), "-22:00:00"),
    ((-26 * H, 0), "-1 day -02:00:00"),
    ((22 * H, 0), "22:00:00"),
    ((0, 0), "00:00:00"),
    ((0, 11), "11 mons"),
    ((DAY + 1_500_000, 1), "1 mon 1 day 00:00:01.5"),
    ((-2 * DAY - 250_000, -12), "-1 year -2 days -00:00:00.25"),
    ((3 * DAY + 4 * H + 5 * 60_000_000 + 6_000_000, 13), "1 year 1 mon 3 days 04:05:06"),
    ((-500_000, 0), "-00:00:00.5"),
    ((100 * DAY, 0), "100 days"),
]

REALS = [(1.1, "1.1"), (123456.789, "123456.79"), (0.1, "0.1"), (1e30, "1e+30"),
         (3.4e38, "3.4e+38"), (1e-30, "1e-30"), (-2.5, "-2.5")]


def main():
    for (us, months), want in CASES:
        got = iv(us, months)
        assert got == want, (us, months, got, want)
    for v, want in REALS:
        raw = struct.pack("<f", v)
        got = dbos(sa._T_FLOAT, raw)
        assert got == want, (v, got, want)
        typed = dbos(sa._T_FLOAT, raw, text=False)
        assert typed == struct.unpack('<f', raw)[0], (v, typed)
    print("all ok")


main()
