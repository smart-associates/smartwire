"""Live: pandas to_sql with float, string and bytes columns (issue #433).

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (default SWTEST),
SMARTWIRE_TEST_PORT (default 5480). Makes the tables SW433_* and drops them.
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
TABLES = ["SW433_PD", "SW433_T"]


def run(host):
    e = sa.create_engine(URL.create(
        "smartwire", username=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], host=host,
        port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")))
    try:
        # pandas default types: BIGINT, Float(53), Text.
        df = pd.DataFrame({"i": [1, 2], "f": [1.5, 2.25], "s": ["a", "b"], "u": ["x", "y"]})
        assert df.to_sql("sw433_pd", e, index=False) == 2
        back = pd.read_sql_table("sw433_pd", e).sort_values("i")
        assert back["f"].tolist() == [1.5, 2.25] and back["s"].tolist() == ["a", "b"], back
        m = sa.MetaData()
        t = sa.Table("sw433_t", m, sa.Column("f", sa.Float(53)), sa.Column("t", sa.Text()),
                     sa.Column("ut", sa.UnicodeText()), sa.Column("b", sa.LargeBinary()))
        m.create_all(e)
        with e.begin() as c:
            c.execute(t.insert(), [{"f": 0.1, "t": "abc", "ut": "été", "b": b"\x00\x01"}])
        with e.connect() as c:
            row = c.execute(sa.select(t.c.f, t.c.t, t.c.ut)).one()
        assert row == (0.1, "abc", "été"), row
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
