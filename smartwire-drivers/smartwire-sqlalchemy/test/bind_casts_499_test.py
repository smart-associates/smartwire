"""Offline: typed casts for int and float bind parameters (issue #499).

The driver sends parameters untyped, so NPS reads them as VARCHAR.
sum(case((c > 1, 1), else_=0)) failed with "SUM(VARCHAR)", and ? + ?
failed with "operator '+' for types 'VARCHAR' and 'VARCHAR'". The dialect
now renders CAST(? AS <type>) for Integer, Float and a Numeric with a
precision.

Run: python3 test/bind_casts_499_test.py
"""
import os
import sys
import warnings
from decimal import Decimal

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python", "driver-src"))
warnings.simplefilter("ignore")

import sqlalchemy as sa  # noqa: E402
import smartwire_sqlalchemy  # noqa: E402,F401
from smartwire_sqlalchemy.smartwire import NetezzaDialect_smartwire  # noqa: E402

if not sa.__version__.startswith("2."):
    print("skip: bind casts need SQLAlchemy 2.0")
    sys.exit(0)

d = NetezzaDialect_smartwire()
t = sa.Table("t", sa.MetaData(), sa.Column("id", sa.Integer), sa.Column("b", sa.BigInteger),
             sa.Column("s", sa.String(10)))


def q(stmt):
    return " ".join(str(stmt.compile(dialect=d)).split())


sql = q(sa.select(sa.func.sum(sa.case((t.c.id > 1, 1), else_=0))))
assert sql.count("CAST(? AS INTEGER)") == 3, sql
sql = q(sa.select(sa.literal(0.1) + sa.literal(0.2)))
assert sql.count("CAST(? AS FLOAT)") == 2, sql
sql = q(sa.select(t.c.id).where(t.c.b == 5))
assert "CAST(? AS BIGINT)" in sql, sql
sql = q(sa.select(sa.literal(Decimal("1.5"), sa.Numeric(10, 2))))
assert "CAST(? AS NUMERIC(10, 2))" in sql, sql
# A Numeric with no precision is NUMERIC(18,0) on NPS: a cast would cut
# the decimals, so the dialect sends it with no cast.
sql = q(sa.select(sa.literal(Decimal("1.5"))))
assert "CAST" not in sql, sql
# Strings stay untyped.
sql = q(sa.select(t.c.id).where(t.c.s == "x"))
assert "CAST" not in sql, sql
print("ok")
