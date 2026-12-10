"""Live: index skip (#850) and String/Unicode default length (#851).

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (default SWTEST),
SMARTWIRE_TEST_PORT (default 5480). Makes the tables T850_* and drops them.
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
TABLES = ["T850_PD", "T850_IX", "T850_STR", "T850_CAST"]


def run(host):
    e = sa.create_engine(URL.create(
        "smartwire", username=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], host=host,
        port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")))
    try:
        # #850: pandas default index=True.
        df = pd.DataFrame({"a": [1, 2]}, index=pd.Index([5, 6], name="k"))
        assert df.to_sql("t850_pd", e) == 2
        back = pd.read_sql_table("t850_pd", e).sort_values("k")
        assert back["k"].tolist() == [5, 6] and back["a"].tolist() == [1, 2], back
        # #850: Column(index=True), Index(), unique=True constraint.
        m = sa.MetaData()
        t = sa.Table("t850_ix", m, sa.Column("a", sa.Integer, unique=True),
                     sa.Column("b", sa.Integer, index=True), sa.Column("c", sa.Integer))
        sa.Index("ix_t850_c", t.c.c)
        m.create_all(e)
        assert sa.inspect(e).has_table("t850_ix")
        m.drop_all(e)
        # #851: String and Unicode, no length, in DDL and CAST.
        m = sa.MetaData()
        s = sa.Table("t850_str", m, sa.Column("id", sa.Integer),
                     sa.Column("s", sa.String), sa.Column("u", sa.Unicode))
        m.create_all(e)
        with e.begin() as c:
            c.execute(s.insert(), [{"id": 12, "s": "abc", "u": "été"}])
        with e.connect() as c:
            assert c.execute(sa.select(sa.cast(s.c.id, sa.String))).scalar() == "12"
            assert c.execute(sa.select(sa.cast(s.c.id, sa.Unicode))).scalar() == "12"
            assert c.execute(sa.select(s.c.id).where(sa.cast(s.c.id, sa.String).like("1%"))).scalar() == 12
            row = c.execute(sa.select(s.c.s, s.c.u)).one()
            assert row == ("abc", "été"), row
    finally:
        with e.begin() as c:
            for tname in TABLES:
                c.exec_driver_sql("drop table %s if exists" % tname)
        e.dispose()


def main():
    hosts = [h.strip() for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h.strip()]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for h in hosts:
        run(h)
        print("host %d: OK" % (hosts.index(h) + 1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
