"""Offline: precision, scale and length from atttypmod (issue #577). The
typmod values were measured on NPS 7.2 (offset 12) and NPS 11.2 with
64-bit varlena (offset 16), on the 'T' row descriptor of both paths.
Run: python3 test/column_info_577_test.py
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402

# (name, oid, typmod on 7.2, typmod on 11.2, precision, scale, length)
MEASURED = [
    ("A", 1700, 327694, 327698, 5, 2, None),      # NUMERIC(5,2)
    ("B", 1700, 2490390, 2490394, 38, 10, None),  # NUMERIC(38,10)
    ("C", 1700, 1179660, 1179664, 18, 0, None),   # NUMERIC(18,0)
    ("I", 1700, 131085, 131089, 2, 1, None),      # 1.5::numeric
    ("D", 1043, 19, 23, None, None, 7),           # VARCHAR(7)
    ("E", 1042, 15, 19, None, None, 3),           # CHAR(3)
    ("F", 2530, 21, 25, None, None, 9),           # NVARCHAR(9)
    ("G", 2522, 16, 20, None, None, 4),           # NCHAR(4)
    ("J", 2568, 23, 27, None, None, 11),          # VARBINARY(11)
    ("H", 23, -1, -1, None, None, None),          # INT
    ("K", 1184, -1, -1, None, None, None),        # TIMESTAMP
]


def main():
    for name, oid, tm72, tm112, p, s, n in MEASURED:
        for tm, v64 in ((tm72, False), (tm112, True)):
            c = sa._column_info(name, oid, tm, v64)
            got = (c.name, c.type_oid, c.precision, c.scale, c.length)
            assert got == (name, oid, p, s, n), (got, tm, v64)
    # A typmod below the header gives None, never a negative size.
    assert sa._column_info("X", 1043, 3, True).length is None
    assert sa._column_info("X", 1700, 5, False).scale is None
    r = sa.Result()
    assert r.column_info == [] and r.columns == []
    print("all ok")


main()
