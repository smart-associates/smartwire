"""Live: names, render hardening, transaction() and on_connect (batch B1, PR #1112).

On each host of SMARTWIRE_TEST_HOSTS (comma list), in the database
SMARTWIRE_TEST_DB with SMARTWIRE_TEST_USER / SMARTWIRE_TEST_PASSWORD:

  1. names: export_ddl(conn, "<plain lower-case schema>") finds the upper-case
     schema, the quoted lower-case form finds nothing, a plain lower-case
     table name with the sharp s finds the upper-case table (ICX_..._STRASSE
     as NPS stores it), a quoted mixed-case name keeps its case;
  2. render hardening: the real rendering code refuses a view definition with a
     second statement, a trailing '--' comment or an unterminated literal or
     block comment (the text of the view row is edited after the read: NPS
     never stores such text), and keeps a ';' inside a nested comment;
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
VIEW_OK = P + "V"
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
        await quiet(conn, "DROP VIEW %s" % VIEW_OK)
        await conn.query("CREATE TABLE %s (ID INTEGER, NOTE VARCHAR(20)) DISTRIBUTE ON RANDOM" % T_TX)
        await conn.query('CREATE TABLE "%s" ("lower_c" INTEGER) DISTRIBUTE ON RANDOM' % T_MIX)
        await conn.query('CREATE TABLE "%s" (ID INTEGER) DISTRIBUTE ON RANDOM' % T_SS)
        await conn.query("CREATE VIEW %s AS SELECT 1 AS X" % VIEW_OK)
        await conn.query("CREATE OR REPLACE PROCEDURE %s(INTEGER) RETURNS INTEGER EXECUTE AS CALLER LANGUAGE NZPLSQL AS\n"
                         "BEGIN_PROC\nDECLARE\n  n ALIAS FOR $1;\nBEGIN\n  RETURN n + 1;\nEND;\nEND_PROC" % PROC)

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
        # The default schema is shared with other tests, and the user may not create a
        # schema: export only the procedures, and read again when another test drops
        # an object between the list and its DDL (the driver rightly raises then).
        for attempt in range(4):
            try:
                ex = await catalog.export_ddl(conn, low_schema, objects=["procedure"])
                break
            except catalog.ObjectNotFoundError as e:
                print("note: an object vanished during the export, read again:", str(e)[:90])
        check("export_ddl(plain lower-case schema) exports the upper-case schema",
              any(PROC in s_ for s_ in ex), len(ex))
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

        # 2. render hardening. NPS removes comments from the stored text of a view
        # and cuts a procedure body at its first END_PROC (checked live), so a
        # real object never holds hostile text. The test therefore edits the
        # view row that the appliance gave and renders it through the real
        # rendering code: the driver must refuse it.
        ok = await catalog.ddl(conn, "view", VIEW_OK.lower(), low_schema)
        check("a plain view renders", "SELECT 1" in ok.upper(), ok[:80])
        doc, version = catalog.document(), await catalog.server_version(conn)
        view_params = {"schema": schema, "view": VIEW_OK}

        async def hostile(definition):
            async def fetch(key, query_params):
                rows = await catalog._fetch(conn, doc, key, version, query_params)
                if key == "view":
                    rows = [dict(r, definition=definition) for r in rows]
                return rows
            return await catalog._render(doc, "view", version, view_params, fetch)
        for what, text, part in (("a second statement", "SELECT 1 AS X; DROP TABLE T", "';' outside a literal"),
                                 ("a trailing -- comment", "SELECT 1 AS X -- tail", "'--' comment"),
                                 ("an unterminated literal", "SELECT 'abc", "not complete SQL text"),
                                 ("an unterminated block comment", "SELECT 1 AS X /* a /* b */", "not complete SQL text")):
            try:
                await hostile(text)
                check("render refuses " + what, False)
            except catalog.CatalogError as e:
                check("render refuses " + what, part in str(e), e)
        got = await hostile("SELECT 1 AS X /* a /* nested */ ; */ FROM T;")
        check("render keeps a ';' inside a nested comment (NPS nests)", "nested" in got[0], got)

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

        # Nested block comments: NPS runs the text, and the driver sends it as one statement.
        async with conn.transaction():
            r = await conn.query("SELECT 1 /* a /* nested */ abort */")
            check("a nested comment with the word abort runs inside transaction()", r.rows == [[1]], r.rows)
        r = await conn.query_params("SELECT ? /* a /* ? */ ? */ , ?", [5, 6])
        check("query_params(): a '?' inside a nested comment is no placeholder", r.rows == [[5, 6]], r.rows)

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
        await quiet(conn, "DROP VIEW %s" % VIEW_OK)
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
