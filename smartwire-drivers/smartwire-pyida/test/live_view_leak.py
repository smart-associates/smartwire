"""Live test of smartwire-pyida: no temporary view stays after a failed
get_columns read or after close(), and close() commits no caller work.

Environment (no lab address or password is in the repository):
    SMARTWIRE_TEST_HOSTS     comma-separated NPS hosts
    SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD
    SMARTWIRE_TEST_DB        the test database;  SMARTWIRE_TEST_PORT default 5480

Run: python3 test/live_view_leak.py
Test objects SW_PYIDA_VIEWLEAK, SW_PYIDA_VIEWLEAK_KEEP and the views
TEMP_VIEW_SW_PYIDA_VIEWLEAK_*: dropped at the end. A second session counts
the views by name in _V_VIEW. Exit codes: 0 = all passed, 1 = a check
failed, 2 = a variable is missing.
"""
import os
import sys

sys.path.insert(0, os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "..", "driver-src"))
import smartwire  # noqa: E402
from smartwire_pyida.base import IdaDataBase  # noqa: E402
from smartwire_pyida.frame import IdaDataFrame  # noqa: E402

HOSTS = [h.strip() for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h.strip()]
USER = os.environ.get("SMARTWIRE_TEST_USER", "")
PASSWORD = os.environ.get("SMARTWIRE_TEST_PASSWORD", "")
DB = os.environ.get("SMARTWIRE_TEST_DB", "")
PORT = int(os.environ.get("SMARTWIRE_TEST_PORT", "5480"))
if not (HOSTS and USER and PASSWORD and DB):
    print("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB")
    sys.exit(2)
TABLE = "SW_PYIDA_VIEWLEAK"
KEEP = "SW_PYIDA_VIEWLEAK_KEEP"
PREFIX = "TEMP_VIEW_%s_" % TABLE
failed = 0


def check(name, got, want):
    global failed
    ok = got == want
    failed += not ok
    print("PASS %s" % name if ok else "FAIL %s: got %r want %r" % (name, got, want))


class _ReadFailed(Exception):
    pass


def _raise():
    raise _ReadFailed()


def _scalar(chk, query):
    cur = chk.cursor()
    try:
        cur.execute(query)
        return cur.fetchall()[0][0]
    finally:
        cur.close()


def _views(chk):
    cur = chk.cursor()
    try:
        cur.execute("SELECT VIEWNAME FROM _V_VIEW WHERE VIEWNAME LIKE '%s%%'"
                    % PREFIX.replace("_", "\\_"))
        return sorted(str(r[0]).strip() for r in cur.fetchall())
    finally:
        cur.close()


def _projection(db):
    df = IdaDataFrame(db, TABLE)[["ID"]]
    df._reset_attributes(["get_columns"])
    return df


def _failed_get_columns(db):
    """Bug 1: the read fails after _create_view(). Returns the stack."""
    df = _projection(db)
    df._get_columns = _raise
    try:
        df.get_columns
    except _ReadFailed:
        pass
    return list(df.internal_state.viewstack)


def _leftover_view(db):
    """Bug 2: a frame holds a view that it made and did not drop."""
    df = _projection(db)
    view = df.internal_state._create_view()
    assert view and view.startswith(PREFIX), view
    return view


def _connect(host, autocommit):
    return IdaDataBase({"host": host, "port": PORT, "database": DB,
                        "user": USER, "password": PASSWORD}, autocommit=autocommit)


def run(host):
    chk = smartwire.connect(host=host, port=PORT, database=DB, user=USER,
                            password=PASSWORD)
    chk.autocommit = True
    cur = chk.cursor()
    try:
        for view in _views(chk):                    # an earlier failed run
            cur.execute('DROP VIEW "%s"' % view)
        cur.execute("DROP TABLE %s IF EXISTS" % TABLE)
        cur.execute("DROP TABLE %s IF EXISTS" % KEEP)
        cur.execute("CREATE TABLE %s (ID INT)" % TABLE)
        cur.execute("INSERT INTO %s SELECT 1 UNION ALL SELECT 2" % TABLE)

        # Autocommit mode.
        db = _connect(host, True)
        check("autocommit: get_columns error leaves no view on the stack",
              _failed_get_columns(db), [])
        check("autocommit: get_columns error leaves no view in _V_VIEW",
              _views(chk), [])
        made = sorted(_leftover_view(db) for _ in range(2))
        check("autocommit: 2 leftover views before close()", _views(chk), made)
        db.ida_query("CREATE TABLE %s (ID INT)" % KEEP)
        db.close()
        check("autocommit: no view after close()", _views(chk), [])
        check("autocommit: the table made before close() stays",
              int(_scalar(chk, "SELECT COUNT(*) FROM _V_TABLE WHERE TABLENAME = '%s'" % KEEP)), 1)

        # Manual-commit mode.
        mdb = _connect(host, False)
        check("manual: get_columns error leaves no view on the stack",
              _failed_get_columns(mdb), [])
        mdb.commit()
        check("manual: get_columns error leaves no view in _V_VIEW", _views(chk), [])
        committed = _leftover_view(mdb)
        mdb.commit()                                # this view is committed
        _leftover_view(mdb)                         # this view is not
        mdb.ida_query("INSERT INTO %s VALUES (3)" % TABLE)   # not committed
        check("manual: 1 committed leftover view before close()",
              _views(chk), [committed])
        mdb.close()
        check("manual: no view after close()", _views(chk), [])
        check("manual: close() did not commit the uncommitted row",
              int(_scalar(chk, "SELECT COUNT(*) FROM %s" % TABLE)), 2)

        # Manual-commit mode, a server error in the read: it aborts the
        # transaction, so the drop of the cleanup fails too. The caller
        # must see the error of the read, and close() leaves no view.
        mdb = _connect(host, False)
        df = _projection(mdb)
        missing = TABLE + "_NOPE"

        def bad_read():
            mdb.ida_query("SELECT * FROM %s" % missing)
        df._get_columns = bad_read
        try:
            df.get_columns
            got = ""
        except Exception as e:
            got = str(e)
        check("manual: the caller sees the server error of the read",
              (missing in got.upper(), "ABORTED" in got.upper()), (True, False))
        mdb.close()
        check("manual: no view after close() after the server error",
              _views(chk), [])
    finally:
        try:
            for view in _views(chk):
                cur.execute('DROP VIEW "%s"' % view)
            cur.execute("DROP TABLE %s IF EXISTS" % TABLE)
            cur.execute("DROP TABLE %s IF EXISTS" % KEEP)
            print("cleanup: views left %d" % len(_views(chk)))
        except Exception as e:
            print("WARN cleanup: %r" % (e,))
        cur.close()
        chk.close()


for number, host in enumerate(HOSTS, 1):
    print("== host %d of %d" % (number, len(HOSTS)))
    run(host)
print("ALL PASSED" if not failed else "%d FAILED" % failed)
sys.exit(1 if failed else 0)
