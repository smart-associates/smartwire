"""Live: Decimal values in NUMERIC(38,10) and NUMERIC(18,0) stay exact (issue #678).

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (default SWTEST),
SMARTWIRE_TEST_PORT (default 5480). Makes the table SW678_NUM and drops it.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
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
from sqlalchemy.dialects import registry  # noqa: E402
from sqlalchemy.engine import URL  # noqa: E402

registry.register("smartwire", "smartwire_sqlalchemy.smartwire", "NetezzaDialect_smartwire")
D = decimal.Decimal


def run(host):
    e = sa.create_engine(URL.create(
        "smartwire", username=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], host=host,
        port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")))
    try:
        md = sa.MetaData()
        t = sa.Table("sw678_num", md, sa.Column("id", sa.Integer),
                     sa.Column("n", sa.Numeric(38, 10)), sa.Column("n0", sa.Numeric(18, 0)))
        md.create_all(e)
        with e.begin() as c:
            c.execute(t.insert(), {"id": 1, "n": D("123456789012345678.1234567891"),
                                   "n0": D("123456789012345678")})
        with e.connect() as c:  # a new transaction reads what NPS stored, as text
            got = c.exec_driver_sql(
                "select n::varchar(60), n0::varchar(30) from sw678_num").fetchall()
            assert [tuple(r) for r in got] == [("123456789012345678.1234567891",
                                                "123456789012345678")], got
            back = c.execute(sa.select(t.c.n, t.c.n0)).one()
            assert back == (D("123456789012345678.1234567891"), D("123456789012345678")), back
    finally:
        with e.begin() as c:
            c.exec_driver_sql("drop table sw678_num if exists")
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
