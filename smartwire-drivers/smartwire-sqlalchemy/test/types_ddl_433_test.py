"""Offline: generic types compile to DDL that NPS accepts (issue #433).

pandas maps float64 to Float(53) and object to Text. The dialect gave
FLOAT(53), TEXT and BYTEA. NPS refuses all three, so DataFrame.to_sql
failed for any float or string column.

Run: python3 test/types_ddl_433_test.py
"""
import os
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python", "driver-src"))
warnings.simplefilter("ignore")

import sqlalchemy as sa  # noqa: E402
import smartwire_sqlalchemy  # noqa: E402,F401
from smartwire_sqlalchemy.smartwire import NetezzaDialect_smartwire  # noqa: E402

d = NetezzaDialect_smartwire()


def ddl(t):
    return t.compile(dialect=d)


cases = [
    (sa.Float(precision=53), "DOUBLE PRECISION"),
    (sa.Float(precision=16), "DOUBLE PRECISION"),
    (sa.Float(precision=15), "FLOAT(15)"),
    (sa.Float(), "FLOAT"),
    (sa.Text(), "VARCHAR(%d)" % d.text_length),
    (sa.Text(200), "VARCHAR(200)"),
    (sa.UnicodeText(), "NVARCHAR(%d)" % d.text_length),
    (sa.UnicodeText(50), "NVARCHAR(50)"),
    (sa.LargeBinary(), "VARBINARY(%d)" % d.binary_length),
    (sa.LargeBinary(100), "VARBINARY(100)"),
]
for t, want in cases:
    got = ddl(t)
    assert got == want, (repr(t), got, want)

# The whole CREATE TABLE that pandas makes for a float and a string column.
m = sa.MetaData()
tab = sa.Table("t", m, sa.Column("f", sa.Float(53)), sa.Column("s", sa.Text()))
create = str(sa.schema.CreateTable(tab).compile(dialect=d))
for bad in ("FLOAT(53)", "TEXT", "BYTEA"):
    assert bad not in create, create
print("ok")
