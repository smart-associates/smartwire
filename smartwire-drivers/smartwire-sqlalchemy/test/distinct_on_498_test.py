"""Offline: select().distinct(col) must not become plain DISTINCT (issue #498).

On SQLAlchemy 1.4/2.0, .distinct(col) sets _distinct = True and keeps the
columns in _distinct_on. The compiler tested only _distinct and gave
SELECT DISTINCT k, v: other rows than DISTINCT ON (k), with no error. NPS
has no DISTINCT ON, so the compiler must refuse it.

Run: python3 test/distinct_on_498_test.py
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
t = sa.Table("t", sa.MetaData(), sa.Column("k", sa.Integer), sa.Column("v", sa.Integer))
try:
    sql = str(sa.select(t.c.k, t.c.v).distinct(t.c.k).compile(dialect=d))
except exc.CompileError as e:
    assert "DISTINCT ON" in str(e), e
else:
    raise AssertionError("distinct(col) compiled: " + sql)
# Plain distinct() still works.
assert "SELECT DISTINCT" in str(sa.select(t.c.k).distinct().compile(dialect=d))
print("ok")
