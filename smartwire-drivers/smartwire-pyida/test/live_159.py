"""Live test of #159 on the smartwire (dict DSN) path of smartwire-pyida.

Hosts and credentials come from the environment, so that no lab address or
password is in the repository:

    SMARTWIRE_TEST_HOSTS     comma-separated: one NPS 7.x and one NPS 11.x
    SMARTWIRE_TEST_USER      a user that can create and drop a table
    SMARTWIRE_TEST_PASSWORD
    SMARTWIRE_TEST_DB        default SWTEST
    SMARTWIRE_TEST_PORT      default 5480
    SMARTWIRE_TEST_INSTALLED 1 = import the installed wheel, not driver-src
    SMARTWIRE_TEST_SMARTWIRE_JAR optional path of smartwirejdbc.jar: check 1
                             runs also on the jdbc:smartwire: path

Run: python3 test/live_159.py

The checks:
1. Empty, blank and comment-only SQL raise ValueError "no SQL statement" in
   ida_query and ida_scalar_query, and the session stays in step: SELECT 42
   gives 42 and SELECT 43 gives 43 after each one.
2. A statement after a comment still runs.
3. Manual-commit mode (autocommit=False): INSERT, then a failed scalar query.
   The error reaches the caller, the session is the same one (no silent
   reconnect), rollback() works, and the table is empty.
4. Information only, not counted: commit() after a failed statement. It must
   raise once smartwire-python #146 is fixed; before that fix it reads as a
   success and commits nothing.

The test table is SWI_159_T. It is dropped at the end.

Exit codes: 0 = every check passed on every host. 1 = a check failed.
2 = a required variable is not set.
"""
import os
import sys

if os.environ.get("SMARTWIRE_TEST_INSTALLED") != "1":
    sys.path.insert(0, os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "..", "driver-src"))
from smartwire_pyida.base import IdaDataBase  # noqa: E402
import smartwire_pyida  # noqa: E402
if os.environ.get("SMARTWIRE_TEST_INSTALLED") == "1":
    assert "driver-src" not in smartwire_pyida.__file__, smartwire_pyida.__file__
print("smartwire_pyida %s from %s" % (smartwire_pyida.__version__, smartwire_pyida.__file__))

HOSTS = [h.strip() for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h.strip()]
USER = os.environ.get("SMARTWIRE_TEST_USER", "")
PASSWORD = os.environ.get("SMARTWIRE_TEST_PASSWORD", "")
DB = os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")
PORT = int(os.environ.get("SMARTWIRE_TEST_PORT", "5480"))
TABLE = "SWI_159_T"
JAR = os.environ.get("SMARTWIRE_TEST_SMARTWIRE_JAR", "")

NO_SQL = ["", "   ", "-- c", "/* x */", " /* a */ -- b\n ;"]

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


def connect(host, autocommit):
    return IdaDataBase({"host": host, "port": PORT, "database": DB,
                        "user": USER, "password": PASSWORD},
                       autocommit=autocommit)


def check_no_sql(host, db):
    for q in NO_SQL:
        for fn in ("ida_query", "ida_scalar_query"):
            try:
                getattr(db, fn)(q)
                check(host, "%s(%r) raises" % (fn, q), False, "no error")
            except ValueError as e:
                check(host, "%s(%r) raises ValueError" % (fn, q),
                      "no SQL statement" in str(e), str(e))
            except Exception as e:
                check(host, "%s(%r) raises ValueError" % (fn, q), False,
                      "%s: %s" % (type(e).__name__, e))
            a = db.ida_scalar_query("SELECT 42")
            b = db.ida_scalar_query("SELECT 43")
            check(host, "in step after %s(%r)" % (fn, q), (int(a), int(b)) == (42, 43),
                  "got %r, %r" % (a, b))
    r = db.ida_scalar_query("-- c\nSELECT 44")
    check(host, "statement after a comment runs", int(r) == 44, "got %r" % (r,))
    r = db.ida_query("/* x */ SELECT 45 AS A", first_row_only=True)
    check(host, "ida_query after a block comment runs", tuple(int(x) for x in r) == (45,),
          "got %r" % (r,))


def run_jdbc(host):
    import smartwire_pyida
    db = smartwire_pyida.IdaDataBase(
        dsn="jdbc:smartwire://%s:%d/%s" % (host, PORT, DB), uid=USER, pwd=PASSWORD)
    try:
        check_no_sql(host + " via jdbc:smartwire:", db)
    finally:
        db.close()


def run_host(host):
    db = connect(host, True)
    try:
        check_no_sql(host, db)
        db.ida_query("DROP TABLE %s IF EXISTS" % TABLE)
        db.ida_query("CREATE TABLE %s (A INT)" % TABLE)
    finally:
        db.close()

    tx = connect(host, False)
    try:
        con0 = tx._con
        tx.ida_query("INSERT INTO %s VALUES (1)" % TABLE)
        try:
            tx.ida_scalar_query("SELECT 1/0")
            check(host, "failed scalar query raises", False, "no error")
        except Exception as e:
            check(host, "failed scalar query raises", "by 0" in str(e), str(e).strip())
        check(host, "same session after the error (no silent reconnect)",
              tx._con is con0)
        tx.rollback()
        check(host, "rollback() after the error", True)
        n = tx.ida_scalar_query("SELECT COUNT(*) FROM %s" % TABLE)
        check(host, "rolled-back INSERT is gone", n == 0, "count %r" % (n,))
        tx.rollback()

        # Information only (#146): commit() after a failed statement.
        tx.ida_query("INSERT INTO %s VALUES (2)" % TABLE)
        try:
            tx.ida_scalar_query("SELECT 1/0")
        except Exception:
            pass
        try:
            tx.commit()
            print("INFO %s: commit() after a failed statement did not raise "
                  "(smartwire-python #146)" % host)
        except Exception as e:
            print("INFO %s: commit() after a failed statement raised: %s"
                  % (host, str(e).strip()))
        try:
            tx.rollback()
        except Exception as e:
            print("INFO %s: rollback() after commit raised: %s" % (host, e))
    finally:
        tx.close()

    db = connect(host, True)
    try:
        n = db.ida_scalar_query("SELECT COUNT(*) FROM %s" % TABLE)
        print("INFO %s: rows after the failed commit: %r" % (host, n))
        db.ida_query("DROP TABLE %s" % TABLE)
        left = db.ida_scalar_query(
            "SELECT COUNT(*) FROM _V_OBJECT_DATA WHERE OBJNAME LIKE 'SWI_159%'")
        check(host, "no SWI_159 object left", left == 0, "count %r" % (left,))
    finally:
        db.close()


def main():
    if not (HOSTS and USER and PASSWORD):
        print("Set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD.")
        return 2
    if JAR:
        # The JVM starts once per process, with this class path.
        os.environ["CLASSPATH"] = JAR
    for host in HOSTS:
        try:
            run_host(host)
        except Exception as e:
            check(host, "run", False, "%s: %s" % (type(e).__name__, e))
        if JAR:
            try:
                run_jdbc(host)
            except Exception as e:
                check(host, "jdbc run", False, "%s: %s" % (type(e).__name__, e))
        else:
            print("SKIP %s: jdbc:smartwire: (SMARTWIRE_TEST_SMARTWIRE_JAR not set)" % host)
    print("passed %d, failed %d" % (passed, failed))
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
