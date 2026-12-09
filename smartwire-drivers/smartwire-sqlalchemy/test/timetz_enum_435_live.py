"""Live: TIMETZ reflection and sqlalchemy.Enum (issue #435).

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (default SWTEST),
SMARTWIRE_TEST_PORT (default 5480). Makes the tables SW435_* and drops them.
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
TABLES = ["SW435_T", "SW435_E", "SW435_COPY"]
from sqlalchemy import exc as sa_exc  # noqa: E402


def run(host):
    e = sa.create_engine(URL.create(
        "smartwire", username=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], host=host,
        port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")))
    try:
        with e.begin() as c:
            c.exec_driver_sql("create table SW435_T(id int, ttz timetz)")
            c.exec_driver_sql("insert into SW435_T values (1, '10:11:12+02:00')")
        col = [x for x in sa.inspect(e).get_columns("sw435_t") if x["name"] == "ttz"][0]
        assert isinstance(col["type"], sa.Time) and col["type"].timezone, col
        # Reflected metadata makes a column of the same type.
        src = sa.Table("sw435_t", sa.MetaData(), autoload_with=e)
        m2 = sa.MetaData()
        src.to_metadata(m2, name="sw435_copy")
        m2.create_all(e)
        col2 = [x for x in sa.inspect(e).get_columns("sw435_copy") if x["name"] == "ttz"][0]
        assert isinstance(col2["type"], sa.Time) and col2["type"].timezone, col2
        df = pd.read_sql_table("sw435_t", e)
        assert len(df) == 1, df
        # Enum works as a non-native VARCHAR.
        en = sa.Enum("a", "b", name="e1")
        with e.connect() as c:
            assert c.execute(sa.select(sa.cast(sa.literal("a"), en))).scalar() == "a"
        m = sa.MetaData()
        t = sa.Table("sw435_e", m, sa.Column("x", en))
        m.create_all(e)
        with e.begin() as c:
            c.execute(t.insert(), [{"x": "a"}, {"x": "b"}])
        with e.connect() as c:
            assert sorted(c.execute(sa.select(t.c.x)).scalars()) == ["a", "b"]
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
