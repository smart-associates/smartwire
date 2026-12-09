"""Offline: VARBINARY and ST_GEOMETRY results are bytes (issue #449).

Runs the real _Dbos.decode on an in-memory record. No appliance needed.
Run: python3 test/varbinary_bytes_449_test.py
"""
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402


def decode(ftype, payload):
    d = object.__new__(sa._Dbos)
    d.nulls_allowed, d.fixed_fields_size, d.num_fields = 0, 0, 1
    d.ftype, d.fsize, d.foffset, d.fphys, d.ffixed = [ftype], [300], [0], [0], [False]
    field = struct.pack("<H", len(payload) + 2) + payload
    rec = b"\0\0" + field
    d.fixed_fields_size = 2
    d.text_values, d.type_error = False, None   # #453
    return d.decode(struct.pack(">i", len(rec)) + rec, 1)[0]


def main():
    data = bytes(range(256))
    for t in (sa._T_VARBINARY, sa._T_GEOMETRY):
        got = decode(t, data)
        assert isinstance(got, bytes) and got == data, (t, type(got))
    assert decode(sa._T_VARBINARY, b"") == b""
    assert decode(sa._T_VARCHAR, b"abc") == "abc"
    assert sa._literal(bytes(range(256))) == "x'" + bytes(range(256)).hex() + "'"
    print("all ok")


main()
