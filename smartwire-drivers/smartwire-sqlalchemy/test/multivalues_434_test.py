"""Offline: the dialect must not claim multi-row VALUES (issue #434).

NPS refuses INSERT ... VALUES (1), (2). With supports_multivalues_insert
True, insert().values([...]) and pandas to_sql(method="multi") sent that
SQL and failed on the appliance. With False, SQLAlchemy refuses it at
compile time with a clear CompileError.

Run: python3 test/multivalues_434_test.py
"""
import os
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python", "driver-src"))
warnings.simplefilter("ignore")

import sqlalchemy as sa  # noqa: E402
from sqlalchemy import exc  # noqa: E402
import smartwire_sqlalchemy  # noqa: E402,F401
from smartwire_sqlalchemy.smartwire import NetezzaDialect_smartwire  # noqa: E402

d = NetezzaDialect_smartwire()
assert d.supports_multivalues_insert is False
t = sa.Table("t", sa.MetaData(), sa.Column("a", sa.Integer))
try:
    sql = str(t.insert().values([{"a": 1}, {"a": 2}]).compile(dialect=d))
except exc.CompileError:
    pass
else:
    raise AssertionError("multi-row VALUES compiled: " + sql)
# A single-row insert still compiles.
assert "VALUES" in str(t.insert().values(a=1).compile(dialect=d))
print("ok")
