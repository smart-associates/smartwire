"""Offline: REAL from a table keeps its float32 value (issue #788).
#475 printed 6 digits: 16777216 read as 16777200 and a bind stored the
changed value. Runs the real _Dbos.decode, text and typed.
Run: python3 test/real_digits_788_test.py
"""
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402


def dbos(raw, text):
    d = sa._Dbos.__new__(sa._Dbos)
    d.nulls_allowed, d.num_fields = 0, 1
    d.ftype, d.fsize, d.fphys, d.ffixed = [sa._T_FLOAT], [4], [0], [True]
    d.foffset, d.fixed_fields_size = [2], 6
    d.text_values, d.type_error = text, None
    rec = b"\0\0" + raw
    return d.decode(struct.pack(">i", len(rec)) + rec, 1)[0]


def f32(x):
    return struct.unpack("<f", struct.pack("<f", x))[0]


def main():
    for v, want in [(16777216.0, "16777216"), (123456.79, "123456.79"),
                    (1.1, "1.1"), (3.4028e38, "3.4028e+38"), (1e-30, "1e-30")]:
        raw = struct.pack("<f", v)
        assert dbos(raw, True) == want, (v, dbos(raw, True), want)
        typed = dbos(raw, False)
        assert typed == f32(v), (v, typed)
    assert dbos(struct.pack("<f", 16777216.0), False) == 16777216.0
    assert dbos(struct.pack("<f", 123456.79), False) == 123456.7890625
    print("all ok")


main()
