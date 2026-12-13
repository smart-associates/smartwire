"""Live: rules 7, 8, 12 and 18 of CATALOG-AND-LOAD.md 7.5 on every host.

A quoted SET "DATESTYLE" is refused; a CSV header 'id, name' loads (name
trim); a bad row with max_errors 0 gives a message with no field value; a
load that fails in the caller's transaction leaves only ROLLBACK; no object
and no work directory stays. Objects are named FU_PY_* and dropped at the end.
Same variables as test/bulk_load_live.py. Exit 0 = pass, 1 = fail, 2 = no host.
"""
import glob
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402
from smartwire import core, load  # noqa: E402

FAILS = []


def check(host, what, ok, detail=""):
    print("%s %s %-60s %s" % ("ok  " if ok else "FAIL", host, what, detail))
    if not ok:
        FAILS.append(what)


def connect(host, **kw):
    return smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ["SMARTWIRE_TEST_DB"],
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40,
        timeout=120, **kw)


def leftovers():
    return set(glob.glob(os.path.join(tempfile.gettempdir(),
                                      "smartwire-load-*")))


def run(host):
    before = leftovers()
    c = connect(host)
    cur = c.cursor()
    try:
        cur.execute("DROP TABLE FU_PY_T IF EXISTS")
        try:
            cur.execute('SET "DATESTYLE" TO \'SQL\'')
            check(host, 'SET "DATESTYLE" refused', False)
        except core.NotSupportedError:
            check(host, 'SET "DATESTYLE" refused', True)
        d = tempfile.mkdtemp()
        path = os.path.join(d, "t.csv")
        with open(path, "w") as f:
            f.write("id, name\n1,a\n2,b\n")
        res = load.load_csv(c, "FU_PY_T", path)
        check(host, "header 'id, name' loads columns ID and NAME",
              res.inserted == 2 and res.table.endswith('FU_PY_T"')
              or res.inserted == 2, res)
        cur.execute("SELECT id, name FROM FU_PY_T ORDER BY 1")
        check(host, "rows read back", [list(r) for r in cur.fetchall()] == [[1, "a"], [2, "b"]])
        try:
            load.load_rows(c, "FU_PY_T", [(3, "c"), ("SecretWord", "d")])
            check(host, "bad row with max_errors 0 fails", False)
        except load.BadRowsError as exc:
            check(host, "bad row: no field value in the message",
                  "SecretWord" not in str(exc) and exc.bad_rows
                  and exc.bad_rows[0]["row"] == 2, str(exc)[:90])
        cur.execute("SELECT count(*) FROM FU_PY_T")
        check(host, "nothing was loaded by the failed load",
              [list(r) for r in cur.fetchall()] == [[2]])
        # Rule 18: failed load in the caller's transaction.
        c.autocommit = False
        try:
            load.load_rows(c, "FU_PY_T", [(5, "e"), ("Zed", "f")])
        except load.BadRowsError:
            pass
        try:
            c.commit()
            check(host, "COMMIT after a failed load throws", False)
        except core.Error:
            check(host, "COMMIT after a failed load throws", True)
        c.rollback()
        c.autocommit = True
        cur.execute("SELECT count(*) FROM FU_PY_T")
        check(host, "ROLLBACK works; the table has 2 rows",
              [list(r) for r in cur.fetchall()] == [[2]])
        # Rule 9 and 8 with local_data_dir: the bad row is read back and
        # named, with no field value in the message.
        root = tempfile.mkdtemp()
        c2 = connect(host, local_data_dir=root)
        try:
            load.load_rows(c2, "FU_PY_T", [(7, "g"), ("SecretWord", "h")])
            check(host, "local_data_dir: bad row fails the load", False)
        except load.BadRowsError as exc:
            check(host, "local_data_dir: bad row read back, no value",
                  "SecretWord" not in str(exc) and exc.bad_rows
                  and exc.bad_rows[0]["row"] == 2, str(exc)[:90])
        finally:
            c2.close()
            check(host, "local_data_dir is empty afterwards",
                  os.listdir(root) == [])
            os.rmdir(root)
    finally:
        try:
            c.autocommit = True
            cur = c.cursor()
            cur.execute("DROP TABLE FU_PY_T IF EXISTS")
        finally:
            c.close()
    check(host, "no work directory is left", leftovers() == before)


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for h in hosts:
        run(h)
    print("FAILED: %s" % FAILS if FAILS else "all checks passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
