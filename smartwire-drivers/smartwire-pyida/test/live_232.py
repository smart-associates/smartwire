"""Live test of #232 in smartwire-pyida: the autocommit mode belongs to each
IdaDataBase, not to the process.

Hosts and credentials come from the environment, so that no lab address or
password is in the repository:

    SMARTWIRE_TEST_HOSTS         comma-separated: one NPS 7.x and one NPS 11.x
    SMARTWIRE_TEST_USER          a user that can create and drop a table
    SMARTWIRE_TEST_PASSWORD
    SMARTWIRE_TEST_DB            default SWTEST
    SMARTWIRE_TEST_PORT          default 5480
    SMARTWIRE_TEST_INSTALLED     1 = import the installed wheel, not driver-src

Run: python3 test/live_232.py

The checks, on each host (obs is an autocommit connection that observes):
1. A manual connection A, then an autocommit connection B opened LATER.
   A.as_idadataframe(...) and A.rollback(): the table must not exist.
   Before #232, B set AUTOCOMMIT=True for the process and A was committed.
2. An autocommit connection X, then a manual connection M opened LATER.
   X.as_idadataframe(...): the table must exist for obs (committed).
   M.ida_query(INSERT, autocommit=True): M is manual, so obs must not see the
   row; M.rollback() removes it; M.commit() of a new INSERT makes it visible.
3. The driver does not write the environment variable AUTOCOMMIT.
4. A user-set AUTOCOMMIT=True does not make close() of a manual connection
   commit: an INSERT before close() is not in the table.

The test objects are SW232_*. They are dropped at the end.

Exit codes: 0 = every check passed on every host. 1 = a check failed.
2 = a required variable is not set.
"""
import os
import sys

if os.environ.get("SMARTWIRE_TEST_INSTALLED") != "1":
    sys.path.insert(0, os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "..", "driver-src"))
import pandas as pd  # noqa: E402
import smartwire_pyida  # noqa: E402
from smartwire_pyida.base import IdaDataBase  # noqa: E402
if os.environ.get("SMARTWIRE_TEST_INSTALLED") == "1":
    assert "driver-src" not in smartwire_pyida.__file__, smartwire_pyida.__file__
print("smartwire_pyida %s from %s" % (smartwire_pyida.__version__, smartwire_pyida.__file__))

HOSTS = [h.strip() for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h.strip()]
USER = os.environ.get("SMARTWIRE_TEST_USER", "")
PASSWORD = os.environ.get("SMARTWIRE_TEST_PASSWORD", "")
DB = os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")
PORT = int(os.environ.get("SMARTWIRE_TEST_PORT", "5480"))

TABLES = ["SW232_Q1", "SW232_Q2", "SW232_R", "SW232_P"]
DF = pd.DataFrame({"A": [1, 2]})

passed = 0
failed = 0


def check(label, name, ok, detail=""):
    global passed, failed
    if ok:
        passed += 1
        print("PASS %s: %s" % (label, name))
    else:
        failed += 1
        print("FAIL %s: %s %s" % (label, name, detail))


def native(host, autocommit):
    return IdaDataBase({"host": host, "port": PORT, "database": DB,
                        "user": USER, "password": PASSWORD},
                       autocommit=autocommit)


def exists(obs, table):
    return int(obs.ida_scalar_query(
        "SELECT COUNT(*) FROM _V_TABLE WHERE TABLENAME = '%s'" % table))


def rows(obs, where):
    return int(obs.ida_scalar_query("SELECT COUNT(*) FROM SW232_P WHERE %s" % where))


def drop_all(obs):
    for t in TABLES:
        obs.ida_query("DROP TABLE %s IF EXISTS" % t)


def run_host(host):
    os.environ.pop("AUTOCOMMIT", None)
    obs = native(host, True)
    opened = []
    try:
        drop_all(obs)
        check(host, "the driver does not write AUTOCOMMIT",
              os.environ.get("AUTOCOMMIT") is None, repr(os.environ.get("AUTOCOMMIT")))

        # 1. manual A, then autocommit B opened later.
        a = native(host, False)
        opened.append(a)
        a.as_idadataframe(DF, "SW232_Q1")
        a.rollback()
        check(host, "1a manual A alone: rollback removes the table",
              exists(obs, "SW232_Q1") == 0)
        b = native(host, True)
        opened.append(b)
        a.as_idadataframe(DF, "SW232_Q2")
        a.rollback()
        check(host, "1b manual A after autocommit B opened: rollback removes the table",
              exists(obs, "SW232_Q2") == 0)
        check(host, "1c A is still manual", a._manual_commit() is True)

        # 2. autocommit X, then manual M opened later.
        x = native(host, True)
        opened.append(x)
        obs.ida_query("CREATE TABLE SW232_P (A INT)")
        m = native(host, False)
        opened.append(m)
        x.as_idadataframe(DF, "SW232_R")
        check(host, "2a autocommit X after manual M opened: the table is committed",
              exists(obs, "SW232_R") == 1)
        m.ida_query("INSERT INTO SW232_P VALUES (12)", autocommit=True)
        check(host, "2b manual M: ida_query(autocommit=True) does not commit",
              rows(obs, "A = 12") == 0)
        m.rollback()
        check(host, "2c manual M: rollback() removes the row", rows(obs, "A = 12") == 0)
        m.ida_query("INSERT INTO SW232_P VALUES (13)")
        m.commit()
        check(host, "2d manual M: commit() commits", rows(obs, "A = 13") == 1)

        # 4. a user-set AUTOCOMMIT=True does not make close() commit.
        os.environ["AUTOCOMMIT"] = "True"
        try:
            m.ida_query("INSERT INTO SW232_P VALUES (14)")
            opened.remove(m)
            m.close()
        finally:
            os.environ.pop("AUTOCOMMIT", None)
        check(host, "4 close() of manual M with AUTOCOMMIT=True set does not commit",
              rows(obs, "A = 14") == 0)
        check(host, "3 the driver does not write AUTOCOMMIT (after 4 opens)",
              os.environ.get("AUTOCOMMIT") is None, repr(os.environ.get("AUTOCOMMIT")))
    finally:
        for db in opened:
            try:
                db.rollback()
                db._con.close()
            except Exception as e:
                print("WARN %s: close: %s: %s" % (host, type(e).__name__, e))
        drop_all(obs)
        left = obs.ida_scalar_query(
            "SELECT COUNT(*) FROM _V_TABLE WHERE TABLENAME LIKE 'SW232%'")
        check(host, "no SW232 table left", int(left) == 0, "count %r" % (left,))
        obs._con.close()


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
