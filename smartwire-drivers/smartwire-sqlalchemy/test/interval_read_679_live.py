"""Live: an Interval column gives datetime.timedelta (issue #679).

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (default SWTEST),
SMARTWIRE_TEST_PORT (default 5480). Makes the table SW679_IV and drops it.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import datetime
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


def run(host):
    e = sa.create_engine(URL.create(
        "smartwire", username=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], host=host,
        port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")))
    try:
        md = sa.MetaData()
        t = sa.Table("sw679_iv", md, sa.Column("id", sa.Integer), sa.Column("iv", sa.Interval))
        md.create_all(e)
        td = datetime.timedelta
        want = {1: td(days=3, hours=4), 2: td(days=-3, hours=-4), 3: td(seconds=-1.5),
                4: td(0), 5: td(days=1, hours=4, minutes=5, seconds=6, milliseconds=789)}
        with e.begin() as c:
            c.execute(t.insert(), [{"id": k, "iv": v} for k, v in want.items()])
            c.execute(t.insert(), {"id": 6, "iv": None})
        with e.connect() as c:
            rows = dict(c.execute(sa.select(t.c.id, t.c.iv)).all())
            assert rows.pop(6) is None
            assert rows == want, rows
        # reflection: a reflected interval column also gives timedelta
        rt = sa.Table("sw679_iv", sa.MetaData(), autoload_with=e)
        with e.connect() as c:
            assert c.execute(sa.select(rt.c.iv).where(rt.c.id == 1)).scalar() == want[1]
    finally:
        with e.begin() as c:
            c.exec_driver_sql("drop table sw679_iv if exists")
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
