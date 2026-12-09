"""Offline regression test for #808: BYTEINT is int8, VARBINARY is binary.
The rows are what NPS 11.2 gives through smartwire_async: the table path
gives bytes for VARBINARY, the no-FROM path gives the text X'00FF'.
Run (from smartwire-drivers): python3 smartwire-arrow/test/binary_byteint_808_test.py
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python-async"))
import pyarrow as pa  # noqa: E402
import smartwire_arrow as na  # noqa: E402

cols = [("ID", 23), ("B", 2500), ("V", 2568), ("T", 2568)]
rows = [["1", "127", b"\x00\xff\x10abc", "X'00FF10'"],
        ["2", "-128", None, None]]
t = na._to_table(cols, rows)
assert t.schema.field("B").type == pa.int8(), t.schema
assert t.schema.field("V").type == pa.binary(), t.schema
assert t.column("B").to_pylist() == [127, -128], t.column("B").to_pylist()
assert t.column("V").to_pylist() == [b"\x00\xff\x10abc", None]
assert t.column("T").to_pylist() == [b"\x00\xff\x10", None]

# Text that is not X'..' must fail and name the column, never become data.
try:
    na._to_table([("V", 2568)], [["plain text"]])
except ValueError as e:
    assert "'V'" in str(e), e
else:
    raise AssertionError("a bad VARBINARY text was accepted")
print("ok   BYTEINT int8, VARBINARY binary (bytes and X'..' text)")
