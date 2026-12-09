"""Live: DISTRIBUTE ON, ORGANIZE ON and CreateTableAs (issue #500).

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (default SWTEST),
SMARTWIRE_TEST_PORT (default 5480). Makes the tables SW500_* and drops them.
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
TABLES = ['SW500_T', 'SW500_COPY', 'SW500_CT', 'SW500_CT2']


def run(host):
    e = sa.create_engine(URL.create(
        "smartwire", username=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], host=host,
        port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")))
    try:
        from smartwire_sqlalchemy.base import CreateTableAs
        m = sa.MetaData()
        t = sa.Table("sw500_t", m, sa.Column("k", sa.Integer), sa.Column("nm", sa.String(20)),
                     sa.Column("c", sa.Date), nzdbapi_distribute_on=["nm", "k"], nzdbapi_organize_on=["c"])
        m.create_all(e)
        with e.begin() as c:
            c.execute(t.insert(), [{"k": 1, "nm": "o'x"}, {"k": 2, "nm": "a\\b"}, {"k": 3, "nm": "z"}])
        opts = sa.inspect(e).get_table_options("sw500_t")
        assert opts == {"nzdbapi_distribute_on": ["nm", "k"], "nzdbapi_organize_on": ["c"]}, opts
        # Reflect, then create a copy: the copy keeps the keys.
        src = sa.Table("sw500_t", sa.MetaData(), autoload_with=e)
        m2 = sa.MetaData()
        src.to_metadata(m2, name="sw500_copy")
        m2.create_all(e)
        opts = sa.inspect(e).get_table_options("sw500_copy")
        assert opts["nzdbapi_distribute_on"] == ["nm", "k"], opts
        # CTAS with bound values, one with a quote and one with a backslash.
        for name, val in (("sw500_ct", "o'x"), ('"SW500_CT2"', "a\\b")):
            q = sa.select(t.c.k, t.c.nm).where(t.c.nm == val)
            with e.begin() as c:
                c.execute(CreateTableAs(name, q, distribute_on="k"))
            with e.connect() as c:
                got = c.exec_driver_sql("select k, nm from %s" % name).fetchall()
            assert [tuple(r) for r in got] == [(1 if val == "o'x" else 2, val)], got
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
