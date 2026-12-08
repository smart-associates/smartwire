"""Live: reflection, automap and pandas on real appliances (issue #432).

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (default SWTEST),
SMARTWIRE_TEST_PORT (default 5480). Makes the tables SW432_* and drops them.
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
from sqlalchemy.ext.automap import automap_base  # noqa: E402

registry.register("smartwire", "smartwire_sqlalchemy.smartwire", "NetezzaDialect_smartwire")
DDL = ["create table SW432_P(pid int not null, pa int, pb int, primary key(pid), unique(pa, pb))",
       "create table SW432_C(cid int not null primary key, pa int, pb int,"
       " foreign key(pa, pb) references SW432_P(pa, pb))",
       "create table SW432_T(id int not null, s varchar(20) not null, primary key(id, s))"]
TABLES = ["SW432_C", "SW432_P", "SW432_T", "SW432_PD"]


def run(host):
    e = sa.create_engine(URL.create(
        "smartwire", username=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], host=host,
        port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")))
    try:
        with e.begin() as c:
            for s in DDL:
                c.exec_driver_sql(s)
        i = sa.inspect(e)
        names = i.get_table_names()
        assert {"sw432_p", "sw432_c", "sw432_t"} <= set(names), names
        assert i.get_pk_constraint("sw432_t")["constrained_columns"] == ["id", "s"]
        fks = i.get_foreign_keys("sw432_c")
        assert len(fks) == 1 and fks[0]["constrained_columns"] == ["pa", "pb"] \
            and fks[0]["referred_table"] == "sw432_p" \
            and fks[0]["referred_columns"] == ["pa", "pb"], fks
        uq = i.get_unique_constraints("sw432_p")
        assert [u["column_names"] for u in uq] == [["pa", "pb"]], uq
        t = sa.Table("sw432_c", sa.MetaData(), autoload_with=e)
        assert [c.name for c in t.primary_key.columns] == ["cid"]
        assert len(t.foreign_key_constraints) == 1
        m = sa.MetaData()
        m.reflect(e, only=["sw432_t", "sw432_c"])
        assert "sw432_p" in m.tables  # pulled in by the foreign key
        # Reflect only the test tables. SWTEST is shared, and another
        # session can drop its own table during a full-schema reflect.
        am = sa.MetaData()
        am.reflect(e, only=["sw432_p", "sw432_c", "sw432_t"])
        B = automap_base(metadata=am)
        B.prepare()
        for n in ("sw432_p", "sw432_c", "sw432_t"):
            assert hasattr(B.classes, n), n
        df = pd.DataFrame({"i": [1, 2], "j": [3, 4]})
        with e.begin() as c:
            df.to_sql("sw432_pd", c, index=False, dtype={"i": sa.Integer(), "j": sa.Integer()})
        with e.begin() as c:
            df.to_sql("sw432_pd", c, index=False, if_exists="replace",
                      dtype={"i": sa.Integer(), "j": sa.Integer()})
        with e.connect() as c:
            back = pd.read_sql_table("sw432_pd", c).sort_values("i")
        assert back["j"].tolist() == [3, 4], back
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
