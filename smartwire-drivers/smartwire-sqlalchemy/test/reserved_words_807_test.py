"""Offline: the identifier preparer quotes every keyword NPS refuses (#807).

The set of words was measured on NPS 11.2 and NPS 7.2: each word below
fails as a bare column name ("expecting an identifier found a keyword")
and works when quoted. The test also fails when a word leaves the set.
Run: python3 test/reserved_words_807_test.py
"""
import os
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python", "driver-src"))
warnings.simplefilter("ignore")

import sqlalchemy as sa  # noqa: E402
from sqlalchemy.schema import CreateTable  # noqa: E402
import smartwire_sqlalchemy  # noqa: E402,F401
from smartwire_sqlalchemy.smartwire import NetezzaDialect_smartwire  # noqa: E402

d = NetezzaDialect_smartwire()

# Reported in #807.
REPORTED = "dec exclude first last nulls minus partition rows range".split()
# Found by the probe of the same issue: a bare column of this name fails.
PROBED = ("abort allocate bit character cluster coalesce copy current "
          "current_path deallocate decode distribute exists explain external "
          "extract following genstats global identifier_case inout load local "
          "lock merge move nowait nvl out position preceding precision "
          "preserve public reclaim reset restart reuse setof show transaction "
          "trim unbounded vacuum write").split()

for w in REPORTED + PROBED:
    assert d.identifier_preparer.quote(w) == '"%s"' % w, w
t = sa.Table("T", sa.MetaData(), sa.Column("first", sa.BigInteger),
             sa.Column("dec", sa.String(10)), sa.Column("id", sa.BigInteger))
sql = str(CreateTable(t).compile(dialect=d))
assert '"first" BIGINT' in sql and '"dec" VARCHAR(10)' in sql, sql
assert "\n\tid BIGINT" in sql, sql  # an ordinary name stays bare
print("ok   %d keywords are quoted, ordinary names are not"
      % len(REPORTED + PROBED))
