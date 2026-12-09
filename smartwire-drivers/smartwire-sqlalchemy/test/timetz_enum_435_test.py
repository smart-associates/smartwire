"""Offline: TIMETZ reflection and sqlalchemy.Enum (issue #435).

1. get_columns mapped type OID 1266 (timetz) to TIMESTAMP, so a table made
   from reflected metadata had a different column type.
2. The String colspec has no room for the Enum arguments. Enum.adapt
   raised TypeError: unexpected keyword argument '_enums'.

Run: python3 test/timetz_enum_435_test.py
"""
import os
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python", "driver-src"))
warnings.simplefilter("ignore")

import sqlalchemy as sa  # noqa: E402
from sqlalchemy.sql import sqltypes  # noqa: E402
import smartwire_sqlalchemy  # noqa: E402,F401
from smartwire_sqlalchemy import base  # noqa: E402
from smartwire_sqlalchemy.smartwire import NetezzaDialect_smartwire  # noqa: E402


class Result:
    def __init__(self, rows):
        self.rows = rows

    def fetchall(self):
        return self.rows


class Conn:
    def execute(self, stmt, params=None):
        return Result([("TTZ", 1266, None, True, 12, "TIME WITH TIME ZONE", None)])


d = NetezzaDialect_smartwire()
d.get_table_oid = lambda *a, **k: 42
d.is_system_in_lowercase = lambda: False

col = d.get_columns(Conn(), "t")[0]
assert isinstance(col["type"], sqltypes.Time), col
assert not isinstance(col["type"], sqltypes.DateTime), col
assert col["type"].timezone is True, col
ddl = str(col["type"].compile(dialect=d)).strip()
assert ddl in ("TIMETZ", "TIME WITH TIME ZONE"), ddl
assert base.ischema_names["time with time zone"] is base.TIMETZ

# 2. Enum adapts to the dialect and compiles as a VARCHAR.
e = sa.Enum("a", "b", name="e1")
impl = e.dialect_impl(d)
assert isinstance(impl, sqltypes.Enum), impl
assert str(e.compile(dialect=d)).startswith("VARCHAR"), e.compile(dialect=d)
sql = str(sa.select(sa.cast(sa.literal("a"), e)).compile(dialect=d))
assert "CAST" in sql.upper(), sql
print("ok")
