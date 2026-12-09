"""Live: pandas to_sql keeps the server error (#806) and quotes keywords (#807).

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (default SWTEST),
SMARTWIRE_TEST_PORT (default 5480). Makes the tables T806_X and T807_X and
drops them. Exit codes: 0 = pass on every host; 1 = failed; 2 = no host set.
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
WORDS = "dec exclude first last nulls minus partition rows range".split()


def run(host):
    e = sa.create_engine(URL.create(
        "smartwire", username=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], host=host,
        port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")))
    try:
        with e.begin() as c:
            c.exec_driver_sql("create table t806_x (id int, v varchar(5))")
        try:
            pd.DataFrame({"id": [1, 2, 3], "v": ["ok", "this is far too long", "fine"]}
                         ).to_sql("t806_x", e, if_exists="append", index=False)
        except Exception as exc:
            assert "too large" in str(exc) or "too long" in str(exc), str(exc)
            assert exc.__cause__ is not None, "no __cause__"
        else:
            raise AssertionError("the oversize insert passed")
        with e.connect() as c:
            assert c.exec_driver_sql("select count(*) from t806_x").scalar() == 0
        df = pd.DataFrame({"id": [1, 2]})
        for w in WORDS:
            df[w] = [10, 20]
        df.to_sql("t807_x", e, if_exists="replace", index=False)
        back = pd.read_sql("select * from t807_x order by id", e)
        assert sorted(back.columns) == sorted(df.columns), list(back.columns)
        assert back[WORDS[0]].tolist() == [10, 20]
    finally:
        with e.begin() as c:
            for t in ("t806_x", "t807_x"):
                c.exec_driver_sql("drop table %s if exists" % t)
        e.dispose()


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        print("no SMARTWIRE_TEST_HOSTS")
        return 2
    for h in hosts:
        run(h)
        print("ok   live #806 #807 on host %d of %d" % (hosts.index(h) + 1, len(hosts)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
