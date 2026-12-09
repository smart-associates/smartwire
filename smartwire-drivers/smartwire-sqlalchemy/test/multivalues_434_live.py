"""Live: multi-row inserts and pandas to_sql (issue #434).

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (default SWTEST),
SMARTWIRE_TEST_PORT (default 5480). Makes the tables SW434_* and drops them.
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
TABLES = ["SW434_MV"]
from sqlalchemy import exc as sa_exc  # noqa: E402


def run(host):
    e = sa.create_engine(URL.create(
        "smartwire", username=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], host=host,
        port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")))
    try:
        m = sa.MetaData()
        t = sa.Table("sw434_mv", m, sa.Column("a", sa.Integer))
        m.create_all(e)
        try:
            with e.begin() as c:
                c.execute(t.insert().values([{"a": 1}, {"a": 2}]))
        except sa_exc.CompileError:
            pass
        else:
            raise AssertionError("multi-row VALUES did not raise CompileError")
        df = pd.DataFrame({"a": [1, 2, 3]})
        try:
            df.to_sql("sw434_mv", e, index=False, if_exists="append", method="multi", chunksize=2)
        except sa_exc.CompileError:
            pass
        else:
            raise AssertionError("to_sql(method='multi') did not raise CompileError")
        # The default executemany path inserts every row.
        df.to_sql("sw434_mv", e, index=False, if_exists="append", chunksize=2)
        with e.connect() as c:
            got = sorted(r[0] for r in c.exec_driver_sql("select a from sw434_mv"))
        assert got == [1, 2, 3], got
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
