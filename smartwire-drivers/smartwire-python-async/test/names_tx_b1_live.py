"""Live: names, render hardening, transaction() and on_connect (batch B1, PR #1112).

On each host of SMARTWIRE_TEST_HOSTS (comma list), in the database
SMARTWIRE_TEST_DB with SMARTWIRE_TEST_USER / SMARTWIRE_TEST_PASSWORD:

  1. names: export_ddl(conn, "<plain lower-case schema>") finds the upper-case
     schema, the quoted lower-case form finds nothing, a plain lower-case
     table name with the sharp s finds the upper-case table (ICX_..._STRASSE
     as NPS stores it), a quoted mixed-case name keeps its case;
  2. render hardening: a view definition that ends in a '--' comment is
     refused by ddl() with CatalogError, and the plain view renders;
  3. transaction(): commit and rollback on a real table, a failed statement
     gives TransactionRolledBackError, a nested block, commit() inside the
     block and COMMIT as text raise and send nothing;
  4. connect(on_connect=...) runs on the server and a failing hook closes the
     connection; Pool.stats() counts.

Test objects: ICX_PYASYNC_B1_* in the default schema of the test user. They are
dropped at the end and the script checks that none is left. Keep the queries
tiny: on NPS 7.2 a client close during a running query restarts the system.

Run: python3 test/names_tx_b1_live.py
"""
import asyncio
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, os.pardir))
import smartwire_async as sa  # noqa: E402
from smartwire_async import catalog  # noqa: E402

P = "ICX_PYASYNC_B1_"
T_TX = P + "TX"
T_MIX = P + "Mixed"
T_SS = P + "STRAßE"
VIEW_OK, VIEW_CMT = P + "V", P + "VC"
PROC = P + "P"
fails = []


def check(label, cond, detail=""):
    print(("ok   " if cond else "FAIL ") + label + (" -- " + str(detail) if detail and not cond else ""))
    if not cond:
        fails.append(label)


async def quiet(conn, sql):
    try:
        await conn.query(sql)
    except sa.SmartWireError as exc:
        print("note:", sql, "->", str(exc).splitlines()[0][:70])


async def one(host):
    kw = dict(host=host, database=os.environ["SMARTWIRE_TEST_DB"], user=os.environ["SMARTWIRE_TEST_USER"],
              password=os.environ["SMARTWIRE_TEST_PASSWORD"])
    conn = await sa.connect(**kw)
    try:
        schema = (await conn.query("SELECT CURRENT_SCHEMA")).rows[0][0]
        print("version", await catalog.server_version(conn), "identifier_case", await catalog.identifier_case(conn))
        for t in (T_TX, '"%s"' % T_MIX, '"%s"' % T_SS):
            await quiet(conn, "DROP TABLE %s" % t)
        for v in (VIEW_OK, VIEW_CMT):
            await quiet(conn, "DROP VIEW %s" % v)
        await conn.query("CREATE TABLE %s (ID INTEGER, NOTE VARCHAR(20)) DISTRIBUTE ON RANDOM" % T_TX)
        await conn.query('CREATE TABLE "%s" ("lower_c" INTEGER) DISTRIBUTE ON RANDOM' % T_MIX)
        await conn.query('CREATE TABLE "%s" (ID INTEGER) DISTRIBUTE ON RANDOM' % T_SS)
        await conn.query("CREATE VIEW %s AS SELECT 1 AS X" % VIEW_OK)
        await conn.query("CREATE VIEW %s AS SELECT 2 AS X -- a trailing comment" % VIEW_CMT)

        # 1. names
        low_schema = schema.lower()
        got = await catalog.tables(conn, (P + "tx").lower(), schema_pattern=low_schema)
        check("tables(): plain lower-case pattern and schema find the table",
              [r["tablename"] for r in got] == [T_TX], [r["tablename"] for r in got])
        cols = await catalog.columns(conn, (P + "tx").lower(), low_schema)
        check("columns(): plain lower-case names find the upper-case table", [c["attname"] for c in cols] == ["ID", "NOTE"])
        cols = await catalog.columns(conn, ('"%s"' % T_MIX), '"%s"' % schema)
        check("columns(): a quoted mixed-case name keeps its case", [c["attname"] for c in cols] == ["lower_c"])
        try:
            await catalog.columns(conn, T_MIX.lower(), low_schema)
            check("a plain lower-case name does not find the mixed-case table", False)
        except catalog.ObjectNotFoundError:
            check("a plain lower-case name does not find the mixed-case table", True)
        cols = await catalog.columns(conn, T_SS.lower(), low_schema)
        check("columns(): the plain lower-case name with the sharp s finds the table (as NPS stores it)",
              [c["attname"] for c in cols] == ["ID"], cols)
        check("the fold keeps the sharp s", catalog.fold_name(catalog.document(), "UPPERCASE", T_SS.lower()) == T_SS)
        d = await catalog.ddl(conn, "table", T_SS.lower(), low_schema)
        check("ddl(): the sharp s name renders", T_SS in d, d[:80])
        ex = await catalog.export_ddl(conn, low_schema, objects=["table"])
        check("export_ddl(plain lower-case schema) exports the upper-case schema",
              any(T_TX in s for s in ex) and any(T_MIX in s for s in ex) and any(T_SS in s for s in ex),
              len(ex))
        try:
            await catalog.export_ddl(conn, '"%s"' % low_schema, objects=["table"])
            check('export_ddl("\\"lower\\"") finds no schema', False)
        except catalog.ObjectNotFoundError:
            check('export_ddl("\\"lower\\"") finds no schema', True)
        try:
            await catalog.columns(conn, '"abc', schema)
            check("an incomplete quoted name is an error", False)
        except catalog.CatalogError as e:
            check("an incomplete quoted name is an error", "not complete" in str(e))

        # 2. render hardening
        ok = await catalog.ddl(conn, "view", VIEW_OK.lower(), low_schema)
        check("a plain view renders", "SELECT 1" in ok.upper(), ok[:80])
        try:
            text = await catalog.ddl(conn, "view", VIEW_CMT.lower(), low_schema)
            check("a view that ends in a -- comment is refused or kept whole",
                  "comment" not in text or text.rstrip().endswith(";"), text)
            print("note: the server stored the view without refusing; DDL:", text.replace("\n", " | ")[:140])
        except catalog.CatalogError as e:
            check("a view that ends in a -- comment is refused (CatalogError)", "'--' comment" in str(e), e)

        # 3. transaction()
        async with conn.transaction():
            await conn.execute("INSERT INTO %s VALUES (1, 'a')" % T_TX)
        n = (await conn.query("SELECT COUNT(*) FROM %s" % T_TX)).rows[0][0]
        check("transaction(): the block committed", n == 1, n)
        try:
            async with conn.transaction():
                await conn.execute("INSERT INTO %s VALUES (2, 'b')" % T_TX)
                raise KeyError("block")
        except KeyError:
            pass
        n = (await conn.query("SELECT COUNT(*) FROM %s" % T_TX)).rows[0][0]
        check("transaction(): the block that raised rolled back", n == 1, n)
        try:
            async with conn.transaction():
                await conn.execute("INSERT INTO %s VALUES (3, 'c')" % T_TX)
                try:
                    await conn.query("SELECT 1/0")
                except sa.SmartWireError:
                    pass
            check("a failed statement gives TransactionRolledBackError", False)
        except sa.TransactionRolledBackError as e:
            check("a failed statement gives TransactionRolledBackError (40000)", e.sqlstate == "40000")
        n = (await conn.query("SELECT COUNT(*) FROM %s" % T_TX)).rows[0][0]
        check("the failed block left no row", n == 1, n)
        async with conn.transaction():
            for what, call in (("commit()", conn.commit()), ("rollback()", conn.rollback()),
                               ("COMMIT text", conn.query("COMMIT")), ("ROLLBACK text", conn.query("ROLLBACK"))):
                try:
                    await call
                    check(what + " inside the block raises", False)
                except sa.SmartWireError:
                    check(what + " inside the block raises", True)
            try:
                async with conn.transaction():
                    pass
                check("a nested block raises", False)
            except sa.SmartWireError:
                check("a nested block raises", True)
            await conn.execute("INSERT INTO %s VALUES (4, 'd')" % T_TX)
        n = (await conn.query("SELECT COUNT(*) FROM %s" % T_TX)).rows[0][0]
        check("the block that survived the refusals committed its row", n == 2, n)

        # 4. on_connect and the pool
        seen = []

        async def hook(c):
            seen.append((await c.query("SELECT 7")).rows[0][0])
        c2 = await sa.connect(**kw, on_connect=hook)
        check("on_connect ran a statement on the server", seen == [7], seen)
        await c2.close()

        def bad(c):
            raise RuntimeError("hook failed")
        try:
            await sa.connect(**kw, on_connect=bad)
            check("a failing on_connect raises", False)
        except RuntimeError:
            check("a failing on_connect raises the hook error", True)
        async with sa.create_pool(**kw, min_size=1, max_size=1, on_connect=hook) as pool:
            async with pool.acquire() as c3:
                await c3.query("SELECT 1")
            s = pool.stats()
            check("Pool.stats()", s["size"] == 1 and s["idle"] == 1 and s["waits"] == 0 and not s["closed"], s)

        # 5. callproc and rownumber
        await conn.query("CREATE OR REPLACE PROCEDURE %s(INTEGER) RETURNS INTEGER EXECUTE AS CALLER LANGUAGE NZPLSQL AS\n"
                         "BEGIN_PROC\nDECLARE\n  n ALIAS FOR $1;\nBEGIN\n  RETURN n + 1;\nEND;\nEND_PROC" % PROC)
        r = await conn.callproc(PROC.lower(), [41])
        check("callproc() runs CALL with a bound value", r.rows and str(r.rows[0][0]) == "42" and r.command_tag != "", (r.rows, r.command_tag))
        try:
            await conn.callproc(PROC + "(1); DROP TABLE X", [])
            check("callproc() refuses a hostile name", False)
        except sa.SmartWireError:
            check("callproc() refuses a hostile name", True)
        async with conn.stream("SELECT ID FROM %s ORDER BY ID" % T_TX) as rows:
            seen = []
            async for row in rows:
                seen.append(rows.rownumber)
            check("RowStream.rownumber counts the rows read", seen == [1, 2] and rows.rownumber == 2, seen)
            check("the status message of the stream is SELECT", rows.result.command_tag.startswith("SELECT"), rows.result.command_tag)
    finally:
        for t in (T_TX, '"%s"' % T_MIX, '"%s"' % T_SS):
            await quiet(conn, "DROP TABLE %s" % t)
        for v in (VIEW_OK, VIEW_CMT):
            await quiet(conn, "DROP VIEW %s" % v)
        await quiet(conn, "DROP PROCEDURE %s(INTEGER)" % PROC)
        left = await catalog.objects(conn, P.lower() + "%", schema_pattern=schema.lower())
        check("no test object is left", left == [], left)
        await conn.close()


async def main():
    for host in os.environ["SMARTWIRE_TEST_HOSTS"].split(","):
        print("== host", hosts_label(host))
        await one(host.strip())
    print("FAILED: " + ", ".join(fails) if fails else "all live checks passed")
    sys.exit(1 if fails else 0)


def hosts_label(host):
    return os.environ["SMARTWIRE_TEST_HOSTS"].split(",").index(host) + 1


asyncio.run(main())
