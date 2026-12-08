"""Live test of #159 in smartwire-pyida: empty SQL and failed transactions.

Hosts and credentials come from the environment, so that no lab address or
password is in the repository:

    SMARTWIRE_TEST_HOSTS         comma-separated: one NPS 7.x and one NPS 11.x
    SMARTWIRE_TEST_USER          a user that can create and drop a table
    SMARTWIRE_TEST_PASSWORD
    SMARTWIRE_TEST_DB            default SWTEST
    SMARTWIRE_TEST_PORT          default 5480
    SMARTWIRE_TEST_INSTALLED     1 = import the installed wheel, not driver-src
    SMARTWIRE_TEST_SMARTWIRE_JAR optional path of smartwirejdbc.jar: the SQL
                                 checks run also on the jdbc:smartwire: path
    SMARTWIRE_TEST_NZJDBC_JAR    optional path of IBM nzjdbc3.jar: the
                                 transaction checks run also on jdbc:netezza:

Run: python3 test/live_159.py

The checks, on each host:
1. Empty, blank and comment-only SQL raise ValueError "no SQL statement" in
   ida_query and ida_scalar_query, and the session stays in step: SELECT 42
   gives 42 and SELECT 43 gives 43 after each one.
2. A statement after a comment runs ("-- c\\rSELECT 44": NPS ends a '--'
   comment at CR too; nested block comments). An unterminated block comment
   goes to the server, which gives its own error.
3. Manual-commit mode (autocommit=False), on the smartwire path and on the
   jdbc:netezza: path: INSERT, then a failed query. The error reaches the
   caller; the session is the same one; a later SELECT raises "transaction is
   aborted"; commit() raises "rolled back" and commits nothing; the next
   transaction commits; rollback() of a third transaction undoes its INSERT.
4. close() of a manual-commit connection in a failed transaction rolls
   back and closes the connection. The environment variable AUTOCOMMIT=True
   does not change that (#232: the mode belongs to the connection).

The rollback check of step 3 needs a driver with real repeated transactions:
smartwire-python with #146, or the IBM jar. With an older smartwire-python
the script prints it as INFO and does not count it.

The test table is SWI_159_T. It is dropped at the end.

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
from smartwire_pyida.exceptions import IdaDataBaseError  # noqa: E402
if os.environ.get("SMARTWIRE_TEST_INSTALLED") == "1":
    assert "driver-src" not in smartwire_pyida.__file__, smartwire_pyida.__file__
print("smartwire_pyida %s from %s" % (smartwire_pyida.__version__, smartwire_pyida.__file__))
print("smartwire %s from %s" % (getattr(smartwire, "__version__", "?"), smartwire.__file__))
DRIVER_146 = hasattr(smartwire, "TransactionAbortedError")

HOSTS = [h.strip() for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h.strip()]
USER = os.environ.get("SMARTWIRE_TEST_USER", "")
PASSWORD = os.environ.get("SMARTWIRE_TEST_PASSWORD", "")
DB = os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")
PORT = int(os.environ.get("SMARTWIRE_TEST_PORT", "5480"))
TABLE = "SWI_159_T"
SW_JAR = os.environ.get("SMARTWIRE_TEST_SMARTWIRE_JAR", "")
NZ_JAR = os.environ.get("SMARTWIRE_TEST_NZJDBC_JAR", "")

NO_SQL = ["", "   ", "-- c", "/* x */", " /* a */ -- b\n ;", "-- a\r-- b\r",
          "/* a /* b */ SELECT 7 */"]

passed = 0
failed = 0


def check(label, name, ok, detail=""):
    global passed, failed
    if ok:
        passed += 1
    else:
        failed += 1
    print("%s %s: %s%s" % ("PASS" if ok else "FAIL", label, name,
                           (" (" + detail.strip() + ")") if detail else ""))


def raises(fn, exc=Exception):
    try:
        fn()
    except exc as e:
        return e
    return None


def native(host, autocommit):
    return IdaDataBase({"host": host, "port": PORT, "database": DB,
                        "user": USER, "password": PASSWORD},
                       autocommit=autocommit)


def jdbc(kind, host, autocommit=True):
    return IdaDataBase(dsn="jdbc:%s://%s:%d/%s" % (kind, host, PORT, DB),
                       uid=USER, pwd=PASSWORD, autocommit=autocommit)


def check_no_sql(label, db, nested=True):
    """nested=False: the driver refuses nested block comments itself (the
    smartwire JDBC jar), so those cases are left out."""
    for q in NO_SQL:
        for fn in ("ida_query", "ida_scalar_query"):
            e = raises(lambda: getattr(db, fn)(q))
            check(label, "%s(%r) raises ValueError" % (fn, q),
                  isinstance(e, ValueError) and "no SQL statement" in str(e),
                  "%s: %s" % (type(e).__name__, e))
            a = db.ida_scalar_query("SELECT 42")
            b = db.ida_scalar_query("SELECT 43")
            check(label, "in step after %s(%r)" % (fn, q), (int(a), int(b)) == (42, 43),
                  "got %r, %r" % (a, b))
    for q, want in (("-- c\nSELECT 44", 44), ("-- c\rSELECT 45", 45),
                    ("/* a /* b */ */ SELECT 46", 46), (" ; SELECT 47", 47)):
        if "/* b" in q and not nested:
            continue
        r = db.ida_scalar_query(q)
        check(label, "%r runs" % q, int(r) == want, "got %r" % (r,))
    r = db.ida_query("/* x */ SELECT 48 AS A", first_row_only=True)
    check(label, "ida_query after a block comment runs", tuple(int(x) for x in r) == (48,),
          "got %r" % (r,))
    if not nested:
        return
    e = raises(lambda: db.ida_scalar_query("/* a /* b */ SELECT 3"))
    check(label, "unterminated comment goes to the server",
          e is not None and not isinstance(e, ValueError) and "nterminated" in str(e),
          "%s: %s" % (type(e).__name__, e))
    a = db.ida_scalar_query("SELECT 42")
    check(label, "in step after the server error", int(a) == 42, "got %r" % (a,))


def count(adm):
    return int(adm.ida_scalar_query("SELECT COUNT(*) FROM %s" % TABLE))


def check_tx(label, adm, tx, rollback_is_real, driver_refuses=False):
    """adm: an autocommit session for the counts; tx: a manual-commit one.
    driver_refuses: the driver raises in a failed transaction by itself
    (smartwire-python with #146)."""
    adm.ida_query("TRUNCATE TABLE %s" % TABLE)
    con0 = tx._con
    tx.ida_query("INSERT INTO %s VALUES (1)" % TABLE)
    e = raises(lambda: tx.ida_scalar_query("SELECT 1/0"))
    check(label, "failed query raises", e is not None and "by 0" in str(e), str(e))
    check(label, "same session after the error", tx._con is con0)
    e = raises(lambda: tx.ida_query("SELECT A FROM %s" % TABLE))
    check(label, "SELECT after the error raises",
          isinstance(e, IdaDataBaseError) and "transaction is aborted" in str(e), str(e))
    e = raises(lambda: tx.commit())
    check(label, "commit() after the error raises",
          isinstance(e, IdaDataBaseError) and "rolled back" in str(e), str(e))
    n = count(adm)
    check(label, "nothing committed", n == 0, "count %r" % n)

    tx.ida_query("INSERT INTO %s VALUES (2)" % TABLE)
    tx.commit()
    n = count(adm)
    check(label, "next transaction commits", n == 1, "count %r" % n)

    tx.ida_query("INSERT INTO %s VALUES (3)" % TABLE)
    tx.rollback()
    n = count(adm)
    if rollback_is_real:
        check(label, "rollback() of a later transaction undoes it", n == 1, "count %r" % n)
    else:
        print("INFO %s: rollback() of a later transaction: count %r, want 1 "
              "(needs smartwire-python #146)" % (label, n))

    adm.ida_query("TRUNCATE TABLE %s" % TABLE)
    tx.ida_query("INSERT INTO %s VALUES (4)" % TABLE)
    raises(lambda: tx.ida_scalar_query("SELECT 1/0"))
    tx.rollback()
    n = count(adm)
    if rollback_is_real:
        check(label, "rollback() after the error undoes the INSERT", n == 0, "count %r" % n)
    else:
        print("INFO %s: rollback() after the error in a later transaction: count "
              "%r, want 0 (needs smartwire-python #146)" % (label, n))

    if driver_refuses:
        # A failure that pyida did not see (a statement on the raw cursor).
        # The probe of the next call gets TransactionAbortedError: the session
        # is alive, so no reconnect, and the error reaches the caller.
        tx.ida_query("INSERT INTO %s VALUES (6)" % TABLE)
        con0 = tx._con
        raises(lambda: tx._con.cursor().execute("SELECT 1/0"))
        e = raises(lambda: tx.ida_scalar_query("SELECT 42"))
        check(label, "statement after an unseen failure raises", e is not None,
              "%s: %s" % (type(e).__name__, e))
        check(label, "same session after an unseen failure (no reconnect)",
              tx._con is con0)
        tx.rollback()
        n = count(adm)
        check(label, "rollback() after an unseen failure undoes the INSERT",
              n == 0, "count %r" % n)


def check_close(label, tx, adm):
    # #232: before, AUTOCOMMIT=True in the environment made close() commit a
    # manual-commit connection, and the commit of the failed transaction
    # raised. Now close() follows the mode of the connection: it rolls back.
    old = os.environ.get("AUTOCOMMIT")
    os.environ["AUTOCOMMIT"] = "True"
    try:
        tx.ida_query("INSERT INTO %s VALUES (5)" % TABLE)
        raises(lambda: tx.ida_scalar_query("SELECT 1/0"))
        e = raises(lambda: tx.close())
        check(label, "close() in a failed manual transaction rolls back with no error",
              e is None, str(e))
    finally:
        if old is None:
            del os.environ["AUTOCOMMIT"]
        else:
            os.environ["AUTOCOMMIT"] = old
    e = raises(lambda: tx._con.cursor().execute("select 1"))
    check(label, "the connection is closed after close()", e is not None,
          "%s: %s" % (type(e).__name__, e))
    n = int(adm.ida_scalar_query("SELECT COUNT(*) FROM %s WHERE A = 5" % TABLE))
    check(label, "close() did not commit the INSERT", n == 0, "count %r" % n)


def run_host(host):
    adm = native(host, True)
    try:
        check_no_sql(host, adm)
        adm.ida_query("DROP TABLE %s IF EXISTS" % TABLE)
        adm.ida_query("CREATE TABLE %s (A INT)" % TABLE)

        tx = native(host, False)
        try:
            check_tx(host, adm, tx, DRIVER_146, driver_refuses=DRIVER_146)
        finally:
            tx.close()
        check_close(host, native(host, False), adm)

        if NZ_JAR:
            label = host + " via jdbc:netezza:"
            tx = jdbc("netezza", host, autocommit=False)
            try:
                check_tx(label, adm, tx, True)
            finally:
                tx.close()
            check_close(label, jdbc("netezza", host, autocommit=False), adm)
        else:
            print("SKIP %s: jdbc:netezza: (SMARTWIRE_TEST_NZJDBC_JAR not set)" % host)

        if SW_JAR:
            db = jdbc("smartwire", host)
            try:
                check_no_sql(host + " via jdbc:smartwire:", db, nested=False)
            finally:
                db.close()
        else:
            print("SKIP %s: jdbc:smartwire: (SMARTWIRE_TEST_SMARTWIRE_JAR not set)" % host)

        print("INFO %s: rows left: %r" % (host, count(adm)))
        adm.ida_query("DROP TABLE %s" % TABLE)
        left = adm.ida_scalar_query(
            "SELECT COUNT(*) FROM _V_OBJECT_DATA WHERE OBJNAME LIKE 'SWI_159%'")
        check(host, "no SWI_159 object left", int(left) == 0, "count %r" % (left,))
    finally:
        adm.close()


def main():
    if not (HOSTS and USER and PASSWORD):
        print("Set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD.")
        return 2
    jars = [j for j in (SW_JAR, NZ_JAR) if j]
    if jars:
        # The JVM starts once per process, with this class path.
        os.environ["CLASSPATH"] = os.pathsep.join(jars)
    for host in HOSTS:
        try:
            run_host(host)
        except Exception as e:
            check(host, "run", False, "%s: %s" % (type(e).__name__, e))
    print("passed %d, failed %d" % (passed, failed))
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
