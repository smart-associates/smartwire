"""Offline: a Decimal bound to a Numeric column must stay a Decimal (issue #678).

The dialect had supports_native_decimal = False, so SQLAlchemy sent a
Decimal as a float. NUMERIC(18,0) and NUMERIC(38,10) values with more than
15 to 17 digits reached NPS rounded, with no error.

Run: python3 test/decimal_bind_678_test.py
"""
import decimal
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

D = decimal.Decimal
dialect = NetezzaDialect_smartwire()
t = sa.Table("t", sa.MetaData(), sa.Column("n", sa.Numeric(38, 10)),
             sa.Column("n0", sa.Numeric(18, 0)), sa.Column("f", sa.Float))
big = D("123456789012345678.1234567891")
big0 = D("123456789012345678")

comp = t.insert().values(n=big, n0=big0, f=1.5).compile(dialect=dialect)
params = dict(comp.construct_params())
procs = comp._bind_processors
sent = {k: (procs[k](v) if k in procs else v) for k, v in params.items()}
for key, want in (("n", big), ("n0", big0)):
    got = sent[key]
    assert isinstance(got, D), "%s was sent as %s" % (key, type(got).__name__)
    assert got == want and str(got) == str(want), (key, got)
assert sent["f"] == 1.5 and isinstance(sent["f"], float), sent["f"]
print("ok")
