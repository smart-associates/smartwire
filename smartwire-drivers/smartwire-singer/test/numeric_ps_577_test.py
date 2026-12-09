"""Offline: NUMERIC(p,s) from the tap schema to the target table (#577).
Run (from smartwire-drivers): python3 smartwire-singer/test/numeric_ps_577_test.py
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python-async"))
import smartwire_async as sa  # noqa: E402
from smartwire_singer import tap, target  # noqa: E402

res = sa.Result(columns=[("N", 1700), ("V", 1043), ("I", 23)],
                column_info=[sa.Column("N", 1700, 5, 2), sa.Column("V", 1043, length=7),
                             sa.Column("I", 23)])
props = tap._schema_props(res)
assert props["N"]["x-precision"] == 5 and props["N"]["x-scale"] == 2, props
assert props["V"]["maxLength"] == 7 and "maxLength" not in props["I"], props
assert target._sql_type(props["N"]) == "numeric(5,2)"
assert target._sql_type(props["V"]).startswith("nvarchar(7)")
# No size (another tap): the old default.
assert target._sql_type({"type": ["string", "number", "null"]}) == "numeric(38,10)"
# A bad size never reaches the DDL.
assert target._sql_type({"type": ["number"], "x-precision": 99, "x-scale": 2}) == "numeric(38,10)"
assert target._sql_type({"type": ["number"], "x-precision": "5); DROP", "x-scale": 2}) == "numeric(38,10)"
# The bind check uses the column's own scale.
assert str(target._bind("N", "numeric(5,2)", "1.25")) == "1.25"
try:
    target._bind("N", "numeric(5,2)", "1.255")
    raise AssertionError("3 decimals into NUMERIC(5,2) must raise")
except ValueError as e:
    assert "2 decimal places" in str(e), e
print("all ok")
