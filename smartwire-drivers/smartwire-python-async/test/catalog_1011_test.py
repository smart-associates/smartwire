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


def q(name):
    """The name as a caller writes it for a name with lower-case letters:
    in double quotes (a plain name would fold to upper case)."""
    return name if name == name.upper() else '"%s"' % name


def sql_of(key, params):
    """The SQL text that the driver must send: the query row of the file,
    built by the gate reader, with the literals of the driver."""
    sql, values = cq.build(cq.query(DOC, key, VERSION), params)
    return sa._render_params(sql, values) if values else sql


def answers():
    out = {sql_of("nps_version", {}): (["version"], [{"version": VERSION_TEXT}]),
           # Every named function reads the identifier_case once (CATALOG-AND-LOAD.md 5.1).
           sql_of("identifier_case", {}): (["identifier_case"], [{"identifier_case": "UPPERCASE"}])}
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
        check(await catalog.columns(conn, q(t), SCHEMA) == REC[f"columns {t}"], f"columns({t})")
        check(await catalog.keys(conn, q(t), SCHEMA) == REC[f"keys {t}"], f"keys({t})")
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
        got = await catalog.ddl_statements(conn, kind, q(name), SCHEMA, **more)
        check(got == REC["ddl"][f"{kind} {name}"], f"ddl_statements({kind}, {name}) is the recorded DDL: {got!r}")
        want = cq.render_ddl(DOC, kind, VERSION, dict(refp, schema=SCHEMA), fetch)
        check(got == want, f"ddl_statements({kind}, {name}) is the text of the gate reader")
        check(all(s.endswith(";") for s in got), f"each statement of {name} ends with the terminator")
        check(await catalog.ddl(conn, kind.upper(), q(name), SCHEMA, **more) == "\n".join(got),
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
    await raises(SmartWireError, catalog.tables(conn, database='"a""b; DROP TABLE t --"'), "a database with a quote")
    check('FROM "a""b; DROP TABLE t --".._v_table' in nps.sql[-1],
          f"the identifier is quoted and its quote doubled: {nps.sql[-1]!r}")
    # A '?' in a database name is not a placeholder.
    await raises(SmartWireError, catalog.tables(conn, database='"odd?name"', pattern="P"), "a database with '?'")
    check('"odd?name".._v_table' in nps.sql[-1] and "LIKE 'P'" in nps.sql[-1],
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


# ---- the catalog extension (CATALOG-AND-LOAD.md sections 3 to 5) --------------

def row_of(key, **values):
    row = {c: None for c in cq.query(DOC, key, VERSION)["columns"]}
    row.update(values)
    return row


def put(nps, key, params, rows):
    nps.answers[sql_of(key, params)] = (cq.query(DOC, key, VERSION)["columns"], rows)


async def t_extension_list_functions(conn, nps):
    cases = [
        ("table_sizes", lambda: catalog.table_sizes(conn, "T%", schema_pattern=SCHEMA),
         {"schema_pattern": SCHEMA, "table_pattern": "T%"}),
        ("sessions", lambda: catalog.sessions(conn, user_pattern="U1"), {"user_pattern": "U1"}),
        ("running_queries", lambda: catalog.running_queries(conn), {}),
        ("query_history", lambda: catalog.query_history(conn, user_pattern="U1", database_pattern="D1"),
         {"user_pattern": "U1", "database_pattern": "D1"}),
        ("users", lambda: catalog.users(conn, "U%"), {"user_pattern": "U%"}),
        ("groups", lambda: catalog.groups(conn), {}),
        ("group_members", lambda: catalog.group_members(conn, "G1", "U1"),
         {"group_pattern": "G1", "user_pattern": "U1"}),
        ("functions", lambda: catalog.functions(conn, "F%", include_system=True),
         {"function_pattern": "F%", "min_objid": 0}),
        ("aggregates", lambda: catalog.aggregates(conn, "A%", database=DB),
         {"aggregate_pattern": "A%", "database": DB}),
        ("objects", lambda: catalog.objects(conn, "O%", objtype_pattern="VIEW"),
         {"object_pattern": "O%", "objtype_pattern": "VIEW"}),
        ("external_table", lambda: catalog.external_table(conn, "E1", SCHEMA),
         {"schema": SCHEMA, "relation": "E1"}),
    ]
    for key, call, params in cases:
        rows = [row_of(key)]
        put(nps, key, params, rows)
        check(await call() == rows, f"{key}() gives the rows of the file SQL")
        check(sql_of(key, params) in nps.sql, f"{key}() sent the SQL of the file")
    # No such external table: not found, never an empty list.
    put(nps, "external_table", {"schema": SCHEMA, "relation": "NONE"}, [])
    await raises(catalog.ObjectNotFoundError, catalog.external_table(conn, "NONE", SCHEMA),
                 "an unknown external table")
    # An empty answer of a list query is a valid answer.
    put(nps, "running_queries", {}, [])
    check(await catalog.running_queries(conn) == [], "running_queries() may be empty")
    # A failed read raises: no answer for this SQL text means a server error.
    await raises(SmartWireError, catalog.users(conn, "NOANSWER"), "a failed read")


EXT = dict(database=DB, schema=SCHEMA, tablename="E1", description="ext", dataobject="/tmp/e1.dat",
           delim="\t", nullvalue="", nullvalue_given=True, maxerrors=0, datedelim="",
           timestyle="24HOUR", timedelim=":", datetimedelim=" ", meridiandelim=" ",
           datestyle="YMD", boolstyle="1_0", logdir="/tmp", socketbufsize=8388608, escape="\\\\",
           quotedvalue="NO", encoding="INTERNAL", fillrecord=True, recorddelim="\\r\\n", recorddelim_given=True,
           format="TEXT", compress="FALSE", other_options="NONE", dataobject_quote="NO")


def put_ext(nps, schema=SCHEMA, name="E1", database=None, **change):
    params = {"schema": schema, "relation": name}
    if database:
        params["database"] = database
    put(nps, "external_table", params, [row_of("external_table", **dict(EXT, schema=schema, tablename=name, **change))])
    put(nps, "columns", params, [row_of("columns", attnum=1, attname="ID", format_type="INTEGER",
                                        attnotnull=True)])
    return params


async def t_extension_external_table_ddl(conn, nps):
    params = put_ext(nps)
    got = await catalog.ddl_statements(conn, "external_table", "E1", SCHEMA)
    rows = {"external_table": nps.answers[sql_of("external_table", params)][1],
            "columns": nps.answers[sql_of("columns", params)][1]}
    ref = cq.render_ddl(DOC, "external_table", VERSION, params, lambda k, p: rows[k])
    check(got == ref, f"the external table DDL equals the gate reader: {got!r} vs {ref!r}")
    for part in ("DATAOBJECT ('/tmp/e1.dat')", "NULLVALUE ''", "MAXERRORS 0", "FILLRECORD TRUE"):
        check(part in got[0], f"{part} is in the DDL: {got[0]}")
    check("TRUNCSTRING" not in got[0], "a NULL option is left out")
    check("external_table" in catalog.DDL_KINDS, "external_table is a DDL kind")
    for change, text in (({"format": "FIXED"}, "format is 'FIXED'"), ({"compress": "TRUE"}, "compress is 'TRUE'")):
        put_ext(nps, **change)
        await raises(catalog.CatalogError, catalog.ddl_statements(conn, "external_table", "E1", SCHEMA),
                     "a guard of the external table rule", text)


async def t_extension_export_ddl(conn, nps):
    S = "MY_S"
    esc = "MY\\_S"

    def listing(order):
        put(nps, "schemas", {"schema_pattern": esc, "min_schemaid": 0}, [row_of("schemas", schema=S)])
        put(nps, "plain_views", {"schema_pattern": esc},
            [row_of("plain_views", objtype="VIEW", database=DB, schema=S, viewname=n, objid=o) for n, o in order])
        for n, src in (("VA", "VB"), ("VB", "T")):
            put(nps, "view", {"database": DB, "schema": S, "view": n},
                [row_of("view", objtype="VIEW", database=DB, schema=S, viewname=n, definition="SELECT ID FROM %s;" % src)])
    listing((("VA", 12), ("VB", 11)))
    got = await catalog.export_ddl(conn, S, objects=["View"])      # case folds
    check(got == ['CREATE OR REPLACE VIEW "MY_S"."VB" AS\nSELECT ID FROM T;',
                  'CREATE OR REPLACE VIEW "MY_S"."VA" AS\nSELECT ID FROM VB;'], f"views in OBJID order: {got!r}")
    rows = {("view", "VA"): nps.answers[sql_of("view", {"database": DB, "schema": S, "view": "VA"})][1],
            ("view", "VB"): nps.answers[sql_of("view", {"database": DB, "schema": S, "view": "VB"})][1],
            ("plain_views", None): nps.answers[sql_of("plain_views", {"schema_pattern": esc})][1],
            ("schemas", None): nps.answers[sql_of("schemas", {"schema_pattern": esc, "min_schemaid": 0})][1]}
    ref = cq.export_ddl(DOC, VERSION, S, lambda k, p: rows[(k, p.get("view"))], objects=["view"])
    check(got == ref, "export_ddl equals the gate reader")
    # Input errors
    await raises(catalog.CatalogError, catalog.export_ddl(conn, ""), "an empty schema", "schema")
    await raises(catalog.CatalogError, catalog.export_ddl(conn, S, objects="view"), "a string filter", "list")
    await raises(catalog.CatalogError, catalog.export_ddl(conn, S, objects=[]), "an empty filter", "empty")
    await raises(catalog.CatalogError, catalog.export_ddl(conn, S, objects=["view", "index"]), "an unknown kind", "index")
    # A schema that does not exist is an error, never an empty export.
    put(nps, "schemas", {"schema_pattern": "NOPE", "min_schemaid": 0}, [])
    await raises(catalog.ObjectNotFoundError, catalog.export_ddl(conn, "NOPE", objects=["view"]), "no such schema", "NOPE")
    # A view that is gone between the list and its DDL stops the export and names the view.
    put(nps, "view", {"database": DB, "schema": S, "view": "VA"}, [])
    await raises(catalog.ObjectNotFoundError, catalog.export_ddl(conn, S, objects=["view"]), "a vanished view", "view='VA'")
    # A guard stops the export and names the object.
    listing((("VA", 12), ("VB", 11)))
    put_ext(nps, schema=S, database=DB, format="FIXED")
    put(nps, "tables", {"schema_pattern": esc, "objtype_pattern": "EXTERNAL TABLE"},
        [row_of("tables", database=DB, schema=S, tablename="E1", objtype="EXTERNAL TABLE", objid=8)])
    await raises(catalog.CatalogError, catalog.export_ddl(conn, S, objects=["external_table"]),
                 "a refused external table", "DDL export of external_table")


# ---- untrusted catalog text (the hardening of the sync driver, #944) ----------

async def t_untrusted_catalog_text(conn, nps):
    """A column default, a view definition and a procedure body are raw text of
    an object that another user can own. The text stays inside its statement,
    or the DDL is refused."""
    import copy
    E = catalog.CatalogError

    async def with_field(key, params, idx, field, value, call):
        sql = sql_of(key, params)
        cols, rows = nps.answers[sql]
        changed = [dict(r) for r in rows]
        changed[idx][field] = value
        nps.answers[sql] = (cols, changed)
        try:
            return await call()
        finally:
            nps.answers[sql] = (cols, rows)

    def table(default):
        return with_field("columns", {"schema": SCHEMA, "relation": "I1011_T"}, 1, "coldefault", default,
                          lambda: catalog.ddl_statements(conn, "table", "I1011_T", SCHEMA))

    def view(definition):
        return with_field("view", {"schema": SCHEMA, "view": "I1011_V"}, 0, "definition", definition,
                          lambda: catalog.ddl_statements(conn, "view", "I1011_V", SCHEMA))

    def proc(body, field="proceduresource"):
        return with_field("procedure_definition", {"schema": SCHEMA, "procedure": "I1011_P", "arguments": ARGS},
                          0, field, body,
                          lambda: catalog.ddl_statements(conn, "procedure", "I1011_P", SCHEMA, arguments=ARGS))

    # Data stays data: ', \\ and ; inside a literal, a quoted name or a comment that ends.
    quoted = "'it''s \\ ; x'::\"NVARCHAR\""
    check((" DEFAULT " + quoted + " NOT NULL") in (await table(quoted))[0], "a literal with ; is data")
    check('DEFAULT "a;b"(1)' in (await table('"a;b"(1)'))[0], "a quoted name with ; is data")
    check("DEFAULT 1 /* ; */ + 2" in (await table("1 /* ; */ + 2"))[0], "a block comment with ; is data")
    check("DEFAULT 1 -- ;\n + 2" in (await table("1 -- ;\n + 2"))[0], "a line comment that ends is data")
    text = "SELECT ID FROM ADMIN.I1011_T WHERE (CUST <> 'a''b\\ ;c');"
    got = await view(text)
    check(got[0].endswith("AS\n" + text), f"a view definition keeps its final ';': {got!r}")
    check((await view(text[:-1]))[0].endswith("c');"), "the terminator is added")
    body = "\nBEGIN\n  RETURN 'x;y';  -- end; proc\nEND;\n"
    check(("BEGIN_PROC" + body + "END_PROC;") in (await proc(body))[0], "a body with ; is data")

    # A ';' outside a literal would start a second statement.
    await raises(E, table("0; DROP TABLE X"), "a second statement in a default", "';'")
    await raises(E, table("0;"), "a final ; in a default", "';'")
    await raises(E, view("SELECT 1; DROP TABLE X;"), "a second statement in a view", "';'")
    await raises(E, view("SELECT 1;;"), "two ; in a view", "';'")
    # A literal, a name or a comment that does not end would take the rest of the DDL with it.
    await raises(E, table("'abc"), "an open literal", "not complete")
    await raises(E, table('"abc'), "an open name", "not complete")
    await raises(E, table("0 /* x"), "an open block comment", "not complete")
    await raises(E, table("0 -- x"), "a line comment to the end", "comment")
    await raises(E, view("SELECT 1 -- x"), "a view with a line comment to the end", "comment")
    await raises(E, view("SELECT 'a"), "a view with an open literal", "not complete")
    await raises(E, table("0\x00"), "a NUL", "NUL")
    # The closing word ends a procedure body early, in any case and place.
    for bad in ("\nBEGIN RETURN 1; END;\nEND_PROC; DROP TABLE X; BEGIN_PROC\n", "\n-- end_proc\n",
                "\nx := 'End_Proc';\n"):
        await raises(E, proc(bad), "END_PROC in a body", "END_PROC")
    await raises(E, proc("\nBEGIN\x00END;"), "a NUL in a body", "NUL")
    # Only a fragment that ends its statement may end with ';'.
    await raises(E, proc("INTEGER;", "returns"), "a final ; in RETURNS", "';'")
    await raises(E, proc("INTEGER; DROP TABLE X", "returns"), "a second statement in RETURNS", "';'")
    sql = sql_of("columns", {"schema": SCHEMA, "relation": "I1011_T"})
    cols, rows = nps.answers[sql]
    bad_rows = [dict(r) for r in rows]
    bad_rows[1]["format_type"] = "INTEGER); DROP TABLE X; --"
    nps.answers[sql] = (cols, bad_rows)
    await raises(E, catalog.ddl_statements(conn, "table", "I1011_T", SCHEMA), "a type text with ;")
    nps.answers[sql] = (cols, rows)

    async def render(doc, kind, params):
        async def fetch(key, p):
            return await catalog._fetch(conn, doc, key, VERSION, p)
        return await catalog._render(doc, kind, VERSION, params, fetch)

    # A rule that adds text after a definition with a final ';' would make a second statement.
    doc = copy.deepcopy(DOC)
    rule = [o for o in doc["ddl"]["objects"] if o["object"] == "view"][0]
    rule["clauses"]["tail"] = {"template": " WITH NO DATA"}
    rule["clause_order"].insert(1, "tail")
    await raises(E, render(doc, "view", {"schema": SCHEMA, "view": "I1011_V"}), "text after the end", "after the end")
    # A raw field at the end of a clause that does not start a statement may not end with ';'.
    doc = copy.deepcopy(DOC)
    rule = [o for o in doc["ddl"]["objects"] if o["object"] == "table"][0]
    rule["clauses"]["close"]["template"] = "\n)\n{description}"
    sql = sql_of("table", {"schema": SCHEMA, "relation": "I1011_T"})
    cols, rows = nps.answers[sql]
    nps.answers[sql] = (cols, [dict(rows[0], description="x;")])
    await raises(E, render(doc, "table", {"schema": SCHEMA, "relation": "I1011_T"}), "a ; in a middle clause", "';'")
    nps.answers[sql] = (cols, rows)

    # Text that the module builds from checked pieces (a part of a clause) is not checked again.
    doc = copy.deepcopy(DOC)
    rule = [o for o in doc["ddl"]["objects"] if o["object"] == "table"][0]
    rule["clauses"]["close"]["template"] = "\n){note}"
    rule["clauses"]["close"]["parts"] = {"note": {"then": " -- built here", "else": ""}}
    got = await render(doc, "table", {"schema": SCHEMA, "relation": "I1011_T"})
    check(" -- built here" in got[0], f"a composed part is not checked as a raw fragment: {got[0]!r}")


def t_extension_export_order_is_data():
    import copy
    doc = copy.deepcopy(DOC)
    for r in doc["ddl"]["export"]["order"]:
        r["rule_order"] = -r["rule_order"]           # reverse the order in the data
    check([r["object"] for r in catalog._export_rows(DOC, VERSION, None)] ==
          ["sequence", "table", "external_table", "view", "procedure", "synonym"], "the file order")
    check([r["object"] for r in catalog._export_rows(doc, VERSION, None)] ==
          ["synonym", "procedure", "view", "external_table", "table", "sequence"], "a changed row changes the order")
    doc["ddl"]["export"]["order"][0]["is_active"] = False     # the sequence row
    check("sequence" not in [r["object"] for r in catalog._export_rows(doc, VERSION, None)], "is_active off")
    print("  ok t_extension_export_order_is_data")


# ---- names: one rule for catalog and load (CATALOG-AND-LOAD.md 5.1) -----------

ICASE_SQL = sql_of("identifier_case", {})


async def t_names_fold_like_sql_does(conn, nps):
    """A plain name folds to the identifier_case of the server. A name in double
    quotes keeps its case ("" is one quote). A LIKE pattern follows the same
    rule. The generic query() does not fold."""
    # A fully quoted call needs no identifier_case, so it sends no such query.
    got = await catalog.columns(conn, '"I1011_Mixed"', '"%s"' % SCHEMA)
    check(got == REC["columns I1011_Mixed"], "a quoted name keeps its case")
    check(ICASE_SQL not in nps.sql, f"a fully quoted call sends no identifier_case query: {nps.sql!r}")
    # A plain lower-case name finds the upper-case object, and the server is asked once.
    check(await catalog.columns(conn, "i1011_t", SCHEMA.lower()) == REC["columns I1011_T"],
          "columns(): a plain lower-case name finds the upper-case table")
    check(await catalog.keys(conn, "i1011_t", SCHEMA.lower()) == REC["keys I1011_T"], "keys() folds")
    check(await catalog.ddl_statements(conn, "table", "i1011_t", SCHEMA.lower()) == REC["ddl"]["table I1011_T"],
          "ddl_statements() folds")
    check(await catalog.ddl(conn, "table", "i1011_t", SCHEMA.lower()) == "\n".join(REC["ddl"]["table I1011_T"]),
          "ddl() folds")
    check(nps.sql.count(ICASE_SQL) == 1, "the identifier_case is read once for a connection")
    # A LIKE pattern folds; a quoted pattern keeps its case; the escape character stays.
    check(await catalog.tables(conn, "i1011%", schema_pattern=SCHEMA.lower()) == REC["tables"], "tables() pattern folds")
    put(nps, "tables", {"table_pattern": "i1011%", "schema_pattern": SCHEMA}, [])
    check(await catalog.tables(conn, '"i1011%"', schema_pattern=SCHEMA.lower()) == [],
          "a quoted pattern keeps its case")
    put(nps, "tables", {"table_pattern": "I1011\\_%", "schema_pattern": SCHEMA}, [])
    check(await catalog.tables(conn, "i1011\\_%", schema_pattern=SCHEMA) == [], "the escape character stays")
    # "" is one quote, and a quote of a plain name that is not at the start is a character.
    check(catalog.fold_name(DOC, "UPPERCASE", '"a""b c-d"') == 'a"b c-d', '"" is one quote')
    check(catalog.fold_name(DOC, "UPPERCASE", '"O\'Brien"') == "O'Brien", "a single quote inside is fine")
    # A value that is no name stays as it is.
    check(await catalog._fold_params(conn, dict(min_objid=5, objtype_pattern="view", arguments="(integer)",
                                                database=None)) ==
          dict(min_objid=5, objtype_pattern="view", arguments="(integer)", database=None), "no name: no fold")
    # The generic call takes the name as NPS stores it.
    put(nps, "columns", {"schema": SCHEMA, "relation": "i1011_t"}, [])
    nps.sql.clear()
    await raises(catalog.ObjectNotFoundError, catalog.query(conn, "columns", schema=SCHEMA, relation="i1011_t"),
                 "query() does not fold", "i1011_t")
    check(not any("I1011_T" in s for s in nps.sql), f"query() sent the name as it is: {nps.sql!r}")
    # An incomplete quoted name is an error and sends nothing.
    nps.sql.clear()
    for bad in ('"abc', '"a"b"', '"'):
        await raises(catalog.CatalogError, catalog.columns(conn, bad, SCHEMA), f"the name {bad!r}", "not complete")
    check(nps.sql == [], f"a refused name sends nothing: {nps.sql!r}")
    # A name that is no text is an error.
    await raises(catalog.CatalogError, catalog.columns(conn, 5, SCHEMA), "a number as a name", "must be text")


async def t_names_export_ddl_folds(conn, nps):
    """export_ddl(conn, "my_s") exports MY_S; the quoted form "my_s" finds no schema."""
    S, esc = "MY_S", "MY\\_S"
    put(nps, "schemas", {"schema_pattern": esc, "min_schemaid": 0}, [row_of("schemas", schema=S)])
    put(nps, "plain_views", {"schema_pattern": esc}, [])
    got = await catalog.export_ddl(conn, "my_s", objects=["view"])
    check(got == [], f"a plain lower-case schema is found: {got!r}")
    put(nps, "schemas", {"schema_pattern": "my\\_s", "min_schemaid": 0}, [])
    await raises(catalog.ObjectNotFoundError, catalog.export_ddl(conn, '"my_s"', objects=["view"]),
                 "the quoted lower-case schema is another name", "my_s")
    await raises(catalog.CatalogError, catalog.export_ddl(conn, '"my_s', objects=["view"]), "an incomplete name", "not complete")
    await raises(catalog.CatalogError, catalog.export_ddl(conn, S, database=5, objects=["view"]), "a number as database",
                 "must be text")


async def t_names_a_lowercase_server_and_an_unknown_case(conn, nps):
    """The fold is the row of identifier_folds for the identifier_case of the server."""
    nps.answers[ICASE_SQL] = (["identifier_case"], [{"identifier_case": "LOWERCASE"}])
    put(nps, "columns", {"schema": "testschema", "relation": "i1011_t"}, REC["columns I1011_T"])
    check(await catalog.columns(conn, "I1011_T", SCHEMA) == REC["columns I1011_T"], "a LOWERCASE server folds to lower case")
    # An unknown identifier_case is an error and no catalog query follows.
    delattr(conn, catalog._CASE_ATTR)
    nps.answers[ICASE_SQL] = (["identifier_case"], [{"identifier_case": "MIXEDCASE"}])
    nps.sql.clear()
    await raises(catalog.CatalogError, catalog.columns(conn, "t", SCHEMA), "an unknown identifier_case",
                 "no active identifier_folds row")
    check(not any("_v_relation_column" in s for s in nps.sql), f"no catalog query follows: {nps.sql!r}")
    check(nps.sql.count(ICASE_SQL) == 1, "the identifier_case is read once")
    check(getattr(conn, catalog._CASE_ATTR, None) is None, "an unknown case is not kept for the connection")
    # A quoted call needs no identifier_case: it still works on this server.
    put(nps, "columns", {"schema": SCHEMA, "relation": "t"}, REC["columns I1011_T"])
    check(await catalog.columns(conn, '"t"', '"%s"' % SCHEMA) == REC["columns I1011_T"], "a quoted call needs no case")
    # Two rows or none are an error too.
    nps.answers[ICASE_SQL] = (["identifier_case"], [])
    await raises(catalog.ObjectNotFoundError, catalog.columns(conn, "t", SCHEMA), "no identifier_case row")
    nps.answers[ICASE_SQL] = (["identifier_case"], [{"identifier_case": "UPPERCASE"}, {"identifier_case": "UPPERCASE"}])
    await raises(catalog.CatalogError, catalog.columns(conn, "t", SCHEMA), "two identifier_case rows", "2 identifier_case rows")


def t_fold_keeps_a_character_with_no_single_character_form():
    """NPS folds each character on its own: it stores icx_stra\u00dfe as
    ICX_STRA\u00dfE (live 7.2 and 11.2); str.upper() of the whole text gives
    ICX_STRASSE. The lower case of a dotted capital I stays a capital."""
    up, lo = "UPPERCASE", "LOWERCASE"
    check(catalog.fold_name(DOC, up, "icx_stra\u00dfe") == "ICX_STRA\u00dfE", "ss stays")
    check(catalog.fold_name(DOC, up, "\u00e4\u00f6\u00fc") == "\u00c4\u00d6\u00dc", "umlauts fold")
    check(catalog.fold_name(DOC, lo, "ICX_\u0130") == "icx_\u0130", "dotted capital I stays")
    check(catalog.fold_name(DOC, lo, "ICX_\u00c4B") == "icx_\u00e4b", "a plain capital folds")
    check(catalog.fold_name(DOC, up, "o'brien") == "O'BRIEN", "an apostrophe in a plain name")
    # An unknown case, a case that is no text and a name that is no text are errors.
    for case in ("MIXEDCASE", None, 5):
        try:
            catalog.fold_name(DOC, case, "x")
            check(False, f"fold_name with the case {case!r} must raise")
        except catalog.CatalogError:
            check(True, "an unknown identifier_case is an error")
    print("  ok t_fold_keeps_a_character_with_no_single_character_form")


def t_the_fold_is_data():
    """A row of identifier_folds changes the fold with no code change."""
    import copy
    doc = copy.deepcopy(DOC)
    check(catalog.fold_name(doc, "UPPERCASE", "abc") == "ABC", "the file row folds to upper")
    doc["identifier_folds"]["rows"][0]["fold"] = "lower"
    check(catalog.fold_name(doc, "UPPERCASE", "ABC") == "abc", "a changed row changes the fold")
    doc["identifier_folds"]["rows"][0]["is_active"] = False
    try:
        catalog.fold_name(doc, "UPPERCASE", "abc")
        check(False, "an inactive row must not fold")
    except catalog.CatalogError:
        check(True, "an inactive row is no fold")
    doc["identifier_folds"]["rows"].append(dict(doc["identifier_folds"]["rows"][0], is_active=True,
                                                rule_order=5, fold="upper"))
    check(catalog.fold_name(doc, "UPPERCASE", "abc") == "ABC", "a new row with a lower rule_order wins")
    bad = copy.deepcopy(DOC)
    bad["identifier_folds"]["rows"][0]["fold"] = "title"
    try:
        catalog.fold_name(bad, "UPPERCASE", "abc")
        check(False, "an unknown fold must raise")
    except catalog.CatalogError:
        check(True, "an unknown fold is an error")
    print("  ok t_the_fold_is_data")


async def amain():
    t_the_file()
    t_a_null_literal_or_identifier_is_an_error()
    print("  ok t_a_null_literal_or_identifier_is_an_error")
    for t in (t_lists_give_the_recorded_rows, t_ddl_is_the_text_of_the_gate_reader,
              t_values_and_identifiers_are_safe, t_a_failed_read_raises, t_ddl_guards,
              t_extension_list_functions, t_extension_external_table_ddl, t_extension_export_ddl, t_untrusted_catalog_text,
              t_names_fold_like_sql_does, t_names_export_ddl_folds,
              t_names_a_lowercase_server_and_an_unknown_case):
        await with_conn(t)
    t_extension_export_order_is_data()
    t_fold_keeps_a_character_with_no_single_character_form()
    t_the_fold_is_data()


def main():
    asyncio.run(amain())
    print(f"catalog_1011_test: {checks} checks passed")


if __name__ == "__main__":
    main()
