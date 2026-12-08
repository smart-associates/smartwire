"""Offline: NUMERIC(p,s) from the source schema to the destination (#577).
Run (from smartwire-drivers): python3 smartwire-airbyte/test/numeric_ps_577_test.py
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python-async"))
import smartwire_async as sa  # noqa: E402
from smartwire_airbyte import connector as c  # noqa: E402

res = sa.Result(columns=[("N", 1700), ("V", 1043)],
                column_info=[sa.Column("N", 1700, 38, 0), sa.Column("V", 1043, length=12)])
props = c._schema_props(res)
assert props["N"]["x-precision"] == 38 and props["N"]["x-scale"] == 0, props
assert props["V"]["maxLength"] == 12, props
assert c._sql_type(props["N"]) == "numeric(38,0)"
assert c._sql_type({"type": ["null", "number"]}) == "numeric(38,10)"
assert c._sql_type({"type": ["number"], "x-precision": 5, "x-scale": 9}) == "numeric(38,10)"
assert str(c._bind_value("N", "numeric(38,0)", "12345678901234567890123456789012345678")) \
    == "12345678901234567890123456789012345678"
try:
    c._bind_value("N", "numeric(38,0)", "1.5")
    raise AssertionError("a fraction into NUMERIC(38,0) must raise")
except ValueError as e:
    assert "0 decimal places" in str(e), e
print("all ok")
