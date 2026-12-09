"""Live: typed int and float bind parameters (issue #499).

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (default SWTEST),
SMARTWIRE_TEST_PORT (default 5480). Makes the tables SW499_* and drops them.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python", "driver-src"))
warnings.simplefilter("ignore")

import pandas as pd  # noqa: E402
import sqlalchemy as sa  # noqa: E402
from sqlalchemy.dialects import registry  # noqa: E402
from sqlalchemy.engine import URL  # noqa: E402

registry.register("smartwire", "smartwire_sqlalchemy.smartwire", "NetezzaDialect_smartwire")
TABLES = ['SW499_T']


def run(host):
    e = sa.create_engine(URL.create(
        "smartwire", username=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], host=host,
        port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")))
    try:
        from decimal import Decimal
        m = sa.MetaData()
        t = sa.Table("sw499_t", m, sa.Column("id", sa.Integer), sa.Column("b", sa.BigInteger),
                     sa.Column("n", sa.Numeric(10, 2)), sa.Column("f", sa.Float(53)))
        m.create_all(e)
        with e.begin() as c:
            c.execute(t.insert(), [{"id": 1, "b": 2 ** 40, "n": Decimal("1.25"), "f": 0.5},
                                   {"id": 2, "b": 3, "n": Decimal("2.50"), "f": 1.5},
                                   {"id": 3, "b": 4, "n": None, "f": None}])
        with e.connect() as c:
            assert c.execute(sa.select(sa.func.sum(sa.case((t.c.id > 1, 1), else_=0)))).scalar() == 2
            got = c.execute(sa.select(sa.func.sum(sa.case((t.c.id > 1, 1.5), else_=0)))).scalar()
            assert float(got) == 3.0, got
            assert abs(c.execute(sa.select(sa.literal(0.1) + sa.literal(0.2))).scalar() - 0.3) < 1e-9
            assert c.execute(sa.select(sa.literal(7) // sa.literal(2))).scalar() == 3
            assert c.execute(sa.select(t.c.id).where(t.c.b == 2 ** 40)).scalar() == 1
            assert c.execute(sa.select(t.c.n).where(t.c.n == Decimal("2.50"))).scalar() == Decimal("2.50")
            # An untyped Decimal keeps its decimals (no NUMERIC(18,0) cast).
            v = c.execute(sa.select(sa.literal(Decimal("1.5")))).scalar()
            assert Decimal(str(v)) == Decimal("1.5"), v
    finally:
        with e.begin() as c:
            for tname in TABLES:
                c.exec_driver_sql("drop table %s if exists" % tname)
        e.dispose()


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    bad = 0
    for n, h in enumerate(hosts, 1):
        try:
            run(h)
            print("host %d: ok" % n)
        except Exception as exc:  # report every host, then fail
            bad += 1
            print("host %d: FAIL %s: %s" % (n, type(exc).__name__, exc))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
