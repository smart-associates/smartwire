"""Live: the catalog API and the DDL reconstruction (issue #1011).

On each host of SMARTWIRE_TEST_HOSTS:
1. Make the test objects (names I1011_*): tables with keys, DISTRIBUTE ON
   and ORGANIZE ON, NOT NULL and DEFAULT, a RANDOM table, quoted names, a
   view, a synonym, a sequence and a procedure.
2. Call each function of smartwire_async.catalog and compare its rows
   with the reference: the same query of catalog-queries.json, built by
   the gate reader packaging/catalog_queries.py and run with the sync
   driver smartwire-python of this repository.
3. Compare catalog.ddl_statements() of each object with the reference
   renderer. Then drop the objects, run the DDL, and compare the catalog
   rows before and after.
4. Error paths: a missing object raises ObjectNotFoundError; a database
   that does not exist raises the server error, never an empty list.
5. Drop every test object.

Environment: SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB. SMARTWIRE_CATALOG_RECORD=<file>
writes the catalog rows of the first host as JSON (the source of
test/catalog_1011_rows.json; the database and owner names are replaced).
Run: python3 test/catalog_1011_live.py
"""
import asyncio
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, os.pardir, os.pardir, os.pardir)
sys.path.insert(0, os.path.join(HERE, os.pardir))
sys.path.insert(0, os.path.join(ROOT, "packaging"))
sys.path.insert(0, os.path.join(ROOT, "smartwire-drivers", "smartwire-python", "driver-src"))
import smartwire_async as sa  # noqa: E402
from smartwire_async import catalog  # noqa: E402
import catalog_queries as cq  # noqa: E402
import smartwire  # noqa: E402

FAILS = []

SETUP = [
    "CREATE TABLE I1011_PARENT (ID INTEGER NOT NULL, CODE VARCHAR(10) NOT NULL,"
    " CONSTRAINT I1011_PARENT_PK PRIMARY KEY (ID), CONSTRAINT I1011_PARENT_UQ UNIQUE (CODE)) DISTRIBUTE ON (ID)",
    "CREATE TABLE I1011_T (ID INTEGER NOT NULL, CUST VARCHAR(20) NOT NULL DEFAULT 'x',"
    " AMT NUMERIC(12,3) DEFAULT 0, CREATED TIMESTAMP DEFAULT NOW(), PID INTEGER,"
    " NOTE NATIONAL CHARACTER VARYING(30), CONSTRAINT I1011_T_PK PRIMARY KEY (ID, CUST),"
    " CONSTRAINT I1011_T_UQ UNIQUE (AMT, CREATED), CONSTRAINT I1011_T_FK FOREIGN KEY (PID)"
    " REFERENCES I1011_PARENT (ID) ON DELETE CASCADE) DISTRIBUTE ON (CUST, ID) ORGANIZE ON (CREATED, AMT)",
    "CREATE TABLE I1011_R (X INTEGER) DISTRIBUTE ON RANDOM",
    'CREATE TABLE "I1011_Mixed" ("select" INTEGER NOT NULL, "Col Q-x" VARCHAR(20) NOT NULL, "lower_c" INTEGER,'
    ' CONSTRAINT "i1011_mixed_fk" FOREIGN KEY ("select", "Col Q-x") REFERENCES I1011_T (ID, CUST))'
    ' DISTRIBUTE ON ("Col Q-x") ORGANIZE ON ("lower_c")',
    "CREATE SYNONYM I1011_S FOR I1011_T",
    "COMMENT ON TABLE I1011_T IS 'issue 1011 table'",
    "COMMENT ON COLUMN I1011_T.CUST IS 'customer''s name'",
    "CREATE VIEW I1011_V AS SELECT ID, CUST FROM I1011_T WHERE AMT > 0",
    "CREATE SEQUENCE I1011_SEQ AS BIGINT START WITH 5 INCREMENT BY 3 MINVALUE 1 MAXVALUE 1000 CYCLE",
    "CREATE OR REPLACE PROCEDURE I1011_P(INTEGER, VARCHAR(20)) RETURNS INTEGER EXECUTE AS CALLER"
    " LANGUAGE NZPLSQL AS\nBEGIN_PROC\nDECLARE\n  n ALIAS FOR $1;\nBEGIN\n  RETURN n + 1;\nEND;\nEND_PROC",
]
# Dependants first.
DROPS = ["DROP SYNONYM I1011_S", "DROP VIEW I1011_V", "DROP PROCEDURE I1011_P(INTEGER, VARCHAR(20))",
         "DROP SEQUENCE I1011_SEQ", 'DROP TABLE "I1011_Mixed"', "DROP TABLE I1011_T",
         "DROP TABLE I1011_PARENT", "DROP TABLE I1011_R"]
TABLES = ["I1011_PARENT", "I1011_R", "I1011_T", "I1011_Mixed"]


def q(name):
    """A name with lower-case letters goes in double quotes: a plain name
    folds to upper case (CATALOG-AND-LOAD.md 5.1)."""
    return name if name == name.upper() else '"%s"' % name
ARGS = "(INTEGER, CHARACTER VARYING(20))"
# A re-create changes these values.
VOLATILE = {"objid", "createdate", "schemaid", "proceduresignature"}


def check(ok, what, detail=""):
    print(f"    {'ok  ' if ok else 'FAIL'} {what} {detail}")
    if not ok:
        FAILS.append(what)


def plain(rows):
    """Rows of the two drivers in one form: the sync driver gives lists."""
    return [{k: v for k, v in r.items()} for r in rows]


class Reference:
    """The gate reader with the sync driver."""

    def __init__(self, host):
        self.conn = smartwire.connect(host=host, port=5480, database=os.environ["SMARTWIRE_TEST_DB"],
                                      user=os.environ["SMARTWIRE_TEST_USER"],
                                      password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40)
        self.conn.autocommit = True
        self.cur = self.conn.cursor()
        self.doc = cq.load(catalog._file_path())
        self.cur.execute("SELECT version()")
        self.version = cq.parse_version(self.cur.fetchall()[0][0])

    def fetch(self, key, params):
        sql, values = cq.build(cq.query(self.doc, key, self.version), params)
        self.cur.execute(sql, tuple(values)) if values else self.cur.execute(sql)
        names = [d[0].lower() for d in self.cur.description]
        return [dict(zip(names, r)) for r in self.cur.fetchall()]

    def ddl(self, kind, params):
        return cq.render_ddl(self.doc, kind, self.version, params, self.fetch)


async def snapshot(conn, db, schema):
    out = {}
    for name in TABLES:
        out["table", name] = await catalog.query(conn, "table", schema=schema, relation=name)
        out["columns", name] = await catalog.columns(conn, q(name), schema)
        out["keys", name] = await catalog.keys(conn, q(name), schema)
        for key in ("distribution_columns", "organize_columns"):
            out[key, name] = await catalog.query(conn, key, schema=schema, relation=name)
    out["view"] = await catalog.query(conn, "view", schema=schema, view="I1011_V")
    out["columns", "I1011_V"] = await catalog.columns(conn, "I1011_V", schema)
    out["synonym"] = await catalog.query(conn, "synonym", schema=schema, synonym="I1011_S")
    out["procedure"] = await catalog.query(conn, "procedure_definition", schema=schema,
                                           procedure="I1011_P", arguments=ARGS)
    out["sequence"] = await catalog.query(conn, "sequence_attributes", database=db, schema=schema,
                                          sequence="I1011_SEQ")

    def strip(v):
        if isinstance(v, dict) and all(isinstance(x, list) for x in v.values()):
            return {k: strip(x) for k, x in v.items()}
        return [{k: x for k, x in row.items() if k not in VOLATILE} for row in v]
    return {k: strip(v) for k, v in out.items()}


async def run_host(n, host):
    print(f"host {n}")
    db = os.environ["SMARTWIRE_TEST_DB"]
    conn = await sa.connect(host=host, database=db, user=os.environ["SMARTWIRE_TEST_USER"],
                            password=os.environ["SMARTWIRE_TEST_PASSWORD"])
    ref = Reference(host)

    async def drop_all():
        for q in DROPS:
            try:
                await conn.execute(q)
            except sa.SmartWireError:
                pass      # the object is not there: nothing to drop
    try:
        await drop_all()
        for q in SETUP:
            await conn.execute(q)
        version = await catalog.server_version(conn)
        check(version == ref.version, f"server_version {'.'.join(map(str, version))}")
        found = await catalog.tables(conn, pattern=catalog.escape_like("I1011_T"))
        check(len(found) == 1 and found[0]["tablename"] == "I1011_T", "tables() with an exact pattern", f"{len(found)} row(s)")
        schema = found[0]["schema"]
        sp = catalog.escape_like(schema)
        recorded = {}

        async def same(what, got, key, params):
            want = ref.fetch(key, params)
            recorded[what] = got
            differ = [(k, g[k], w.get(k)) for g, w in zip(got, want) for k in g if g[k] != w.get(k)]
            check(plain(got) == want and len(got) > 0, f"{what}: equal to the reference",
                  f"{len(got)} row(s) {differ[:3] if differ else ''}")

        await same("databases", await catalog.databases(conn, pattern=db), "databases", {"database_pattern": db})
        await same("schemas", await catalog.schemas(conn, pattern=sp), "schemas", {"schema_pattern": sp})
        await same("schemas_db", await catalog.schemas(conn, pattern=sp, database=db), "schemas",
                   {"schema_pattern": sp, "database": db})
        await same("tables", await catalog.tables(conn, pattern="I1011%", schema_pattern=sp), "tables",
                   {"table_pattern": "I1011%", "schema_pattern": sp})
        await same("tables_db", await catalog.tables(conn, pattern="I1011%", schema_pattern=sp, database=db),
                   "tables", {"table_pattern": "I1011%", "schema_pattern": sp, "database": db})
        await same("views", await catalog.views(conn, pattern="I1011%", schema_pattern=sp), "views",
                   {"view_pattern": "I1011%", "schema_pattern": sp})
        await same("procedures", await catalog.procedures(conn, pattern="I1011%", schema_pattern=sp),
                   "procedures", {"procedure_pattern": "I1011%", "schema_pattern": sp})
        await same("synonyms", await catalog.synonyms(conn, pattern="I1011%", schema_pattern=sp), "synonyms",
                   {"synonym_pattern": "I1011%", "schema_pattern": sp})
        await same("sequences", await catalog.sequences(conn, pattern="I1011%", schema_pattern=sp),
                   "sequences", {"sequence_pattern": "I1011%", "schema_pattern": sp})
        system = await catalog.views(conn, pattern="\\_V\\_TABLE", include_system=True)
        check(len(system) >= 1, "views(include_system=True) lists a built-in view", f"{len(system)} row(s)")
        for name in TABLES:
            p = {"schema": schema, "relation": name}
            await same(f"columns {name}", await catalog.columns(conn, q(name), schema), "columns", p)
            keys = await catalog.keys(conn, q(name), schema)
            want = {k: ref.fetch(k, p) for k in ("primary_key", "unique_keys", "foreign_keys", "referencing_keys")}
            recorded[f"keys {name}"] = keys
            check({k: plain(v) for k, v in keys.items()} == want, f"keys {name}: equal to the reference",
                  str({k: len(v) for k, v in keys.items()}))
            for key in ("table", "distribution_columns", "organize_columns"):
                recorded[f"{key} {name}"] = await catalog.query(conn, key, **p)

        objects = [("table", n, {}, {"relation": n}) for n in TABLES]
        objects += [("view", "I1011_V", {}, {"view": "I1011_V"}),
                    ("synonym", "I1011_S", {}, {"synonym": "I1011_S"}),
                    ("procedure", "I1011_P", {"arguments": ARGS}, {"procedure": "I1011_P", "arguments": ARGS}),
                    ("sequence", "I1011_SEQ", {"database": db}, {"sequence": "I1011_SEQ", "database": db})]
        ddls = []
        for kind, name, more, refp in objects:
            got = await catalog.ddl_statements(conn, kind, q(name), schema, **more)
            want = ref.ddl(kind, dict(refp, schema=schema))
            check(got == want and got, f"ddl {kind} {name}: equal to the reference", f"{len(got)} statement(s)")
            text = await catalog.ddl(conn, kind, q(name), schema, **more)
            check(text == "\n".join(got), f"ddl() {kind} {name} is the joined statements")
            ddls.append((kind, name, got))
        recorded["view"] = await catalog.query(conn, "view", schema=schema, view="I1011_V")
        recorded["columns I1011_V"] = await catalog.columns(conn, "I1011_V", schema)
        recorded["synonym"] = await catalog.query(conn, "synonym", schema=schema, synonym="I1011_S")
        recorded["procedure_definition"] = await catalog.query(conn, "procedure_definition", schema=schema,
                                                               procedure="I1011_P", arguments=ARGS)
        recorded["sequence_attributes"] = await catalog.query(conn, "sequence_attributes", database=db,
                                                              schema=schema, sequence="I1011_SEQ")
        recorded["ddl"] = {f"{k} {nm}": st for k, nm, st in ddls}
        recorded["version"] = list(version)

        # Error paths.
        try:
            await catalog.columns(conn, "I1011_NO_SUCH", schema)
            check(False, "columns() of a missing table raises")
        except catalog.ObjectNotFoundError:
            check(True, "columns() of a missing table raises ObjectNotFoundError")
        try:
            await catalog.keys(conn, "I1011_NO_SUCH", schema)
            check(False, "keys() of a missing table raises")
        except catalog.ObjectNotFoundError:
            check(True, "keys() of a missing table raises ObjectNotFoundError")
        try:
            await catalog.ddl(conn, "table", "I1011_NO_SUCH", schema)
            check(False, "ddl() of a missing table raises")
        except catalog.ObjectNotFoundError:
            check(True, "ddl() of a missing table raises ObjectNotFoundError")
        try:
            rows = await catalog.tables(conn, database="I1011_NO_SUCH_DB")
            check(False, "tables() of a missing database raises", f"got {len(rows)} row(s)")
        except catalog.CatalogError as e:
            check(False, "tables() of a missing database gives the server error", repr(e))
        except sa.SmartWireError as e:
            check(True, "tables() of a missing database raises the server error", str(e)[:60])
        check((await conn.query("SELECT 1")).rows == [[1]], "the connection is usable after the errors")
        empty = await catalog.tables(conn, pattern="I1011\\_NO\\_SUCH%")
        check(empty == [], "tables() with a pattern that matches nothing is an empty list")

        # The DDL round trip.
        before = await snapshot(conn, db, schema)
        await drop_all()
        order = {"table": 0, "sequence": 1, "procedure": 2, "view": 3, "synonym": 4}
        tables_first = sorted(ddls, key=lambda d: (order[d[0]], TABLES.index(d[1]) if d[1] in TABLES else 0))
        keys_later = []
        for kind, name, statements in tables_first:
            await conn.execute(statements[0])
            keys_later += statements[1:]     # constraints and comments, after every table exists
        for st in keys_later:
            await conn.execute(st)
        after = await snapshot(conn, db, schema)
        diff = [k for k in before if before[k] != after.get(k)]
        check(not diff, "the DDL round trip gives the same catalog rows", f"differences: {diff}")

        out = os.environ.get("SMARTWIRE_CATALOG_RECORD")
        if out and n == 0:
            text = json.dumps(recorded, indent=1, sort_keys=True, default=str)
            owner = os.environ["SMARTWIRE_TEST_USER"].upper()
            text = text.replace(db, "TESTDB").replace(owner, "TESTUSER").replace(schema, "TESTSCHEMA")
            with open(out, "w", encoding="utf-8") as f:
                f.write(text + "\n")
            print(f"    recorded {len(recorded)} entries")
    finally:
        await drop_all()
        left = await catalog.tables(conn, pattern="I1011%")
        check(left == [], "every test table is dropped", f"{len(left)} left")
        await conn.close()
        ref.conn.close()


async def main():
    for n, host in enumerate(os.environ["SMARTWIRE_TEST_HOSTS"].split(",")):
        await run_host(n, host.strip())
    if FAILS:
        raise SystemExit(f"[FAIL] catalog_1011_live: {len(FAILS)} check(s) failed")
    print("[OK] catalog_1011_live")


if __name__ == "__main__":
    asyncio.run(main())
