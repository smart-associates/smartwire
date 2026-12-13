"""Live: the bulk-load helper and the API items of CATALOG-AND-LOAD.md
(section 7.4 and section 6) on every host.

Section 7.4: load 3 rows that cover every kind into a new table and into an
existing table with VARCHAR and NVARCHAR columns; load a CSV file with a
header; one bad row fails the load with max_errors=0 and is counted with
max_errors=1; the rollback cases. Also: the escape and NULL rule (NULL, '',
backslash, delimiter, CR, LF, the NULL marker text), LATIN9 refusal, the
REAL infinity refusal, a float into NUMERIC, local_data_dir.
Section 6: transaction(), callproc, rownumber, statusmessage, on_connect,
Pool.stats().

Every object is named ICX_LOAD_* and dropped at the end. The loads are
small (NPS 7.2 restarts when a client closes its socket during a running
statement; this test never does that).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (required), SMARTWIRE_TEST_PORT (default 5480).
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import datetime
import os
import shutil
import sys
import tempfile
from decimal import Decimal

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402
from smartwire import catalog, load  # noqa: E402

FAILS = []
PREFIX = "ICX_LOAD_"
TEXTS = [None, "", "\\", "|", "\r", "\n", "\r\n", "\\N", "\\\\N", "NULL",
         "\t", " a ", "x\r\ny", "€Š", "a\\|b"]


def check(label, what, ok, detail=""):
    print("%s %s %-58s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


def _kw():
    return dict(port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
                database=os.environ["SMARTWIRE_TEST_DB"],
                user=os.environ["SMARTWIRE_TEST_USER"],
                password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40,
                timeout=120)


def _conn(host, **kw):
    args = _kw()
    args.update(kw)
    return smartwire.connect(host=host, **args)


def _exists(cur, name):
    cur.execute("SELECT count(*) FROM _v_table WHERE tablename = ?", (name,))
    return cur.fetchone()[0] == 1


def _drop_all(conn):
    cur = conn.cursor()
    # UPPER(): a quoted lower-case name of the name-rule check too.
    cur.execute("SELECT tablename FROM _v_table WHERE UPPER(tablename) LIKE "
                "'ICX\\_LOAD\\_%'")
    for (name,) in cur.fetchall():
        cur.execute('DROP TABLE "%s"' % name.replace('"', '""'))
    cur.execute("SELECT procedure FROM _v_procedure WHERE procedure LIKE "
                "'ICX\\_LOAD\\_%'")
    for (name,) in cur.fetchall():
        cur.execute('DROP PROCEDURE "%s"(INTEGER, VARCHAR(20))' % name)


def _rows(cur, table, order="1"):
    cur.execute('SELECT * FROM "%s" ORDER BY %s' % (table, order))
    return [tuple(r) for r in cur.fetchall()]


def _types(conn, table):
    return [(r["attname"], r["format_type"])
            for r in catalog.columns(conn, table, schema="ADMIN")]


def _raises(exc_class, fn, *args, **kw):
    try:
        fn(*args, **kw)
    except exc_class as exc:
        return exc
    except Exception as exc:  # the wrong class is a failure, with its text
        return AssertionError("%s: %s" % (type(exc).__name__, exc))
    return AssertionError("no error")


def run_load(label, host):
    conn = _conn(host)
    conn.autocommit = True
    cur = conn.cursor()
    _drop_all(conn)
    try:
        # 1. A new table from 3 rows that cover every kind.
        rows = [
            (1, 1.5, Decimal("12.345"), True, datetime.date(2024, 1, 2),
             datetime.datetime(2024, 1, 2, 3, 4, 5, 6), datetime.time(3, 4, 5, 500000),
             "a|b\\N\n€", b"\x01|\\\n\xff"),
            (-9000000000, 1e-07, Decimal("-0.5"), False, datetime.date(1, 1, 1),
             datetime.datetime(1999, 12, 31, 23, 59, 59), datetime.time(0, 0),
             "你好", b""),
            (None,) * 9,
        ]
        names = ["I", "F", "D", "B", "DT", "TS", "TM", "T", "BY"]
        res = load.load_rows(conn, "ICX_LOAD_NEW", rows, columns=names)
        check(label, "new table: 3 sent, 3 inserted, created",
              (res.sent, res.inserted, res.rejected, res.created) == (3, 3, 0, True),
              repr(res))
        types = _types(conn, "ICX_LOAD_NEW")
        check(label, "new table: types from the type rules",
              [t for _n, t in types] == [
                  "BIGINT", "DOUBLE PRECISION", "NUMERIC(5,3)", "BOOLEAN", "DATE",
                  "TIMESTAMP", "TIME", "NATIONAL CHARACTER VARYING(7)",
                  "BINARY VARYING(5)"], types)
        got = _rows(cur, "ICX_LOAD_NEW", "I")
        want = sorted(rows[:2], key=lambda r: r[0]) + [rows[2]]
        got_sorted = sorted([r for r in got if r[0] is not None]) + \
            [r for r in got if r[0] is None]
        check(label, "new table: every value reads back equal",
              got_sorted == [tuple(w) for w in want], got_sorted)

        # 2. An existing table with VARCHAR and NVARCHAR: the escape and
        #    NULL rule, LATIN9 and UTF-8 in one file.
        cur.execute('CREATE TABLE "ICX_LOAD_TXT" (ID INT, V VARCHAR(20), '
                    'NV NVARCHAR(20)) DISTRIBUTE ON RANDOM')
        res = load.load_rows(conn, "ICX_LOAD_TXT",
                             [(k, t, t) for k, t in enumerate(TEXTS)])
        check(label, "existing table: inserted = rows, not created",
              (res.inserted, res.created) == (len(TEXTS), False), repr(res))
        got = _rows(cur, "ICX_LOAD_TXT", "ID")
        bad = [(k, t, g[1:]) for k, (t, g) in enumerate(zip(TEXTS, got))
               if g[1:] != (t, t)]
        check(label, "escape rule: NULL '' \\ | CR LF \\N NULL TAB euro equal",
              not bad and len(got) == len(TEXTS), bad)
        exc = _raises(smartwire.DataError, load.load_rows, conn, "ICX_LOAD_TXT",
                      [(99, "你", "x")])
        check(label, "LATIN9 refusal names row and column, nothing loaded",
              "row 1" in str(exc) and "column V" in str(exc)
              and len(_rows(cur, "ICX_LOAD_TXT")) == len(TEXTS), str(exc)[:120])
        res = load.load_rows(conn, "ICX_LOAD_TXT", [(100, None, "你\U0001F600")])
        cur.execute('SELECT NV FROM "ICX_LOAD_TXT" WHERE ID = 100')
        check(label, "NVARCHAR: CJK and an emoji round-trip",
              cur.fetchone()[0] == "你\U0001F600")

        # 3. A CSV file with a header, into a new table.
        tmp = tempfile.mkdtemp()
        try:
            path = os.path.join(tmp, "in.csv")
            with open(path, "w", encoding="utf-8", newline="") as f:
                f.write('ID,CODE,AMOUNT,NOTE,WHEN\r\n'
                        '1,00123,1.50,"a, ""q""\nline",2024-01-02 03:04:05\r\n'
                        '2,77,-12.5,,2024-02-29 00:00:00.25\r\n'
                        '3,78,0.25,"",2024-03-01 10:00:00\r\n')
            res = load.load_csv(conn, "ICX_LOAD_CSV", path)
            check(label, "CSV: 3 rows, created", (res.inserted, res.created) == (3, True),
                  repr(res))
            types = [t for _n, t in _types(conn, "ICX_LOAD_CSV")]
            check(label, "CSV: types from every row",
                  types == ["BIGINT", "NATIONAL CHARACTER VARYING(5)", "NUMERIC(4,2)",
                            "NATIONAL CHARACTER VARYING(11)", "TIMESTAMP"], types)
            got = _rows(cur, "ICX_LOAD_CSV", "ID")
            check(label, "CSV: values, NULL and '' read back",
                  got[0][:4] == (1, "00123", Decimal("1.50"), 'a, "q"\nline')
                  and got[1][3] is None and got[2][3] == ""
                  and got[1][4] == datetime.datetime(2024, 2, 29, 0, 0, 0, 250000), got)
        finally:
            shutil.rmtree(tmp)

        # 4. One bad row: max_errors=0 fails, max_errors=1 counts it.
        cur.execute('CREATE TABLE "ICX_LOAD_ERR" (I INT, T VARCHAR(1)) '
                    'DISTRIBUTE ON RANDOM')
        three = [(1, "a"), (2, "toolong"), (3, "c")]
        exc = _raises(load.BadRowsError, load.load_rows, conn, "ICX_LOAD_ERR", three)
        check(label, "max_errors=0: one bad row fails the load",
              isinstance(exc, load.BadRowsError) and exc.bad_rows
              and exc.bad_rows[0]["row"] == 2 and exc.bad_rows[0]["column"] == "T"
              and _rows(cur, "ICX_LOAD_ERR") == [], str(exc)[:160])
        res = load.load_rows(conn, "ICX_LOAD_ERR", three, max_errors=1)
        check(label, "max_errors=1: inserted 2, rejected 1, row 2 named",
              (res.inserted, res.rejected) == (2, 1)
              and [(b["row"], b["column"]) for b in res.bad_rows] == [(2, "T")]
              and _rows(cur, "ICX_LOAD_ERR") == [(1, "a"), (3, "c")], repr(res))
        exc = _raises(load.BadRowsError, load.load_rows, conn, "ICX_LOAD_ERR",
                      [(4, "a"), (5, "b"), (6, "toolong"), (7, "toolong")],
                      max_errors=1)
        check(label, "max_errors=1 with 2 bad rows: fails, nothing loaded",
              isinstance(exc, load.BadRowsError)
              and len(_rows(cur, "ICX_LOAD_ERR")) == 2, str(exc)[:120])
        cur.execute('CREATE TABLE "ICX_LOAD_F" (F DOUBLE PRECISION, R REAL, '
                    'N NUMERIC(12,9)) DISTRIBUTE ON RANDOM')
        exc = _raises(load.BadRowsError, load.load_rows, conn, "ICX_LOAD_F",
                      [(float("nan"), 1.0, 1)])
        check(label, "NaN in DOUBLE: the server refuses the row",
              isinstance(exc, load.BadRowsError), str(exc)[:120])
        exc = _raises(smartwire.DataError, load.load_rows, conn, "ICX_LOAD_F",
                      [(1.0, float("inf"), 1)])
        check(label, "inf in REAL: refused on the client (NPS would store 0.0)",
              "column R" in str(exc), str(exc)[:120])
        load.load_rows(conn, "ICX_LOAD_F", [(float("inf"), 2.5, 1e-07)])
        check(label, "inf in DOUBLE, 1e-07 into NUMERIC(12,9) (positional)",
              _rows(cur, "ICX_LOAD_F") == [(float("inf"), 2.5, Decimal("0.000000100"))],
              _rows(cur, "ICX_LOAD_F"))

        # 5. The rollback cases.
        exc = _raises(load.BadRowsError, load.load_rows, conn, "ICX_LOAD_RB1",
                      [(1, "a"), (2, "toolong")],
                      columns=[("I", "INTEGER"), ("T", "VARCHAR(1)")])
        check(label, "autocommit: failed load into a new table leaves no table",
              isinstance(exc, load.BadRowsError) and not _exists(cur, "ICX_LOAD_RB1")
              and conn.autocommit, str(exc)[:100])
        conn.autocommit = False
        cur = conn.cursor()
        res = load.load_rows(conn, "ICX_LOAD_RB2", [(1,), (2,)], columns=["I"])
        check(label, "autocommit off: load in the caller's transaction",
              res.inserted == 2 and conn.in_transaction, repr(res))
        conn.rollback()
        check(label, "autocommit off: rollback() removes table and rows",
              not _exists(cur, "ICX_LOAD_RB2"))
        conn.rollback()
        exc = _raises(load.BadRowsError, load.load_rows, conn, "ICX_LOAD_RB3",
                      [(1, "toolong")],
                      columns=[("I", "INTEGER"), ("T", "VARCHAR(1)")])
        failed = conn._tx_failed
        conn.rollback()
        check(label, "autocommit off: failed load, rollback(), no table",
              isinstance(exc, load.BadRowsError) and failed
              and not _exists(cur, "ICX_LOAD_RB3"), str(exc)[:100])
        conn.rollback()
        res = load.load_rows(conn, "ICX_LOAD_RB4", [(1,)], columns=["I"])
        conn.commit()
        check(label, "autocommit off: commit() keeps the table",
              _exists(cur, "ICX_LOAD_RB4") and _rows(cur, "ICX_LOAD_RB4") == [(1,)])
        conn.rollback()
        conn.autocommit = True
        cur = conn.cursor()

        # 6. local_data_dir: the temporary file is inside it and removed.
        root = tempfile.mkdtemp()
        try:
            c2 = _conn(host, local_data_dir=root)
            c2.autocommit = True
            res = load.load_rows(c2, "ICX_LOAD_TXT", [(200, "ld", "ld")])
            check(label, "local_data_dir: the load works, the directory is empty",
                  res.inserted == 1 and os.listdir(root) == [], os.listdir(root))
            c2.close()
        finally:
            shutil.rmtree(root)

        # 7. A temporary table and a view as the target.
        cur.execute('CREATE TEMP TABLE "ICX_LOAD_TMP" (I INT)')
        res = load.load_rows(conn, "ICX_LOAD_TMP", [(1,), (2,)])
        check(label, "a TEMP TABLE loads", res.inserted == 2
              and _rows(cur, "ICX_LOAD_TMP") == [(1,), (2,)], repr(res))
        cur.execute('CREATE VIEW "ICX_LOAD_VIEW" AS SELECT 1 AS I')
        exc = _raises(smartwire.ProgrammingError, load.load_rows, conn,
                      "ICX_LOAD_VIEW", [(1,)])
        check(label, "a view is refused", "not a table" in str(exc), str(exc)[:100])
        cur.execute('DROP VIEW "ICX_LOAD_VIEW"')

        # 8. Review of PR #1110. The owner name rule: a plain name folds to
        # identifier_case, a quoted name keeps its case.
        cur.execute('CREATE TABLE "ICX_LOAD_CASE" (ID INTEGER, NAME '
                    'VARCHAR(10)) DISTRIBUTE ON RANDOM')
        # Section 5.1: the load reads identifier_case through the catalog
        # path, once for each connection.
        check(label, "identifier_case comes from the catalog read",
              catalog.identifier_case(conn) == "UPPERCASE")
        # N6: the login keeps the value it reads, so the catalog and the
        # load send no second query.
        c_fresh = _conn(host)
        try:
            check(label, "the login seeds identifier_case for the catalog",
                  getattr(c_fresh, catalog._CASE_ATTR, None) == "UPPERCASE",
                  repr(getattr(c_fresh, catalog._CASE_ATTR, None)))
        finally:
            c_fresh.close()
        res = load.load_rows(conn, "icx_load_case", [(1, "a")],
                             columns=["id", "name"], schema="admin")
        cur.execute("SELECT tablename FROM _v_table WHERE "
                    "UPPER(tablename) = 'ICX_LOAD_CASE'")
        tables = sorted(r[0] for r in cur.fetchall())
        check(label, "name rule: plain lower-case name loads ICX_LOAD_CASE",
              not res.created and res.inserted == 1
              and _rows(cur, "ICX_LOAD_CASE") == [(1, "a")]
              and tables == ["ICX_LOAD_CASE"],
              "%r %r" % (res, tables))
        # Section 5.1: the same fold as the catalog, per character. NPS
        # stores icx_load_straße as ICX_LOAD_STRAßE (not ICX_LOAD_STRASSE).
        res = load.load_rows(conn, "icx_load_stra\u00dfe", [(1,)],
                             columns=["id"])
        cur.execute("SELECT tablename FROM _v_table WHERE "
                    "tablename LIKE 'ICX\\_LOAD\\_STRA%'")
        tables = sorted(r[0] for r in cur.fetchall())
        check(label, "name rule: plain 'icx_load_stra\u00dfe' loads "
              "ICX_LOAD_STRA\u00dfE (as the catalog folds it)",
              res.created and res.inserted == 1
              and tables == ["ICX_LOAD_STRA\u00dfE"]
              and catalog.fold_name(catalog.document(), "UPPERCASE",
                                    "icx_load_stra\u00dfe") == tables[0],
              "%r %r" % (res, tables))
        res = load.load_rows(conn, '"icx_load_case"', [(2,)], columns=['"id"'])
        cur.execute("SELECT tablename FROM _v_table WHERE "
                    "UPPER(tablename) = 'ICX_LOAD_CASE'")
        tables = sorted(r[0] for r in cur.fetchall())
        check(label, "name rule: a quoted name keeps its case",
              res.created and tables == ["ICX_LOAD_CASE", "icx_load_case"]
              # catalog.columns folds a plain name, so the quoted form
              # reaches the lower-case table.
              and _types(conn, '"icx_load_case"')[0][0] == "id", tables)
        # NPS refuses a double quote in a name, so '"ICX_LOAD_Q""T"' reaches
        # the server as the one name ICX_LOAD_Q"T and the server refuses it.
        exc = _raises(smartwire.DatabaseError, load.load_rows, conn,
                      '"ICX_LOAD_Q""T"', [(3,)], columns=["A"])
        check(label, 'name rule: "" is one quote; NPS refuses it, no table',
              'ICX_LOAD_Q"T' in str(exc) and "invalid" in str(exc)
              and not _exists(cur, 'ICX_LOAD_Q"T'), str(exc)[:90])
        # max_errors=2 with 2 bad rows of 4: 2 inserted, 2 rejected.
        cur.execute('CREATE TABLE "ICX_LOAD_M" (ID INTEGER) DISTRIBUTE ON RANDOM')
        res = load.load_rows(conn, "ICX_LOAD_M", [(1,), ("x",), ("y",), (4,)],
                             max_errors=2)
        check(label, "max_errors=2: 2 of 4 bad rows rejected and named",
              (res.inserted, res.rejected) == (2, 2)
              and [b["row"] for b in res.bad_rows] == [2, 3]
              and _rows(cur, "ICX_LOAD_M") == [(1,), (4,)], repr(res))
        # An empty load that must choose a type refuses.
        exc = _raises(smartwire.ProgrammingError, load.load_rows, conn,
                      "ICX_LOAD_EMPTY", [], columns=["A"])
        check(label, "empty load with no type refuses, no table",
              "column A" in str(exc) and not _exists(cur, "ICX_LOAD_EMPTY"),
              str(exc)[:90])
        # JSON, JSONB and JSONPATH take UTF-8 (NPS 11.2; 7.2 has no JSON).
        if " 7." not in label:
            for typ, val in (("JSON", '{"a":"é€你😀|\\\\"}'),
                             ("JSONB", '{"a": "é€你😀"}'),
                             ("JSONPATH", '$."é€你😀"')):
                t = "ICX_LOAD_" + typ
                cur.execute('CREATE TABLE "%s" (ID INTEGER, J %s) '
                            'DISTRIBUTE ON RANDOM' % (t, typ))
                res = load.load_rows(conn, t, [(1, val)])
                got = _rows(cur, t)
                check(label, "%s: a non-ASCII value round-trips" % typ,
                      res.inserted == 1 and got == [(1, val)], got)
    finally:
        conn.rollback() if not conn.autocommit else None
        conn.autocommit = True
        _drop_all(conn)
        conn.close()


def run_api(label, host):
    conn = _conn(host)
    conn.autocommit = True
    cur = conn.cursor()
    _drop_all(conn)
    try:
        cur.execute('CREATE TABLE "ICX_LOAD_API" (I INT) DISTRIBUTE ON RANDOM')
        check(label, "statusmessage after CREATE TABLE",
              cur.statusmessage == "CREATE TABLE", cur.statusmessage)
        with conn.transaction():
            cur.execute('INSERT INTO "ICX_LOAD_API" VALUES (1)')
            check(label, "statusmessage 'INSERT 0 1'",
                  cur.statusmessage == "INSERT 0 1", cur.statusmessage)
            cur.execute('INSERT INTO "ICX_LOAD_API" SELECT 2 UNION ALL SELECT 3')
        check(label, "transaction(): committed, autocommit back on",
              conn.autocommit and _rows(cur, "ICX_LOAD_API") == [(1,), (2,), (3,)])
        try:
            with conn.transaction():
                cur.execute('INSERT INTO "ICX_LOAD_API" VALUES (4)')
                raise KeyError("x")
        except KeyError:
            pass
        check(label, "transaction(): an exception rolls back",
              _rows(cur, "ICX_LOAD_API") == [(1,), (2,), (3,)])
        exc = _raises(smartwire.ProgrammingError, _nested, conn)
        check(label, "transaction(): nested call raises", "nested" in str(exc),
              str(exc)[:80])
        cur.execute('SELECT I FROM "ICX_LOAD_API" ORDER BY I')
        r0 = cur.rownumber
        cur.fetchone()
        r1 = cur.rownumber
        cur.fetchall()
        check(label, "rownumber 0, 1, 3; statusmessage of the SELECT",
              (r0, r1, cur.rownumber) == (0, 1, 3), (r0, r1, cur.rownumber,
                                                     cur.statusmessage))
        print("info %s SELECT tag: %r" % (label, cur.statusmessage))
        cur.execute("CREATE OR REPLACE PROCEDURE ICX_LOAD_PROC(INTEGER, "
                    "VARCHAR(20)) RETURNS VARCHAR(40) LANGUAGE NZPLSQL AS "
                    "BEGIN_PROC BEGIN RETURN $2 || '-' || $1; END; END_PROC")
        out = cur.callproc("ICX_LOAD_PROC", (7, "a'b"))
        got = cur.fetchall()
        check(label, "callproc: bound values, result row",
              out == (7, "a'b") and [list(r) for r in got] == [["a'b-7"]], got)
        out = cur.callproc("ADMIN.ICX_LOAD_PROC", [8, None])
        check(label, "callproc: schema-qualified, NULL",
              [list(r) for r in cur.fetchall()] == [[None]])
        exc = _raises(smartwire.ProgrammingError, cur.callproc,
                      "ICX_LOAD_PROC(1,'x'); DROP TABLE ICX_LOAD_API", ())
        check(label, "callproc: a name with SQL is refused",
              isinstance(exc, smartwire.ProgrammingError) and _exists(cur, "ICX_LOAD_API"))
    finally:
        _drop_all(conn)
        conn.close()
    seen = []
    c3 = _conn(host, on_connect=lambda c: seen.append(c.cursor().execute(
        "SELECT 1").fetchone()[0]))
    check(label, "on_connect ran before connect() returned", seen == [1], seen)
    c3.close()

    def boom(c):
        raise ValueError("setup")
    exc = _raises(ValueError, _conn, host, on_connect=boom)
    check(label, "on_connect error reaches the caller", "setup" in str(exc))
    kw = _kw()
    pool = smartwire.create_pool(max_size=1, health_check_after=None,
                                 host=host, **kw)
    try:
        lease = pool.acquire()
        _raises(smartwire.PoolTimeoutError, pool.acquire, timeout=0.2)
        s = pool.stats()
        check(label, "Pool.stats(): size 1, in use 1, waits 1, timeouts 1",
              (s["size"], s["idle"], s["in_use"], s["waits"], s["timeouts"])
              == (1, 0, 1, 1, 1), s)
        lease.close()
        check(label, "Pool.stats(): idle 1 after the return",
              pool.stats()["idle"] == 1, pool.stats())
        # Review of PR #1110 (N3): the block of a lease gives the lease.
        lease = pool.acquire()
        with lease.transaction() as tconn:
            same = tconn is lease
            tcur = tconn.cursor()
            tcur.execute("SELECT 1")
        lease.close()
        exc = _raises(smartwire.InterfaceError, tcur.execute, "SELECT 1")
        check(label, "pooled transaction() gives the lease", same and
              exc is not None)
    finally:
        pool.close()
    # Review of PR #1110 (N6): NPS nests block comments; so does the driver.
    c4 = _conn(host)
    try:
        with c4.transaction():
            cur4 = c4.cursor()
            cur4.execute("SELECT 1 /* a /* nested */ abort */")
            nested = cur4.fetchall()
        check(label, "nested comment: no false ROLLBACK refusal",
              [list(r) for r in nested] == [[1]], nested)
    finally:
        c4.close()


def _nested(conn):
    with conn.transaction():
        with conn.transaction():
            pass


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
        run_api(label, host)
        run_load(label, host)
    print("%d checks failed" % len(FAILS) if FAILS else "all checks passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
