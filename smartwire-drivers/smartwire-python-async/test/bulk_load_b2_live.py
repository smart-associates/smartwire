"""Live: the bulk load of smartwire_async (CATALOG-AND-LOAD.md section 7.4)
and the scanner fixes of batch B2, on every host.

Section 7.4: load 3 rows that cover every kind into a new table and into an
existing table with VARCHAR and NVARCHAR columns; load a CSV file with a
header; one bad row fails the load with max_errors=0 and is counted with
max_errors=1; the rollback cases. Also: the escape and NULL rule (NULL, '',
backslash, delimiter, CR, LF, the NULL marker text), the name rule (a plain
lower-case name with a sharp s loads the upper-case table), local_data_dir,
a view refused. Scanners: a '--' comment ends at CR (two columns), the CR
injection text is refused before the send, and SET /* c */ DATESTYLE is
refused before the send.

Every object is named ICX_PYTHON_ASYNC_B2_* and dropped at the end; the
script checks that none is left. The loads are tiny (NPS 7.2 restarts when a
client closes its socket during a running statement; this test never does).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (required), SMARTWIRE_TEST_PORT (default 5480).
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import asyncio
import datetime
import os
import shutil
import sys
import tempfile
from decimal import Decimal

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402
from smartwire_async import SmartWireError, catalog, load  # noqa: E402

FAILS = []
PREFIX = "ICX_PYTHON_ASYNC_B2_"
TEXTS = [None, "", "\\", "|", "\r", "\n", "\r\n", "\\N", "\\\\N", "NULL",
         "\t", " a ", "x\r\ny", "€Š", "a\\|b"]


def check(label, what, ok, detail=""):
    print("%s %s %-60s %s" % ("ok  " if ok else "FAIL", label, what,
                              "" if ok else repr(detail)[:300]))
    if not ok:
        FAILS.append((label, what))


async def _conn(host, **kw):
    return await sa.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ["SMARTWIRE_TEST_DB"],
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], **kw)


async def _left(conn):
    res = await conn.query(
        "SELECT tablename FROM _v_table WHERE UPPER(tablename) LIKE "
        "'ICX\\_PYTHON\\_ASYNC\\_B2\\_%' UNION ALL SELECT viewname FROM _v_view "
        "WHERE UPPER(viewname) LIKE 'ICX\\_PYTHON\\_ASYNC\\_B2\\_%'")
    return sorted(r[0] for r in res.rows)


async def _drop_all(conn):
    res = await conn.query("SELECT viewname FROM _v_view WHERE UPPER(viewname) "
                           "LIKE 'ICX\\_PYTHON\\_ASYNC\\_B2\\_%'")
    for (name,) in res.rows:
        await conn.query('DROP VIEW "%s"' % name.replace('"', '""'))
    res = await conn.query("SELECT tablename FROM _v_table WHERE UPPER(tablename) "
                           "LIKE 'ICX\\_PYTHON\\_ASYNC\\_B2\\_%'")
    for (name,) in res.rows:
        await conn.query('DROP TABLE "%s"' % name.replace('"', '""'))


async def _exists(conn, name):
    res = await conn.query_params("SELECT count(*) FROM _v_table WHERE tablename = ?",
                                  [name])
    return res.rows[0][0] == 1


async def _rows(conn, table, order="1"):
    res = await conn.query('SELECT * FROM "%s" ORDER BY %s' % (table, order))
    return [tuple(r) for r in res.rows]


async def _types(conn, table):
    return [r["format_type"]
            for r in await catalog.columns(conn, table, schema="ADMIN")]


async def _raises(exc_class, coro):
    try:
        await coro
    except exc_class as exc:
        return exc
    except Exception as exc:  # the wrong class is a failure, with its text
        return AssertionError("%s: %s" % (type(exc).__name__, exc))
    return AssertionError("no error")


async def run_scanners(label, conn):
    res = await conn.query("SELECT 1 AS a --x\r, 2 AS b")
    check(label, "CR ends a '--' comment: two columns", len(res.columns) == 2,
          res.columns)
    res = await conn.query_params("SELECT 1 AS a --x\r, ? AS b", [7])
    check(label, "CR: the ? after the comment is bound", res.rows == [[1, 7]],
          res.rows)
    exc = await _raises(SmartWireError, conn.query_params("SELECT 1 --'\r, '\n ?", ["x"]))
    check(label, "CR injection text refused before the send",
          "unterminated string literal" in str(exc), str(exc))
    for q in ("SET /* c */ DATESTYLE TO 'SQL'", "SET --c\r DATESTYLE TO 'SQL'"):
        exc = await _raises(SmartWireError, conn.query(q))
        check(label, "%r refused before the send" % q, "#488" in str(exc), str(exc))
    res = await conn.query("SHOW DATESTYLE")
    check(label, "the DateStyle stays ISO", "ISO" in " ".join(res.notices).upper(),
          res.notices)


async def run_load(label, host):
    conn = await _conn(host)
    await _drop_all(conn)
    try:
        await run_scanners(label, conn)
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
        res = await load.load_rows(conn, PREFIX + "NEW", rows, columns=names)
        check(label, "new table: 3 sent, 3 inserted, created",
              (res.sent, res.inserted, res.rejected, res.created) == (3, 3, 0, True), res)
        types = await _types(conn, PREFIX + "NEW")
        check(label, "new table: types from the type rules", types == [
            "BIGINT", "DOUBLE PRECISION", "NUMERIC(5,3)", "BOOLEAN", "DATE",
            "TIMESTAMP", "TIME", "NATIONAL CHARACTER VARYING(7)",
            "BINARY VARYING(5)"], types)
        got = await _rows(conn, PREFIX + "NEW", "I")
        got = sorted(r for r in got if r[0] is not None) + [r for r in got if r[0] is None]
        want = sorted(rows[:2], key=lambda r: r[0]) + [rows[2]]
        check(label, "new table: every value reads back equal",
              got == [tuple(w) for w in want], got)

        # 2. An existing table with VARCHAR and NVARCHAR: the escape and
        #    NULL rule, LATIN9 and UTF-8 in one file.
        await conn.query('CREATE TABLE "%sTXT" (ID INT, V VARCHAR(20), '
                         'NV NVARCHAR(20)) DISTRIBUTE ON RANDOM' % PREFIX)
        res = await load.load_rows(conn, PREFIX + "TXT",
                                   [(k, t, t) for k, t in enumerate(TEXTS)])
        check(label, "existing table: inserted = rows, not created",
              (res.inserted, res.created) == (len(TEXTS), False), res)
        got = await _rows(conn, PREFIX + "TXT", "ID")
        bad = [(k, t, g[1:]) for k, (t, g) in enumerate(zip(TEXTS, got))
               if g[1:] != (t, t)]
        check(label, "escape rule: NULL '' \\ | CR LF \\N NULL TAB euro equal",
              not bad and len(got) == len(TEXTS), bad)
        exc = await _raises(load.DataError, load.load_rows(
            conn, PREFIX + "TXT", [(99, "你", "x")]))
        check(label, "LATIN9 refusal names row and column, nothing loaded",
              "row 1" in str(exc) and "column V" in str(exc)
              and len(await _rows(conn, PREFIX + "TXT")) == len(TEXTS), str(exc))

        # 3. A CSV file with a header, into a new table.
        tmp = tempfile.mkdtemp()
        try:
            path = os.path.join(tmp, "in.csv")
            with open(path, "w", encoding="utf-8", newline="") as f:
                f.write('ID,CODE,AMOUNT,NOTE,WHEN\r\n'
                        '1,00123,1.50,"a, ""q""\nline",2024-01-02 03:04:05\r\n'
                        '2,77,-12.5,,2024-02-29 00:00:00.25\r\n'
                        '3,78,0.25,"",2024-03-01 10:00:00\r\n')
            res = await load.load_csv(conn, PREFIX + "CSV", path)
            check(label, "CSV: 3 rows, created", (res.inserted, res.created) == (3, True), res)
            types = await _types(conn, PREFIX + "CSV")
            check(label, "CSV: types from every row",
                  types == ["BIGINT", "NATIONAL CHARACTER VARYING(5)", "NUMERIC(4,2)",
                            "NATIONAL CHARACTER VARYING(11)", "TIMESTAMP"], types)
            got = await _rows(conn, PREFIX + "CSV", "ID")
            check(label, "CSV: values, NULL and '' read back",
                  got[0][:4] == (1, "00123", Decimal("1.50"), 'a, "q"\nline')
                  and got[1][3] is None and got[2][3] == ""
                  and got[1][4] == datetime.datetime(2024, 2, 29, 0, 0, 0, 250000), got)
        finally:
            shutil.rmtree(tmp)

        # 4. One bad row: max_errors=0 fails, max_errors=1 counts it.
        await conn.query('CREATE TABLE "%sERR" (I INT, T VARCHAR(1)) '
                         'DISTRIBUTE ON RANDOM' % PREFIX)
        three = [(1, "a"), (2, "toolong"), (3, "c")]
        exc = await _raises(load.BadRowsError, load.load_rows(conn, PREFIX + "ERR", three))
        check(label, "max_errors=0: one bad row fails the load",
              isinstance(exc, load.BadRowsError) and exc.bad_rows
              and exc.bad_rows[0]["row"] == 2 and exc.bad_rows[0]["column"] == "T"
              and await _rows(conn, PREFIX + "ERR") == [], str(exc))
        res = await load.load_rows(conn, PREFIX + "ERR", three, max_errors=1)
        check(label, "max_errors=1: inserted 2, rejected 1, row 2 named",
              (res.inserted, res.rejected) == (2, 1)
              and [(b["row"], b["column"]) for b in res.bad_rows] == [(2, "T")]
              and await _rows(conn, PREFIX + "ERR") == [(1, "a"), (3, "c")], res)

        # 5. The rollback cases.
        exc = await _raises(load.BadRowsError, load.load_rows(
            conn, PREFIX + "RB1", [(1, "a"), (2, "toolong")],
            columns=[("I", "INTEGER"), ("T", "VARCHAR(1)")]))
        check(label, "own transaction: a failed load into a new table leaves no table",
              isinstance(exc, load.BadRowsError) and not await _exists(conn, PREFIX + "RB1")
              and not conn.in_transaction, str(exc))
        await conn.begin()
        res = await load.load_rows(conn, PREFIX + "RB2", [(1,), (2,)], columns=["I"])
        check(label, "open transaction: the load runs in it, no commit",
              res.inserted == 2 and conn.in_transaction, res)
        await conn.rollback()
        check(label, "open transaction: rollback() removes table and rows",
              not await _exists(conn, PREFIX + "RB2"))
        await conn.begin()
        exc = await _raises(load.BadRowsError, load.load_rows(
            conn, PREFIX + "RB3", [(1, "toolong")],
            columns=[("I", "INTEGER"), ("T", "VARCHAR(1)")]))
        failed = conn.transaction_failed
        await conn.rollback()
        check(label, "open transaction: failed load, rollback(), no table",
              isinstance(exc, load.BadRowsError) and failed
              and not await _exists(conn, PREFIX + "RB3"), str(exc))
        async with conn.transaction():
            await load.load_rows(conn, PREFIX + "RB4", [(1,)], columns=["I"])
        check(label, "conn.transaction(): the end of the block commits",
              await _exists(conn, PREFIX + "RB4")
              and await _rows(conn, PREFIX + "RB4") == [(1,)])

        # 6. local_data_dir: the temporary file is inside it and removed.
        root = tempfile.mkdtemp()
        try:
            c2 = await _conn(host, local_data_dir=root)
            try:
                res = await load.load_rows(c2, PREFIX + "TXT", [(200, "ld", "ld")])
                check(label, "local_data_dir: the load works, the directory is empty",
                      res.inserted == 1 and os.listdir(root) == [], os.listdir(root))
            finally:
                await c2.close()
        finally:
            shutil.rmtree(root)

        # 7. A view is refused.
        await conn.query('CREATE VIEW "%sVIEW" AS SELECT 1 AS I' % PREFIX)
        exc = await _raises(load.ProgrammingError, load.load_rows(
            conn, PREFIX + "VIEW", [(1,)]))
        check(label, "a view is refused", "not a table" in str(exc), str(exc))

        # 8. The name rule: a plain lower-case name with a sharp s loads the
        #    upper-case table that NPS made from it.
        await conn.query('CREATE TABLE "%sSTRAßE" (ID INTEGER, NAME '
                         'VARCHAR(10)) DISTRIBUTE ON RANDOM' % PREFIX)
        res = await load.load_rows(conn, PREFIX.lower() + "straße", [(1, "a")],
                                   columns=["id", "name"], schema="admin")
        left = [t for t in await _left(conn) if "STRA" in t.upper()]
        check(label, "name rule: plain lower-case name with ß loads the "
              "upper-case table", not res.created and res.inserted == 1
              and left == [PREFIX + "STRAßE"]
              and await _rows(conn, PREFIX + "STRAßE") == [(1, "a")], (res, left))
        check(label, "identifier_case read through the catalog",
              await catalog.identifier_case(conn) == "UPPERCASE")
        # An empty load that must choose a type refuses.
        exc = await _raises(load.ProgrammingError, load.load_rows(
            conn, PREFIX + "EMPTY", [], columns=["A"]))
        check(label, "empty load with no type refuses, no table",
              "column A" in str(exc) and not await _exists(conn, PREFIX + "EMPTY"), str(exc))
    finally:
        if conn.in_transaction:
            await conn.rollback()
        await _drop_all(conn)
        left = await _left(conn)
        check(label, "no ICX_PYTHON_ASYNC_B2_ object is left", left == [], left)
        await conn.close()


async def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for n, host in enumerate(hosts, 1):
        c = await _conn(host)
        version = (await c.query("SELECT version()")).rows[0][0]
        await c.close()
        label = "[host%d %s]" % (n, version.split()[1])
        print("== host %d: %s" % (n, version))
        await run_load(label, host)
    print("%d checks failed" % len(FAILS) if FAILS else "all checks passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
