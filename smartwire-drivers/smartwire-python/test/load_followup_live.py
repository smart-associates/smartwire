"""Live: the follow-up rules of the bulk load (review of the Rust port
#1118) and the comment rule of the SET DATESTYLE guard, on every host.

1. SET DATESTYLE with a comment between SET and DATESTYLE is refused, and
   the session still gives DATE values. The server itself accepts these
   texts (checked on a separate connection with the guard switched off),
   so the guard is necessary.
2. A plain dotted table name is refused with no statement sent; a quoted
   "ICX_PYFU_A.B" table loads.
3. One bad row with max_errors=1 and a second server error (NULL into a
   NOT NULL column) gives the server's own error with the bad row
   attached; one bad row with max_errors=0 gives BadRowsError.
4. Windows paths: the INSERT of the load has no \\\\?\\ prefix in its
   paths. Set SMARTWIRE_TEST_LOCAL_DATA_DIR to a \\\\?\\C:\\... folder on
   Windows: the load then works under a prefixed directory.
5. Review of PR #1126: SET "DATESTYLE" and SET "datestyle" are refused
   (the server accepts both); blanks around a plain name are not part of
   it (NAME TRIM); the message of BadRowsError, a value refusal and the
   WARNING of a left-out row hold no field value (EXCEPTION and LOG
   PRIVACY).

Every object is named ICX_PYFU_* and dropped at the end. The loads are
tiny (NPS 7.2 restarts when a client closes its socket during a running
statement; this test never does that).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (required), SMARTWIRE_TEST_PORT (default 5480),
SMARTWIRE_TEST_LOCAL_DATA_DIR (optional).
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import datetime
import logging
import os
import shutil
import sys
import tempfile
from unittest import mock

if not os.environ.get("SMARTWIRE_TEST_USE_INSTALLED"):
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                    "..", "driver-src"))
import smartwire  # noqa: E402
from smartwire import core, load  # noqa: E402

FAILS = []
PREFIX = "ICX_PYFU_"


def check(label, what, ok, detail=""):
    print("%s %s %-60s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


def _conn(host, **kw):
    args = dict(port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
                database=os.environ["SMARTWIRE_TEST_DB"],
                user=os.environ["SMARTWIRE_TEST_USER"],
                password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40,
                timeout=120)
    root = os.environ.get("SMARTWIRE_TEST_LOCAL_DATA_DIR")
    if root:
        args["local_data_dir"] = root
    args.update(kw)
    return smartwire.connect(host=host, **args)


def _drop_all(conn):
    cur = conn.cursor()
    cur.execute("SELECT tablename FROM _v_table WHERE UPPER(tablename) LIKE "
                "'ICX\\_PYFU\\_%'")
    for (name,) in cur.fetchall():
        cur.execute('DROP TABLE "%s"' % name.replace('"', '""'))
    cur.close()


def _left(conn):
    cur = conn.cursor()
    cur.execute("SELECT tablename FROM _v_table WHERE UPPER(tablename) LIKE "
                "'ICX\\_PYFU\\_%'")
    names = [r[0] for r in cur.fetchall()]
    cur.close()
    return names


def _raises(exc_class, fn, *args, **kw):
    try:
        fn(*args, **kw)
    except exc_class as exc:
        return exc
    except Exception as exc:  # the wrong class is a failure, with its text
        return AssertionError("%s: %s" % (type(exc).__name__, exc))
    return AssertionError("no error")


class _ListHandler(logging.Handler):
    def __init__(self, out):
        logging.Handler.__init__(self, logging.DEBUG)
        self.out = out

    def emit(self, record):
        self.out.append((record.levelno, record.getMessage()))


class _Recorder(object):
    """Records the SQL text of every Cursor.execute."""

    def __init__(self):
        self.sql = []
        self._orig = core.Cursor.execute
        rec = self

        def execute(cur, operation, *a, **kw):
            rec.sql.append(operation)
            return rec._orig(cur, operation, *a, **kw)
        self._patch = mock.patch.object(core.Cursor, "execute", execute)

    def __enter__(self):
        self._patch.start()
        return self

    def __exit__(self, *exc):
        self._patch.stop()


def _insert_paths_ok(label, sqls):
    inserts = [s for s in sqls if isinstance(s, str) and "EXTERNAL '" in s]
    ok = bool(inserts) and all("\\\\?\\" not in s for s in inserts)
    path = inserts[-1].split("EXTERNAL '", 1)[1].split("'", 1)[0] \
        if inserts else None
    check(label, "load INSERT: no \\\\?\\ prefix in the SQL paths", ok, path)


def run_datestyle(label, host):
    conn = _conn(host)
    try:
        cur = conn.cursor()
        for sql in ("SET /* c */ DATESTYLE = 'SQL'",
                    "SET --c\rDATESTYLE = 'SQL'",
                    "SET --c\nDATESTYLE TO 'SQL'",
                    'SET "DATESTYLE" TO \'SQL\'',
                    'SET "datestyle" TO \'SQL\''):
            exc = _raises(smartwire.NotSupportedError, cur.execute, sql)
            check(label, "refused: %r" % sql,
                  isinstance(exc, smartwire.NotSupportedError), exc)
        cur.execute("SELECT DATE '2024-01-02'")
        got = cur.fetchone()[0]
        check(label, "the session still gives DATE values",
              got == datetime.date(2024, 1, 2), repr(got))
    finally:
        conn.close()
    # The server accepts the commented and the quoted forms: without the
    # guard the session DateStyle changes. A separate connection for each,
    # closed at once.
    for sql in ("SET /* c */ DATESTYLE TO 'GERMAN'",
                'SET "datestyle" TO \'GERMAN\''):
        probe = _conn(host)
        try:
            cur = probe.cursor()
            with mock.patch.object(core, "_sets_datestyle",
                                   lambda _s: False):
                cur.execute(sql)
            try:
                cur.execute("SELECT DATE '2024-01-02'")
                got = cur.fetchone()[0]
            except Exception as exc:  # a decode error shows the change too
                got = "%s: %s" % (type(exc).__name__, exc)
            check(label, "server: %r changes the session" % sql,
                  got != datetime.date(2024, 1, 2), repr(got))
        finally:
            probe.close()


def run_load(label, host):
    conn = _conn(host)
    conn.autocommit = True
    cur = conn.cursor()
    _drop_all(conn)
    try:
        # 2. A plain dotted name: refused, no statement sent.
        with _Recorder() as rec:
            exc = _raises(smartwire.ProgrammingError, load.load_rows, conn,
                          "icx_pyfu.dot", [(1,)], columns=["id"])
        check(label, "plain dotted name: ProgrammingError",
              isinstance(exc, smartwire.ProgrammingError), exc)
        check(label, "plain dotted name: no statement sent", rec.sql == [],
              rec.sql)
        # 2a. A plain dotted column name: refused, no statement sent; the
        #     quoted column loads.
        with _Recorder() as rec:
            exc = _raises(smartwire.ProgrammingError, load.load_rows, conn,
                          "ICX_PYFU_Q", [(1, 2)], columns=["id", "price.usd"])
        check(label, "plain dotted column: refused, no statement sent",
              isinstance(exc, smartwire.ProgrammingError) and rec.sql == [],
              (exc, rec.sql))
        res = load.load_rows(conn, "ICX_PYFU_Q", [(1, 2)],
                             columns=["id", '"price.usd"'])
        cur.execute('SELECT ID, "price.usd" FROM ICX_PYFU_Q')
        got = [tuple(r) for r in cur.fetchall()]
        check(label, 'quoted column "price.usd" loads', got == [(1, 2)],
              got)
        # 2b. A quoted dotted name is one name and loads.
        with _Recorder() as rec:
            res = load.load_rows(conn, '"ICX_PYFU_A.B"', [(1, "a"), (2, "b")],
                                 columns=["ID", "V"])
        check(label, 'quoted "ICX_PYFU_A.B": created, 2 inserted',
              (res.created, res.inserted, res.table) ==
              (True, 2, '"ADMIN"."ICX_PYFU_A.B"'), repr(res))
        _insert_paths_ok(label, rec.sql)
        cur.execute('SELECT ID, V FROM "ICX_PYFU_A.B" ORDER BY ID')
        got = [tuple(r) for r in cur.fetchall()]
        check(label, 'quoted "ICX_PYFU_A.B": rows read back',
              got == [(1, "a"), (2, "b")], got)
        # load_csv under the same rules (and the Windows path check).
        work = tempfile.mkdtemp(prefix="icx-pyfu-")
        try:
            path = os.path.join(work, "in.csv")
            with open(path, "w", encoding="utf-8", newline="") as f:
                f.write("id,v\r\n3,c\r\n4,\"d\"\r\n")
            with _Recorder() as rec:
                res = load.load_csv(conn, '"ICX_PYFU_A.B"', path)
            check(label, "load_csv into the quoted dotted table: 2 inserted",
                  (res.created, res.inserted) == (False, 2), repr(res))
            _insert_paths_ok(label, rec.sql)
        finally:
            shutil.rmtree(work)

        # 3. The error code. NOT NULL column N; row 2 is a bad INTEGER
        #    (logged), row 3 is NULL in N (a statement error of the INSERT).
        cur.execute('CREATE TABLE "ICX_PYFU_E" (ID INTEGER, N INTEGER NOT '
                    'NULL) DISTRIBUTE ON RANDOM')
        rows = [(1, 1), ("x", 2), (3, None)]
        exc = _raises(smartwire.DatabaseError, load.load_rows, conn,
                      "ICX_PYFU_E", rows, max_errors=1)
        ok = isinstance(exc, smartwire.DatabaseError) and \
            not isinstance(exc, load.BadRowsError)
        check(label, "1 bad row, max_errors=1, NOT NULL error: server error",
              ok, "%s %s sqlstate=%s" % (type(exc).__name__, exc,
                                         getattr(exc, "sqlstate", None)))
        check(label, "the server error carries the logged bad row",
              [b["row"] for b in getattr(exc, "bad_rows", [])] == [2],
              getattr(exc, "bad_rows", None))
        exc = _raises(load.BadRowsError, load.load_rows, conn, "ICX_PYFU_E",
                      [(1, 1), ("x", 2), (3, 3)], max_errors=0)
        check(label, "1 bad row, max_errors=0: BadRowsError",
              isinstance(exc, load.BadRowsError) and
              [b["row"] for b in exc.bad_rows] == [2], exc)
        # 5. EXCEPTION and LOG PRIVACY: the field content goes to bad_rows
        #    only, never to the message or to a WARNING line.
        secret = "secretvalue"
        exc = _raises(load.BadRowsError, load.load_rows, conn, "ICX_PYFU_E",
                      [(1, 1), (secret, 2)], max_errors=0)
        reason = (getattr(exc, "bad_rows", None) or [{}])[0].get("reason", "")
        check(label, "BadRowsError message holds no field value",
              isinstance(exc, load.BadRowsError) and secret not in str(exc)
              and "row 2 (column ID," in str(exc), str(exc))
        check(label, "the server reason stays in bad_rows", bool(reason),
              "reason quotes the field: %s" % (secret in reason))
        warned = []
        handler = _ListHandler(warned)
        level = conn.log.level
        conn.log.addHandler(handler)
        conn.log.setLevel(10)
        try:
            res = load.load_rows(conn, "ICX_PYFU_E", [(1, 1), (secret, 2)],
                                 max_errors=1)
        finally:
            conn.log.removeHandler(handler)
            conn.log.setLevel(level)
        shown = [t for lv, t in warned if lv >= 20]
        check(label, "max_errors=1: 1 inserted, the WARNING has no value",
              res.inserted == 1 and res.rejected == 1 and shown and
              not any(secret in t for t in shown), shown)
        cur.execute('DELETE FROM "ICX_PYFU_E"')
        exc = _raises(smartwire.DataError, load.load_rows, conn,
                      "ICX_PYFU_Q", [(1, "secret\u0141")],
                      columns=["id", '"price.usd"'])
        check(label, "a value refusal names no value",
              isinstance(exc, smartwire.DataError) and "secret" not in
              str(exc) and "U+0141" in str(exc), str(exc))
        cur.execute('SELECT count(*) FROM "ICX_PYFU_E"')
        n = cur.fetchone()[0]
        check(label, "the failed loads left no row", n == 0, n)
        # 5. NAME TRIM: blanks around a plain name go, as in SQL.
        res = load.load_rows(conn, " icx_pyfu_t ", [(1, "a")],
                             columns=["id ", " name"])
        check(label, "NAME TRIM: ' icx_pyfu_t ' creates ICX_PYFU_T",
              (res.created, res.table) == (True, '"ADMIN"."ICX_PYFU_T"'),
              repr(res))
        work = tempfile.mkdtemp(prefix="icx-pyfu-")
        try:
            path = os.path.join(work, "trim.csv")
            with open(path, "w", encoding="utf-8", newline="") as f:
                f.write("id, name\n2,b\n")
            res = load.load_csv(conn, "icx_pyfu_t", path)
            check(label, "NAME TRIM: CSV header 'id, name' loads ID, NAME",
                  (res.created, res.inserted) == (False, 1), repr(res))
        finally:
            shutil.rmtree(work)
        cur.execute("SELECT ID, NAME FROM ICX_PYFU_T ORDER BY ID")
        got = [tuple(r) for r in cur.fetchall()]
        check(label, "NAME TRIM: rows read back", got == [(1, "a"), (2, "b")],
              got)
        cur.execute("SELECT 1")
        check(label, "the connection still works", cur.fetchone()[0] == 1)
    finally:
        _drop_all(conn)
        left = _left(conn)
        check(label, "no ICX_PYFU_* object is left", left == [], left)
        conn.close()


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for n, host in enumerate(hosts, 1):
        c = _conn(host)
        cur = c.cursor()
        cur.execute("SELECT version()")
        version = cur.fetchone()[0]
        c.close()
        label = "[host%d %s]" % (n, version.split()[1])
        print("== host %d: %s" % (n, version))
        run_datestyle(label, host)
        run_load(label, host)
    print("%d checks failed" % len(FAILS) if FAILS else "all checks passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
