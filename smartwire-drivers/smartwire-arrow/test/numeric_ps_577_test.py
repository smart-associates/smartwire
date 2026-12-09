"""Offline: NUMERIC(p,s) becomes decimal128(p,s) (#577).
Run (from smartwire-drivers): python3 smartwire-arrow/test/numeric_ps_577_test.py
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python-async"))
import pyarrow as pa  # noqa: E402
import smartwire_arrow as na  # noqa: E402

big = "12345678901234567890123456789012345678"          # NUMERIC(38,0)
t = na._to_table([("N", 1700, 5, 2), ("B", 1700, 38, 0)], [["1.25", big], [None, "-1"]])
assert t.schema.field("N").type == pa.decimal128(5, 2), t.schema
assert t.schema.field("B").type == pa.decimal128(38, 0), t.schema
assert str(t.column("B")[0].as_py()) == big
# No size (an older driver): the old default type.
t = na._to_table([("N", 1700)], [["1.25"]])
assert t.schema.field("N").type == pa.decimal128(38, 10)
print("all ok")
