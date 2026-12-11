"""Live: a row decode error inside a transaction (#972).

The table I972_ENC holds '€uro Š ž œ Ÿ' in a VARCHAR. NPS stores LATIN9
bytes, so a connection with char_varchar_encoding='utf8' cannot decode
the value. Before the fix, rollback() after that DataError raised
ConnectionClosedError ("b'E' after ReadyForQuery"), and SQLAlchemy showed
InterfaceError. The checks, each in a transaction (autocommit=False):

1. The SELECT raises DataError, sqlstate 22021; rollback() works; SELECT 1
   works on the same connection.
2. After the DataError the next INSERT and commit() work (the owner rule:
   a client-side read error does not fail the transaction).
3. "SELECT bad; SELECT 1/0": the server error is raised, not 22021; the
   transaction is failed; rollback() works.
4. Streamed reads (fetch_size 2): fetchall() raises DataError 22021;
   commit() works. Unfetched bad rows: cursor.close() raises nothing.
5. The same through SQLAlchemy (smartwire-sqlalchemy): DataError, not
   InterfaceError; the with-block exit (rollback) works.
6. "SELECT bad; INSERT": the error text names the later statement, and
   commit() commits it.
7. A BC DATE in a transaction: DataError 22008; commit() works.

Small queries only (NPS 7.2 restarts when a client closes mid-query). The
tables are dropped at the end.

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (required),
SMARTWIRE_TEST_PORT (default 5480).
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402

TEXT = "€uro Š ž œ Ÿ"   # '€uro Š ž œ Ÿ'
TABLE, TABLE_T = "I972_ENC", "I972_T"
FAILS = []


def check(label, what, ok, detail=""):
    print("%s %s %-46s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


def connect(host, **kw):
    return smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ["SMARTWIRE_TEST_DB"],
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], **kw)


def is_22021(exc):
    return (isinstance(exc, smartwire.DataError)
            and getattr(exc, "sqlstate", None) == "22021")


def attempt(call):
    try:
        return call(), None
    except Exception as exc:  # the check reports the class
        return None, exc


def committed_ids(admin):
    cur = admin.cursor()
    cur.execute("select id from %s order by id" % TABLE_T)
    return [r[0] for r in cur.fetchall()]


def run_raw(label, host, admin):
    # 1. rollback after the DataError keeps the connection.
    u = connect(host, char_varchar_encoding="utf8")
    u.autocommit = False
    try:
        _, exc = attempt(lambda: u.cursor().execute(
            "select v from %s order by id" % TABLE))
        check(label, "1 SELECT raises DataError 22021", is_22021(exc),
              "%s %s" % (type(exc).__name__, getattr(exc, "sqlstate", None)))
        _, exc = attempt(u.rollback)
        check(label, "1 rollback() works", exc is None, repr(exc)[:70])
        cur = u.cursor()
        got, exc = attempt(lambda: (cur.execute("select 1"),
                                    cur.fetchall())[1])
        check(label, "1 SELECT 1 on the same connection",
              exc is None and [list(r) for r in got] == [[1]],
              repr(exc or got)[:70])
    finally:
        u.close()

    # 2. The next statement and commit() after the DataError.
    u = connect(host, char_varchar_encoding="utf8")
    u.autocommit = False
    try:
        u.cursor().execute("insert into %s values (2)" % TABLE_T)
        _, exc = attempt(lambda: u.cursor().execute(
            "select v from %s" % TABLE))
        check(label, "2 SELECT raises DataError 22021", is_22021(exc),
              type(exc).__name__)
        _, exc = attempt(lambda: u.cursor().execute(
            "insert into %s values (3)" % TABLE_T))
        check(label, "2 next INSERT works", exc is None, repr(exc)[:70])
        _, exc = attempt(u.commit)
        check(label, "2 commit() works", exc is None, repr(exc)[:70])
        ids = committed_ids(admin)
        check(label, "2 rows 2 and 3 are committed", ids == [2, 3], ids)
    finally:
        u.close()

    # 3. A server error after the decode error wins.
    u = connect(host, char_varchar_encoding="utf8")
    u.autocommit = False
    try:
        u.cursor().execute("insert into %s values (4)" % TABLE_T)
        _, exc = attempt(lambda: u.cursor().execute(
            "select v from %s; select 1/0" % TABLE))
        check(label, "3 the server error is raised",
              exc is not None and not is_22021(exc),
              "%s %s" % (type(exc).__name__, str(exc)[:50]))
        _, exc = attempt(lambda: u.cursor().execute("select 2"))
        check(label, "3 the transaction is failed (25P02)",
              isinstance(exc, smartwire.TransactionAbortedError),
              type(exc).__name__)
        _, exc = attempt(u.rollback)
        check(label, "3 rollback() works", exc is None, repr(exc)[:70])
        ids = committed_ids(admin)
        check(label, "3 row 4 is rolled back", ids == [2, 3], ids)
    finally:
        u.close()

    # 4. Streamed reads and unfetched rows.
    u = connect(host, char_varchar_encoding="utf8")
    u.autocommit = False
    try:
        cur = u.cursor()
        cur.fetch_size = 2
        cur.execute("select v from %s order by id" % TABLE)
        _, exc = attempt(cur.fetchall)
        check(label, "4 streamed fetchall raises DataError 22021",
              is_22021(exc), type(exc).__name__)
        cur = u.cursor()
        cur.fetch_size = 2
        cur.execute("select v from %s order by id" % TABLE)
        first, exc = attempt(cur.fetchone)
        check(label, "4 first streamed row reads", exc is None,
              repr(exc or first)[:70])
        _, exc = attempt(cur.close)
        check(label, "4 close() with unfetched bad rows: no error",
              exc is None, repr(exc)[:70])
        u.cursor().execute("insert into %s values (5)" % TABLE_T)
        _, exc = attempt(u.commit)
        check(label, "4 commit() works", exc is None, repr(exc)[:70])
        ids = committed_ids(admin)
        check(label, "4 row 5 is committed", ids == [2, 3, 5], ids)
    finally:
        u.close()

    # 6. Review S1: a statement after the failed one ran; the text says so.
    u = connect(host, char_varchar_encoding="utf8")
    u.autocommit = False
    try:
        _, exc = attempt(lambda: u.cursor().execute(
            "select v from %s; insert into %s values (6)" % (TABLE, TABLE_T)))
        check(label, "6 DataError names the later statement",
              is_22021(exc) and "1 later statement(s)" in str(exc)
              and "open transaction" in str(exc), str(exc)[-90:])
        _, exc = attempt(u.commit)
        check(label, "6 commit() works", exc is None, repr(exc)[:70])
        ids = committed_ids(admin)
        check(label, "6 row 6 is committed", ids == [2, 3, 5, 6], ids)
    finally:
        u.close()

    # 7. Review S2 a, N3: a BC DATE in a transaction (22008).
    u = connect(host)
    u.autocommit = False
    try:
        u.cursor().execute("insert into %s values (7)" % TABLE_T)
        _, exc = attempt(lambda: u.cursor().execute(
            "select '0044-03-15 BC'::date as d"))
        check(label, "7 BC DATE raises DataError 22008",
              isinstance(exc, smartwire.DataError)
              and getattr(exc, "sqlstate", None) == "22008",
              "%s %s" % (type(exc).__name__, getattr(exc, "sqlstate", None)))
        _, exc = attempt(u.commit)
        check(label, "7 commit() works", exc is None, repr(exc)[:70])
        ids = committed_ids(admin)
        check(label, "7 row 7 is committed", ids == [2, 3, 5, 6, 7], ids)
    finally:
        u.close()


def run_sqlalchemy(label, host):
    sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-sqlalchemy",
                                    "driver-src"))
    warnings.simplefilter("ignore")
    import sqlalchemy as sa
    from sqlalchemy.dialects import registry
    from sqlalchemy.engine import URL
    registry.register("smartwire", "smartwire_sqlalchemy.smartwire",
                      "NetezzaDialect_smartwire")
    e = sa.create_engine(URL.create(
        "smartwire", username=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], host=host,
        port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ["SMARTWIRE_TEST_DB"],
        query={"char_varchar_encoding": "utf8"}))
    try:
        seen = None
        after = None
        try:
            with e.connect() as c:
                try:
                    c.exec_driver_sql("select v from %s" % TABLE).fetchall()
                except Exception as exc:
                    seen = exc
                after = c.exec_driver_sql("select 1").scalar()
        except Exception as exc:
            check(label, "5 SQLAlchemy with-block exit (rollback)", False,
                  "%s %s" % (type(exc).__name__, str(exc)[:60]))
        else:
            check(label, "5 SQLAlchemy with-block exit (rollback)", True)
        check(label, "5 SQLAlchemy raises DataError, not InterfaceError",
              isinstance(seen, sa.exc.DataError)
              and is_22021(getattr(seen, "orig", None)),
              type(seen).__name__)
        check(label, "5 SQLAlchemy SELECT 1 after the error", after == 1,
              repr(after))
    finally:
        e.dispose()


def run(label, host):
    admin = connect(host)
    admin.autocommit = True
    cur = admin.cursor()
    try:
        cur.execute("drop table %s if exists" % TABLE)
        cur.execute("drop table %s if exists" % TABLE_T)
        cur.execute("create table %s (id int, v varchar(40))" % TABLE)
        cur.execute("create table %s (id int)" % TABLE_T)
        for i, v in ((1, "r1"), (2, "r2"), (3, "r3"), (4, TEXT), (5, "r5")):
            cur.execute("insert into %s values (?, ?)" % TABLE, (i, v))
        run_raw(label, host, admin)
        run_sqlalchemy(label, host)
    finally:
        cur.execute("drop table %s if exists" % TABLE)
        cur.execute("drop table %s if exists" % TABLE_T)
        admin.close()


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS",
                                       "").split(",") if h]
    if not hosts:
        print("skip: SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for n, host in enumerate(hosts, 1):
        run("host%d" % n, host)
    print("%d check(s) failed" % len(FAILS) if FAILS else "all checks passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
