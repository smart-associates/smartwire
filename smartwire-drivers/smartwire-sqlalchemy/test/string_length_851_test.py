"""Offline: String and Unicode without a length compile for NPS (issue #851).

NPS refuses VARCHAR and NVARCHAR without a length. cast(col, String) and
Column(String) gave a bare VARCHAR. Unicode raised TypeError in visit_unicode.
The default length is dialect.text_length, as for Text (#433).

Run: python3 test/string_length_851_test.py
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
n = d.text_length

cases = [
    (sa.String(), "VARCHAR(%d)" % n),
    (sa.String(10), "VARCHAR(10)"),
    (sa.VARCHAR(), "VARCHAR(%d)" % n),
    (sa.VARCHAR(20), "VARCHAR(20)"),
    (sa.Unicode(), "NVARCHAR(%d)" % n),
    (sa.Unicode(30), "NVARCHAR(30)"),
    (sa.NVARCHAR(), "NVARCHAR(%d)" % n),
    (sa.NVARCHAR(40), "NVARCHAR(40)"),
    (sa.Text(), "VARCHAR(%d)" % n),
    (sa.CHAR(), "CHAR"),
    (sa.CHAR(5), "CHAR(5)"),
]
for t, want in cases:
    got = t.compile(dialect=d)
    assert got == want, (repr(t), got, want)

# CAST and DDL, the paths from the issue.
t = sa.Table("t", sa.MetaData(), sa.Column("id", sa.Integer))
for expr, want in (
    (sa.cast(t.c.id, sa.String), "CAST(t.id AS VARCHAR(%d))" % n),
    (t.c.id.cast(sa.String), "CAST(t.id AS VARCHAR(%d))" % n),
    (sa.cast(t.c.id, sa.Unicode), "CAST(t.id AS NVARCHAR(%d))" % n),
    (sa.cast(t.c.id, sa.String(10)), "CAST(t.id AS VARCHAR(10))"),
):
    got = str(expr.compile(dialect=d, compile_kwargs={"literal_binds": True}))
    assert got == want, (got, want)
like = str(sa.select(t.c.id).where(sa.cast(t.c.id, sa.String).like("1%")).compile(dialect=d))
assert "CAST(t.id AS VARCHAR(%d)) LIKE" % n in like, like

tab = sa.Table("t2", sa.MetaData(), sa.Column("s", sa.String), sa.Column("u", sa.Unicode))
create = str(sa.schema.CreateTable(tab).compile(dialect=d))
assert "s VARCHAR(%d)" % n in create and "u NVARCHAR(%d)" % n in create, create

# The default follows dialect.text_length.
d2 = NetezzaDialect_smartwire()
d2.text_length = 123
assert sa.String().compile(dialect=d2) == "VARCHAR(123)"
assert sa.Unicode().compile(dialect=d2) == "NVARCHAR(123)"
print("string_length_851_test: OK")
