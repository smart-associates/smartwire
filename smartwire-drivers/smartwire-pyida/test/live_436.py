"""Live test of #436 in smartwire-pyida: describe(), min() and max().

Environment (no lab address or password is in the repository):
    SMARTWIRE_TEST_HOSTS     comma-separated: one NPS 7.x and one NPS 11.x
    SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD
    SMARTWIRE_TEST_DB        default SWTEST;  SMARTWIRE_TEST_PORT default 5480
    SMARTWIRE_TEST_INSTALLED 1 = import the installed wheel, not driver-src

Run: python3 test/live_436.py
Test tables SW436_A (4 rows with NULLs) and SW436_B (8 rows): dropped at the end.
Exit codes: 0 = all passed, 1 = a check failed, 2 = a variable is missing.
"""
import os
import sys

if os.environ.get("SMARTWIRE_TEST_INSTALLED") != "1":
    sys.path.insert(0, os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "..", "driver-src"))
import pandas as pd  # noqa: E402
import smartwire_pyida  # noqa: E402
from smartwire_pyida.base import IdaDataBase  # noqa: E402
from smartwire_pyida.frame import IdaDataFrame  # noqa: E402

print("smartwire_pyida %s from %s" % (smartwire_pyida.__version__, smartwire_pyida.__file__))
HOSTS = [h.strip() for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h.strip()]
USER = os.environ.get("SMARTWIRE_TEST_USER", "")
PASSWORD = os.environ.get("SMARTWIRE_TEST_PASSWORD", "")
DB = os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")
PORT = int(os.environ.get("SMARTWIRE_TEST_PORT", "5480"))
if not (HOSTS and USER and PASSWORD):
    print("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD")
    sys.exit(2)
failed = 0


def check(host, name, got, want):
    global failed
    ok = got == want
    failed += not ok
    print("PASS %s" % name if ok else
          "FAIL %s: got %r want %r" % (name, got, want))


def run(host):
    db = IdaDataBase({"host": host, "port": PORT, "database": DB,
                      "user": USER, "password": PASSWORD}, autocommit=True)
    try:
        for t in ("SW436_A", "SW436_B"):
            db.ida_query("DROP TABLE %s IF EXISTS" % t)
        db.ida_query('CREATE TABLE SW436_A (ID INT, X FLOAT, S VARCHAR(5), C VARCHAR(5))')
        db.ida_query("INSERT INTO SW436_A SELECT 1,1.5,'a','u' UNION ALL "
                     "SELECT 2,NULL,'b','u' UNION ALL SELECT 3,3.0,NULL,'v' UNION ALL "
                     "SELECT 4,4.0,'d','v'")
        db.ida_query("CREATE TABLE SW436_B (A FLOAT, B FLOAT)")
        db.ida_query("INSERT INTO SW436_B SELECT 1,10 UNION ALL SELECT 2,20 UNION ALL "
                     "SELECT 3,30 UNION ALL SELECT 4,40 UNION ALL SELECT 5,50 UNION ALL "
                     "SELECT 6,60 UNION ALL SELECT 7,70 UNION ALL SELECT 8,80")
        a = IdaDataFrame(db, "SW436_A")
        b = IdaDataFrame(db, "SW436_B")
        d = a[["ID", "X"]].describe()
        check(host, "4-row describe ID quartiles", list(d["ID"].iloc[4:7]), [1.5, 2.5, 3.5])
        check(host, "4-row describe X quartiles (3 values)", list(d["X"].iloc[4:7]), [2.25, 3.0, 3.5])
        check(host, "full 4-row describe runs", a.describe().shape[1] >= 2, True)
        one = b[["A"]].describe()
        check(host, "one-column cells are floats",
              {isinstance(x, float) for x in one["A"]}, {True})
        check(host, "one-column quartiles", list(one["A"].iloc[4:7]), [2.5, 4.5, 6.5])
        two = b.describe()
        check(host, "two-column quartiles B", list(two["B"].iloc[4:7]), [25.0, 45.0, 65.0])
        check(host, "min", list(a.min()), [1, 1.5, "a", "u"])
        check(host, "max", list(a.max()), [4, 4.0, "d", "v"])
    finally:
        for t in ("SW436_A", "SW436_B"):
            try:
                db.ida_query("DROP TABLE %s IF EXISTS" % t)
            except Exception as e:
                print("WARN drop %s: %r" % (t, e))
        db.close()


for h in HOSTS:
    print("== host %d" % (HOSTS.index(h) + 1))
    run(h)
print("FAILED" if failed else "ALL PASSED")
sys.exit(1 if failed else 0)
