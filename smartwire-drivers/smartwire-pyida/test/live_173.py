"""Live test of #173: pyida returns the last result set with a description.

Hosts and credentials come from the environment, so that no lab address or
password is in the repository:

    SMARTWIRE_TEST_HOSTS     comma-separated: one NPS 7.x and one NPS 11.x
    SMARTWIRE_TEST_USER      a user that can create and drop a table
    SMARTWIRE_TEST_PASSWORD
    SMARTWIRE_TEST_DB        default SWTEST
    SMARTWIRE_TEST_PORT      default 5480
    SMARTWIRE_TEST_INSTALLED 1 = import the installed wheel, not driver-src

Put the smartwire-python driver with #154 (one result set per statement) on
PYTHONPATH. With an older driver, the server answers merge into one set.

Run: python3 test/live_173.py

The test table is SWI_173_T. It is dropped at the end.

Exit codes: 0 = every check passed on every host. 1 = a check failed.
2 = a required variable is not set.
"""
import os
import sys

if os.environ.get("SMARTWIRE_TEST_INSTALLED") != "1":
    sys.path.insert(0, os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "..", "driver-src"))
import smartwire  # noqa: E402
import smartwire_pyida  # noqa: E402
from smartwire_pyida.base import IdaDataBase  # noqa: E402
print("smartwire_pyida %s from %s" % (smartwire_pyida.__version__, smartwire_pyida.__file__))
print("smartwire from %s, nextset: %s" % (smartwire.__file__,
                                           hasattr(smartwire.Cursor, "nextset")))

HOSTS = [h.strip() for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h.strip()]
USER = os.environ.get("SMARTWIRE_TEST_USER", "")
PASSWORD = os.environ.get("SMARTWIRE_TEST_PASSWORD", "")
DB = os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")
PORT = int(os.environ.get("SMARTWIRE_TEST_PORT", "5480"))
T = "SWI_173_T"

passed = 0
failed = 0


def check(host, name, ok, detail=""):
    global passed, failed
    if ok:
        passed += 1
    else:
        failed += 1
    print("%s %s: %s%s" % ("PASS" if ok else "FAIL", host, name,
                           (" (" + detail + ")") if detail else ""))


def series(r):
    if r is None or not hasattr(r, "name"):
        return r
    return (str(r.name).upper(), [int(v) for v in r])


def run_host(host):
    db = IdaDataBase({"host": host, "port": PORT, "database": DB,
                      "user": USER, "password": PASSWORD}, autocommit=True)
    try:
        db.ida_query("DROP TABLE %s IF EXISTS" % T)
        db.ida_query("CREATE TABLE %s (A INT)" % T)
        cases = [
            ("SET DATESTYLE TO ISO; SELECT 5 AS A", ("A", [5])),
            ("INSERT INTO %s VALUES (1); SELECT 6 AS B" % T, ("B", [6])),
            ("SELECT 1 AS X; SELECT 2 AS Y", ("Y", [2])),
            ("SELECT 3 AS C", ("C", [3])),
            ("SELECT 4 AS D; INSERT INTO %s VALUES (2)" % T, ("D", [4])),
            ("INSERT INTO %s VALUES (3); SELECT A FROM %s ORDER BY A" % (T, T), ("A", [1, 2, 3])),
        ]
        for q, want in cases:
            try:
                got = series(db.ida_query(q))
            except Exception as e:
                got = "%s: %s" % (type(e).__name__, e)
            check(host, "ida_query(%r)" % q, got == want, "got %r" % (got,))
        q = "INSERT INTO %s VALUES (4); INSERT INTO %s VALUES (5)" % (T, T)
        got = db.ida_query(q)
        check(host, "ida_query(%r) is None" % q, got is None, "got %r" % (got,))
        q = "SET DATESTYLE TO ISO; SELECT 8 AS E; SELECT 9 AS F"
        got = db.ida_query(q, first_row_only=True)
        check(host, "ida_query(%r, first_row_only=True)" % q,
              tuple(int(v) for v in got) == (9,), "got %r" % (got,))
        for q, want in (("SET DATESTYLE TO ISO; SELECT 7", 7),
                        ("INSERT INTO %s VALUES (6); SELECT 6" % T, 6),
                        ("SELECT 1; SELECT 2", 2), ("SELECT 3", 3)):
            got = db.ida_scalar_query(q)
            check(host, "ida_scalar_query(%r)" % q, int(got) == want, "got %r" % (got,))
        n = int(db.ida_scalar_query("SELECT COUNT(*) FROM %s" % T))
        check(host, "every INSERT ran once", n == 6, "count %d" % n)
        got = (int(db.ida_scalar_query("SELECT 42")), int(db.ida_scalar_query("SELECT 43")))
        check(host, "in step after the multi-statement SQL", got == (42, 43), "got %r" % (got,))
        db.ida_query("DROP TABLE %s" % T)
        left = int(db.ida_scalar_query(
            "SELECT COUNT(*) FROM _V_OBJECT_DATA WHERE OBJNAME LIKE 'SWI_173%'"))
        check(host, "no SWI_173 object left", left == 0, "count %d" % left)
    finally:
        db.close()


def main():
    if not (HOSTS and USER and PASSWORD):
        print("Set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD.")
        return 2
    for host in HOSTS:
        try:
            run_host(host)
        except Exception as e:
            check(host, "run", False, "%s: %s" % (type(e).__name__, e))
    print("passed %d, failed %d" % (passed, failed))
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
