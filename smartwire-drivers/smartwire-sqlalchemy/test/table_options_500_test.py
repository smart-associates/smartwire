"""Offline: DISTRIBUTE ON / ORGANIZE ON options and CreateTableAs (issue #500).

1. Table(..., nzdbapi_distribute_on=[...]) gave no DDL, and there was no
   ORGANIZE ON option. Every table from create_all was RANDOM.
2. get_table_options did not return the distribution key.
3. CreateTableAs put str(select) in the SQL, so a bound value became the
   text ':nm_1' and NPS refused the statement.

Run: python3 test/table_options_500_test.py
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
from smartwire_sqlalchemy.base import CreateTableAs  # noqa: E402
from smartwire_sqlalchemy.smartwire import NetezzaDialect_smartwire  # noqa: E402

d = NetezzaDialect_smartwire()


def ddl(t):
    return " ".join(str(sa.schema.CreateTable(t).compile(dialect=d)).split())


m = sa.MetaData()
t = sa.Table("t", m, sa.Column("k", sa.Integer), sa.Column("Mixed", sa.Integer), sa.Column("c", sa.Date),
             nzdbapi_distribute_on=["k", "Mixed"], nzdbapi_organize_on=["c"])
sql = ddl(t)
assert sql.endswith('DISTRIBUTE ON (k, "Mixed") ORGANIZE ON (c)'), sql
r = sa.Table("r", m, sa.Column("k", sa.Integer), nzdbapi_distribute_on="random")
assert ddl(r).endswith("DISTRIBUTE ON RANDOM"), ddl(r)
p = sa.Table("p", m, sa.Column("k", sa.Integer), nzdbapi_distribute_on="k")
assert ddl(p).endswith("DISTRIBUTE ON (k)"), ddl(p)
assert "DISTRIBUTE" not in ddl(sa.Table("n", m, sa.Column("k", sa.Integer)))


# get_table_options reads the catalog, in key order, normalised.
class Result:
    def __init__(self, rows):
        self.rows = rows

    def fetchall(self):
        return self.rows


class Conn:
    def execute(self, stmt, params=None):
        s = str(stmt).lower()
        if "_v_table_dist_map" in s:
            return Result([("K", 1), ("MIXED", 2)])
        if "_v_table_organize_column" in s:
            return Result([("C", 1)])
        raise AssertionError(s)


d.get_table_oid = lambda *a, **k: 42
d.is_system_in_lowercase = lambda: False
opts = d.get_table_options(Conn(), "t")
assert opts == {"nzdbapi_distribute_on": ["k", "mixed"], "nzdbapi_organize_on": ["c"]}, opts

# CreateTableAs keeps a bound value as a parameter.
s = sa.Table("s", sa.MetaData(), sa.Column("k", sa.Integer), sa.Column("nm", sa.String(20)))
q = sa.select(s.c.k, s.c.nm).where(s.c.nm == "o'x")
c = CreateTableAs("ct", q, distribute_on="k").compile(dialect=d)
text = " ".join(str(c).split())
assert ":nm" not in text and "o'x" not in text, text
assert "?" in text, text
assert list(c.params.values()) == ["o'x"], c.params
assert text.startswith("CREATE TABLE ct AS ("), text
assert "DISTRIBUTE ON (k)" in text, text
# A name the caller quoted by hand stays as it is.
c2 = str(CreateTableAs('"CT"', sa.select(s.c.k)).compile(dialect=d))
assert 'TABLE "CT" AS' in c2, c2
print("ok")
