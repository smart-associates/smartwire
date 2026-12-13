"""Offline tests for issue #1011: the catalog API and the DDL reconstruction.

smartwire_async.catalog reads every query and every DDL rule from
smartwire_async/catalog-queries.json (a byte copy of
smartwire-drivers/catalog-queries.json). The tests use the catalog rows
that test/catalog_1011_live.py recorded on NPS 11.2
(test/catalog_1011_rows.json; the database, schema and owner names are
replaced). A fake server over a real socket answers each SQL text with the
recorded rows, in real 'T' and 'D' frames, and answers any other SQL text
with an error. So a wrong SQL text, a wrong literal or a wrong identifier
fails the test.

The rules that the tests prove:
  - the SQL text and the DDL text are equal to the gate reader
    packaging/catalog_queries.py for the same rows;
  - a value goes through the literal API (a quote is doubled, a NUL is
    refused before anything is sent); an identifier is checked and quoted;
  - a failed read raises, a missing object raises ObjectNotFoundError, and
    only an "empty" query may give an empty list;
  - the result columns must be the columns of the file;
  - the module holds no SQL.

Run: python3 test/catalog_1011_test.py
"""
import ast
import asyncio
import json
import os
import struct
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, os.pardir, os.pardir, os.pardir)
sys.path.insert(0, os.path.join(HERE, os.pardir))
sys.path.insert(0, os.path.join(ROOT, "packaging"))

import smartwire_async as sa  # noqa: E402
from smartwire_async import Connection, SmartWireError, catalog  # noqa: E402
import catalog_queries as cq  # noqa: E402  (the gate reader)

checks = 0
with open(os.path.join(HERE, "catalog_1011_rows.json"), encoding="utf-8") as _f:
    REC = json.load(_f)
DB, SCHEMA = "TESTDB", "TESTSCHEMA"
VERSION_TEXT = "Release 11.2.1.10 [Build 300]"
TABLES = ["I1011_PARENT", "I1011_R", "I1011_T", "I1011_Mixed"]
ARGS = "(INTEGER, CHARACTER VARYING(20))"
DOC = catalog.document()
VERSION = tuple(REC["version"])


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


# ---- the recorded calls: name in the file -> (query key, parameters) --------

def recorded_calls():
    s = {"schema": SCHEMA}
    calls = {
        "databases": ("databases", {"database_pattern": DB}),
        "schemas": ("schemas", {"schema_pattern": SCHEMA}),
        "schemas_db": ("schemas", {"schema_pattern": SCHEMA, "database": DB}),
        "tables": ("tables", {"table_pattern": "I1011%", "schema_pattern": SCHEMA}),
        "tables_db": ("tables", {"table_pattern": "I1011%", "schema_pattern": SCHEMA, "database": DB}),
        "views": ("views", {"view_pattern": "I1011%", "schema_pattern": SCHEMA}),
        "procedures": ("procedures", {"procedure_pattern": "I1011%", "schema_pattern": SCHEMA}),
        "synonyms": ("synonyms", {"synonym_pattern": "I1011%", "schema_pattern": SCHEMA}),
        "sequences": ("sequences", {"sequence_pattern": "I1011%", "schema_pattern": SCHEMA}),
        "view": ("view", dict(s, view="I1011_V")),
        "columns I1011_V": ("columns", dict(s, relation="I1011_V")),
        "synonym": ("synonym", dict(s, synonym="I1011_S")),
        "procedure_definition": ("procedure_definition", dict(s, procedure="I1011_P", arguments=ARGS)),
        "sequence_attributes": ("sequence_attributes", {"database": DB, "schema": SCHEMA,
                                                        "sequence": "I1011_SEQ"}),
    }
    for t in TABLES:
        for key in ("table", "columns", "distribution_columns", "organize_columns"):
            calls[f"{key} {t}"] = (key, dict(s, relation=t))
    return calls


def sql_of(key, params):
    """The SQL text that the driver must send: the query row of the file,
    built by the gate reader, with the literals of the driver."""
    sql, values = cq.build(cq.query(DOC, key, VERSION), params)
    return sa._render_params(sql, values) if values else sql


def answers():
    out = {sql_of("nps_version", {}): (["version"], [{"version": VERSION_TEXT}])}
    for name, (key, params) in recorded_calls().items():
        out[sql_of(key, params)] = (cq.query(DOC, key, VERSION)["columns"], REC[name])
    for t in TABLES:
        for key, rows in REC[f"keys {t}"].items():
            out[sql_of(key, {"schema": SCHEMA, "relation": t})] = (cq.query(DOC, key, VERSION)["columns"], rows)
    return out


# ---- the fake server ---------------------------------------------------------

def frame(ch, body):
    return ch.encode() + b"\xff\xff\xff\xff" + struct.pack(">i", len(body)) + body


def encode(columns, rows):
    """'T' and 'D' frames. The type OID of a column follows its recorded
    values: BOOLEAN 16, BIGINT 20, else VARCHAR 1043."""
    oids = []
    for c in columns:
        vals = [r[c] for r in rows if r[c] is not None]
        oids.append(16 if vals and isinstance(vals[0], bool)
                    else 20 if vals and isinstance(vals[0], int) else 1043)
    out = struct.pack(">h", len(columns))
    for c, oid in zip(columns, oids):
        out += c.upper().encode() + b"\0" + struct.pack(">ihib", oid, -1, 24, 0)
    out = frame("T", out)
    for r in rows:
        bm = bytearray((len(columns) + 7) // 8)
        body = b""
        for i, c in enumerate(columns):
            v = r[c]
            if v is None:
                continue
            bm[i // 8] |= 1 << (7 - i % 8)
            text = ("t" if v else "f") if isinstance(v, bool) else str(v)
            raw = text.encode()
            body += struct.pack(">i", len(raw) + 4) + raw
        out += frame("D", bytes(bm) + body)
    return out + frame("C", b"SELECT\0")


class FakeNps:
    def __init__(self):
        self.answers = answers()
        self.sql = []

    async def serve(self, reader, writer):
        try:
            await reader.readexactly(5)
            while True:
                sql = (await reader.readuntil(b"\0"))[:-1].decode()
                self.sql.append(sql)
                if sql in self.answers:
                    writer.write(encode(*self.answers[sql]) + frame("Z", b""))
                else:
                    writer.write(frame("E", b"ERROR:  the fake server has no answer for this SQL text\n\0")
                                 + frame("Z", b""))
                await writer.drain()
                await reader.readexactly(5)
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            writer.close()


async def with_conn(fn):
    nps = FakeNps()
    server = await asyncio.start_server(nps.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, "127.0.0.1", "testdb", "u")
    conn.port = port
    try:
        await asyncio.wait_for(fn(conn, nps), 30)
    finally:
        await conn.close()
        server.close()
    print(f"  ok {fn.__name__}")


async def raises(kind, awaitable, what, text=None):
    try:
        got = await awaitable
    except kind as e:
        check(text is None or text in str(e), f"{what}: the message has {text!r}: {e}")
        return e
    except Exception as e:
        check(False, f"{what}: raised {type(e).__name__}, not {kind.__name__}: {e}")
    else:
        check(False, f"{what}: must raise {kind.__name__}, got {got!r}")


# ---- the tests ----------------------------------------------------------------

async def t_lists_give_the_recorded_rows(conn, nps):
    check(await catalog.server_version(conn) == VERSION, "server_version() parses the version text")
    check(await catalog.databases(conn, pattern=DB) == REC["databases"], "databases()")
    check(await catalog.schemas(conn, pattern=SCHEMA) == REC["schemas"], "schemas()")
    check(await catalog.schemas(conn, pattern=SCHEMA, database=DB) == REC["schemas_db"],
          "schemas() of a named database")
    got = await catalog.tables(conn, pattern="I1011%", schema_pattern=SCHEMA)
    check(got == REC["tables"] and len(got) == 4, f"tables(): {got!r}")
    check(isinstance(got[0]["objid"], int) and got[0]["description"] is None,
          f"a number is an int and a NULL is None: {got[0]!r}")
    check(list(got[0]) == ["database", "schema", "tablename", "objtype", "owner", "description", "objid"],
          f"the keys are the lower-case columns of the file, in order: {list(got[0])}")
    check(await catalog.tables(conn, pattern="I1011%", schema_pattern=SCHEMA, database=DB)
          == REC["tables_db"], "tables() of a named database")
    check(await catalog.views(conn, pattern="I1011%", schema_pattern=SCHEMA) == REC["views"], "views()")
    check(await catalog.procedures(conn, pattern="I1011%", schema_pattern=SCHEMA) == REC["procedures"],
          "procedures()")
    check(await catalog.synonyms(conn, pattern="I1011%", schema_pattern=SCHEMA) == REC["synonyms"],
          "synonyms()")
    check(await catalog.sequences(conn, pattern="I1011%", schema_pattern=SCHEMA) == REC["sequences"],
          "sequences()")
    for t in TABLES:
        check(await catalog.columns(conn, t, SCHEMA) == REC[f"columns {t}"], f"columns({t})")
        check(await catalog.keys(conn, t, SCHEMA) == REC[f"keys {t}"], f"keys({t})")
    k = await catalog.keys(conn, "I1011_R", SCHEMA)
    check(k == {"primary_key": [], "unique_keys": [], "foreign_keys": [], "referencing_keys": []},
          f"a table with no key gives four empty lists: {k!r}")
    check(nps.sql.count(sql_of("nps_version", {})) == 1, "the version query runs once for a connection")
    check(all(s in nps.answers for s in nps.sql), "every SQL text is a query of the file")


async def t_ddl_is_the_text_of_the_gate_reader(conn, nps):
    objects = [("table", t, {}, {"relation": t}) for t in TABLES]
    objects += [("view", "I1011_V", {}, {"view": "I1011_V"}),
                ("synonym", "I1011_S", {}, {"synonym": "I1011_S"}),
                ("procedure", "I1011_P", {"arguments": ARGS}, {"procedure": "I1011_P", "arguments": ARGS}),
                ("sequence", "I1011_SEQ", {"database": DB}, {"sequence": "I1011_SEQ", "database": DB})]
    by_sql = {}
    for name, (key, params) in recorded_calls().items():
        by_sql[key, json.dumps(params, sort_keys=True)] = REC[name]
    for t in TABLES:
        for key, rows in REC[f"keys {t}"].items():
            by_sql[key, json.dumps({"schema": SCHEMA, "relation": t}, sort_keys=True)] = rows

    def fetch(key, params):
        return by_sql[key, json.dumps({k: v for k, v in params.items() if v is not None}, sort_keys=True)]
    for kind, name, more, refp in objects:
        got = await catalog.ddl_statements(conn, kind, name, SCHEMA, **more)
        check(got == REC["ddl"][f"{kind} {name}"], f"ddl_statements({kind}, {name}) is the recorded DDL: {got!r}")
        want = cq.render_ddl(DOC, kind, VERSION, dict(refp, schema=SCHEMA), fetch)
        check(got == want, f"ddl_statements({kind}, {name}) is the text of the gate reader")
        check(all(s.endswith(";") for s in got), f"each statement of {name} ends with the terminator")
        check(await catalog.ddl(conn, kind.upper(), name, SCHEMA, **more) == "\n".join(got),
              f"ddl({kind}, {name}) is the statements, one on each line")
    t = REC["ddl"]["table I1011_T"]
    check('DEFAULT \'x\'' in t[0] and "DISTRIBUTE ON (\"CUST\", \"ID\")" in t[0]
          and "ORGANIZE ON (\"CREATED\", \"AMT\")" in t[0] and "PRIMARY KEY" in t[0]
          and "FOREIGN KEY" in t[0] and "NOT NULL" in t[0],
          "the table DDL has DEFAULT, NOT NULL, the keys, DISTRIBUTE ON and ORGANIZE ON")
    check("customer''s name" in t[2], "a quote in a comment is doubled")
    check("DISTRIBUTE ON RANDOM" in REC["ddl"]["table I1011_R"][0], "a RANDOM table")


async def t_values_and_identifiers_are_safe(conn, nps):
    # A value with a quote goes out as one literal, with the quote doubled.
    bad = "X' OR '1'='1"
    await raises(SmartWireError, catalog.tables(conn, pattern=bad), "a pattern with a quote")
    check("tablename LIKE 'X'' OR ''1''=''1'" in nps.sql[-1].replace("TABLENAME", "tablename"),
          f"the quote is doubled in the SQL text: {nps.sql[-1]!r}")
    # A database name with a double quote stays inside its quotes.
    await raises(SmartWireError, catalog.tables(conn, database='a"b; DROP TABLE t --'), "a database with a quote")
    check('FROM "a""b; DROP TABLE t --".._v_table' in nps.sql[-1],
          f"the identifier is quoted and its quote doubled: {nps.sql[-1]!r}")
    # A '?' in a database name is not a placeholder.
    await raises(SmartWireError, catalog.tables(conn, database="odd?name", pattern="p"), "a database with '?'")
    check('"odd?name".._v_table' in nps.sql[-1] and "LIKE 'p'" in nps.sql[-1],
          f"a '?' inside a quoted name is no placeholder: {nps.sql[-1]!r}")
    sent = len(nps.sql)
    await raises(catalog.CatalogError, catalog.tables(conn, pattern="a\0b"), "a NUL in a value", "NUL")
    await raises(catalog.CatalogError, catalog.tables(conn, database="a\0b"), "a NUL in an identifier", "NUL")
    await raises(catalog.CatalogError, catalog.tables(conn, database=""), "an empty database name", "empty")
    await raises(catalog.CatalogError, catalog.tables(conn, pattern=5), "a number as a pattern", "must be text")
    await raises(catalog.CatalogError, catalog.columns(conn, "I1011_T", None), "no schema", "schema")
    await raises(catalog.CatalogError, catalog.columns(conn, None, SCHEMA), "no relation", "relation")
    await raises(catalog.CatalogError, catalog.query(conn, "tables", min_objid="0"), "text as an int", "integer")
    await raises(catalog.CatalogError, catalog.query(conn, "tables", min_objid=True), "a bool as an int")
    await raises(catalog.CatalogError, catalog.query(conn, "tables", no_such=1), "an unknown parameter", "no_such")
    await raises(catalog.CatalogError, catalog.query(conn, "no_such_query"), "an unknown query key", "no_such_query")
    await raises(catalog.CatalogError, catalog.ddl(conn, "index", "X", SCHEMA), "an unknown DDL kind", "index")
    await raises(catalog.CatalogError, catalog.ddl(conn, "table", "I1011_T", SCHEMA, arguments="()"),
                 "a parameter that the DDL kind does not have", "arguments")
    await raises(catalog.CatalogError, catalog.ddl(conn, "sequence", "I1011_SEQ", SCHEMA),
                 "a sequence with no database", "database")
    check(len(nps.sql) == sent, f"a refused call sends nothing: {nps.sql[sent:]!r}")
    check(catalog.escape_like("I1011_T%\\") == "I1011\\_T\\%\\\\", "escape_like() escapes _, % and backslash")
    check(catalog.quote_identifier('a"b') == '"a""b"', "quote_identifier() doubles a quote")
    for bad in ("a\0b", "", None, 5):
        try:
            catalog.quote_identifier(bad)
            check(False, f"quote_identifier({bad!r}) must raise")
        except catalog.CatalogError:
            check(True, "quote_identifier() refuses a NUL, an empty name and a value that is no text")


async def t_a_failed_read_raises(conn, nps):
    # A server error is the error of the driver, never an empty list.
    e = await raises(SmartWireError, catalog.tables(conn, schema_pattern="NO_ANSWER"), "a server error")
    check(not isinstance(e, catalog.CatalogError) and "no answer" in str(e), f"the server text: {e}")
    check((await catalog.databases(conn, pattern=DB)) == REC["databases"], "the connection works after the error")
    # An exact lookup with no row: no such object.
    none = (["x"], [])
    for key, params in (("columns", {"schema": SCHEMA, "relation": "NO_SUCH"}),
                        ("table", {"schema": SCHEMA, "relation": "NO_SUCH"})):
        nps.answers[sql_of(key, params)] = (cq.query(DOC, key, VERSION)["columns"], [])
    await raises(catalog.ObjectNotFoundError, catalog.columns(conn, "NO_SUCH", SCHEMA), "columns() of no table")
    await raises(catalog.ObjectNotFoundError, catalog.keys(conn, "NO_SUCH", SCHEMA), "keys() of no table")
    await raises(catalog.ObjectNotFoundError, catalog.ddl(conn, "table", "NO_SUCH", SCHEMA), "ddl() of no table")
    # A list with no row is a valid answer.
    nps.answers[sql_of("tables", {"table_pattern": "NONE%"})] = (cq.query(DOC, "tables", VERSION)["columns"], [])
    check(await catalog.tables(conn, pattern="NONE%") == [], "a list query with no row gives []")
    # Other columns than the file names: refuse, never a value under a wrong name.
    cols = list(cq.query(DOC, "views", VERSION)["columns"])
    nps.answers[sql_of("views", {"view_pattern": "W%"})] = (cols[::-1], [])
    await raises(catalog.CatalogError, catalog.views(conn, pattern="W%"), "wrong result columns", "columns")
    # The version query must give one row: never a guess of the version.
    delattr(conn, catalog._VERSION_ATTR)
    version_sql = sql_of("nps_version", {})
    good = nps.answers[version_sql]
    nps.answers[version_sql] = (["version"], [])
    await raises(catalog.CatalogError, catalog.tables(conn), "no version row", "version rows")
    nps.answers[version_sql] = (["version"], [{"version": "no number here"}])
    await raises(catalog.CatalogError, catalog.tables(conn), "a version text with no number", "no NPS version")
    nps.answers[version_sql] = good
    # A closed connection raises.
    del none
    await conn.close()
    await raises(SmartWireError, catalog.tables(conn), "a closed connection", "closed")


async def t_ddl_guards(conn, nps):
    # The rules refuse an external table: never the DDL of a plain table.
    key = sql_of("table", {"schema": SCHEMA, "relation": "I1011_R"})
    cols, rows = nps.answers[key]
    nps.answers[key] = (cols, [dict(rows[0], objtype="EXTERNAL TABLE")])
    await raises(catalog.CatalogError, catalog.ddl(conn, "table", "I1011_R", SCHEMA),
                 "the DDL of an external table", "EXTERNAL TABLE")
    # Two object rows: refuse, never the DDL of one of them.
    nps.answers[key] = (cols, [rows[0], rows[0]])
    await raises(catalog.CatalogError, catalog.ddl(conn, "table", "I1011_R", SCHEMA), "two object rows", "2 object rows")
    # A materialized, system or management view is in _v_view for an ADMIN
    # user: the view rule refuses it, never a CREATE VIEW.
    key = sql_of("view", {"schema": SCHEMA, "view": "I1011_V"})
    cols, rows = nps.answers[key]
    for objtype in ("MATERIALIZED VIEW", "SYSTEM VIEW", "MANAGEMENT VIEW"):
        nps.answers[key] = (cols, [dict(rows[0], objtype=objtype)])
        await raises(catalog.CatalogError, catalog.ddl(conn, "view", "I1011_V", SCHEMA),
                     "the DDL of a " + objtype, "not rendered as CREATE VIEW")
    nps.answers[key] = (cols, rows)
    # A sequence with an unknown type OID.
    key = sql_of("sequence_attributes", {"database": DB, "schema": SCHEMA, "sequence": "I1011_SEQ"})
    cols, rows = nps.answers[key]
    nps.answers[key] = (cols, [dict(rows[0], data_type=None)])
    await raises(catalog.CatalogError, catalog.ddl(conn, "sequence", "I1011_SEQ", SCHEMA, database=DB),
                 "a sequence of an unknown type", "DATATYPE")


def t_a_null_literal_or_identifier_is_an_error():
    # A NULL in {field:literal} or {field:ident} must never become the text
    # 'None' or an empty literal in DDL.
    for spec, text in ((":literal", "a literal"), (":ident", "an identifier")):
        try:
            catalog._format("IS {description%s}" % spec, lambda name: None)
        except catalog.CatalogError as e:
            check("description' is NULL and cannot be " + text in str(e), "the error names the field: " + str(e))
        else:
            check(False, "a NULL in " + spec + " raised no error")
    check(catalog._format("IS {description}", lambda name: None) == "IS ",
          "a NULL in a raw placeholder stays empty (if_set leaves the clause out)")


def t_the_file():
    here = os.path.join(HERE, os.pardir, "smartwire_async")
    with open(os.path.join(here, "catalog-queries.json"), "rb") as f:
        copy = f.read()
    with open(os.path.join(ROOT, "smartwire-drivers", "catalog-queries.json"), "rb") as f:
        check(copy == f.read(), "the copy in the package is byte-equal to the shared file")
    check(cq.validate(json.loads(copy)) == [], "the gate reader accepts the copy")
    # The SQL text of every active query row is the text of the gate reader.
    n = 0
    for row in DOC["queries"]:
        if not row["is_active"]:
            continue
        params = {}
        for p in row["params"]:
            if p["kind"] == "int":
                params[p["name"]] = 7
            elif p["name"] != "database" or p.get("required"):
                params[p["name"]] = "N'a\"m_e"
        names = {p["name"] for p in row["params"]}
        for variant in (params, dict(params, database='D"b') if "database" in names else params):
            check(catalog.build(row, variant) == cq.build(row, variant), f"build() of {row['key']}")
            n += 1
    check(n >= 2 * len([r for r in DOC["queries"] if r["is_active"]]) > 30, f"every active query row was compared: {n}")
    # A row for another NPS version is picked by its version range, as data.
    doc = json.loads(copy)
    newer = dict(next(r for r in doc["queries"] if r["key"] == "tables"),
                 rule_order=5, min_nps="12.0", sql="SELECT 12")
    doc["queries"].append(newer)
    check(catalog._query_row(doc, "tables", (12, 0, 1))["sql"] == "SELECT 12"
          and catalog._query_row(doc, "tables", (11, 2, 1, 10))["sql"] != "SELECT 12",
          "a new row with a version range changes the query with no code change")
    # A damaged or newer file is an error at load time.
    for bad, text in ((dict(doc, version=2), "version"), ({"version": 1}, "queries"), ([], "JSON object")):
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump(bad, f)
        try:
            catalog.document(f.name)
            check(False, f"a file with a wrong {text} must be refused")
        except catalog.CatalogError as e:
            check(text in str(e), f"a wrong {text}: {e}")
        finally:
            os.unlink(f.name)
    try:
        catalog.document(os.path.join(HERE, "no_such_file.json"))
        check(False, "a missing file must be refused")
    except catalog.CatalogError:
        check(True, "a missing file raises CatalogError")
    # The module holds no SQL: every query is data.
    with open(os.path.join(here, "catalog.py"), encoding="utf-8") as f:
        tree = ast.parse(f.read())
    docstrings = {id(n.body[0].value) for n in ast.walk(tree)
                  if isinstance(n, (ast.Module, ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef))
                  and n.body and isinstance(n.body[0], ast.Expr) and isinstance(n.body[0].value, ast.Constant)}
    texts = [n.value for n in ast.walk(tree) if isinstance(n, ast.Constant) and isinstance(n.value, str)
             and id(n) not in docstrings]
    sql = [t for t in texts if any(w in t.upper() for w in ("SELECT ", " FROM ", "_V_TABLE", "CREATE ", "WHERE "))]
    check(sql == [], f"catalog.py holds no SQL text: {sql!r}")
    print("  ok t_the_file")


async def amain():
    t_the_file()
    t_a_null_literal_or_identifier_is_an_error()
    print("  ok t_a_null_literal_or_identifier_is_an_error")
    for t in (t_lists_give_the_recorded_rows, t_ddl_is_the_text_of_the_gate_reader,
              t_values_and_identifiers_are_safe, t_a_failed_read_raises, t_ddl_guards):
        await with_conn(t)


def main():
    asyncio.run(amain())
    print(f"catalog_1011_test: {checks} checks passed")


if __name__ == "__main__":
    main()
