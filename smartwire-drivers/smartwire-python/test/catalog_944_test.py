"""Offline: the catalog API and the DDL reconstruction (issue #944).

smartwire.catalog reads every query and every DDL rule from its copy of
catalog-queries.json. These tests replay catalog rows that were recorded
on NPS 11.2 (catalog_944_rows.json) through a connection that answers
only the exact SQL text and values that the file gives for a recorded
call, and they send the built SQL through the REAL driver to a scripted
server. No appliance is necessary.

Each guard has a test here that fails when the guard is removed:
a failed read never reads as an empty list, a missing object is an
error, a name never leaves its quotes, a value is never put into the SQL
text, and the DDL rules refuse what they cannot render.

Run: python3 test/catalog_944_test.py
"""
import copy
import json
import os
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(ROOT, "packaging"))
from transactions_146_test import FakeNps, _connection  # noqa: E402
import catalog_queries as gate  # noqa: E402  (the reference reader, #943)
import smartwire  # noqa: E402
from smartwire import catalog, core  # noqa: E402

MASTER = os.path.join(ROOT, "smartwire-drivers", "catalog-queries.json")
COPY = os.path.join(HERE, "..", "driver-src", "smartwire",
                    "catalog-queries.json")
with open(os.path.join(HERE, "catalog_944_rows.json"), encoding="utf8") as _f:
    RECORDED = json.load(_f)["calls"]
VERSION = (11, 2, 1, 10)
S = "ADMIN"
ARGS = "(INTEGER, CHARACTER VARYING(20))"


class ReplayCursor(object):
    def __init__(self, conn):
        self.conn = conn
        self.description = None
        self._rows = None
        self.closed = False

    def execute(self, sql, args=None):
        self.conn.executed.append((sql, list(args or [])))
        if self.conn.fail is not None:
            raise self.conn.fail
        columns, rows = self.conn.answer(sql, list(args or []))
        if self.conn.no_result_set:
            return
        self.description = [(c.upper(), 25, None, None, None, None, None)
                            for c in columns]
        self._rows = [tuple(r[c] for c in columns) for r in rows]

    def fetchall(self):
        return list(self._rows)

    def close(self):
        self.closed = True


class ReplayConnection(object):
    """Answers a statement only when its SQL text and values are exactly
    what the catalog file gives for a recorded call. Every other
    statement is an error, as an unknown statement is on a server."""

    def __init__(self, calls=None, doc=None):
        self.calls = copy.deepcopy(RECORDED if calls is None else calls)
        if not any(c["key"] == "identifier_case" for c in self.calls):
            # Every named function reads the identifier_case once.
            self.calls.append({"key": "identifier_case", "params": {},
                               "rows": [{"identifier_case": "UPPERCASE"}]})
        self.doc = doc or catalog.document()
        self.executed = []
        self.cursors = []
        self.fail = None
        self.no_result_set = False
        self.rename = {}        # result column -> other name

    def cursor(self):
        cur = ReplayCursor(self)
        self.cursors.append(cur)
        return cur

    def answer(self, sql, args):
        for call in self.calls:
            row = catalog._query_row(self.doc, call["key"], VERSION)
            if (sql, args) == tuple(catalog.build(row, call["params"])):
                columns = [self.rename.get(c, c) for c in row["columns"]]
                rows = [{self.rename.get(k, k): v for k, v in r.items()}
                        for r in call["rows"]]
                return columns, rows
        raise core.ProgrammingError("the replay has no answer for: %s %r"
                                    % (sql, args))

    def rows(self, key, **params):
        for call in self.calls:
            if call["key"] == key and call["params"] == params:
                return call["rows"]
        raise KeyError((key, params))


def expect(kind, call, text=None):
    try:
        got = call()
    except kind as exc:
        if text is not None:
            assert text in str(exc), "%r is not in %r" % (text, str(exc))
        return exc
    except Exception as exc:
        raise AssertionError("%s, not %s: %s" % (type(exc).__name__,
                                                 kind.__name__, exc))
    raise AssertionError("no %s; result %r" % (kind.__name__, got))


# ---------------------------------------------------------------- the file

def test_shipped_file_is_the_master_and_is_packaged():
    with open(MASTER, "rb") as a, open(COPY, "rb") as b:
        assert a.read() == b.read(), (
            "driver-src/smartwire/catalog-queries.json differs from "
            "smartwire-drivers/catalog-queries.json: copy it again")
    with open(os.path.join(HERE, "..", "driver-src", "setup.py")) as f:
        assert '"catalog-queries.json"' in f.read(), (
            "setup.py does not package catalog-queries.json")
    assert gate.validate(catalog.document()) == []
    print("ok   #944 the shipped catalog-queries.json equals the master, "
          "is valid and is package data")


def test_module_holds_no_sql():
    """Every query is data: the module text has no catalog view name."""
    with open(catalog.__file__.replace(".pyc", ".py"), encoding="utf8") as f:
        code = f.read().split('"""', 2)[2]      # after the module docstring
    for word in ("_v_table", "_v_view ", "_v_relation", "_v_database",
                 "_v_procedure", "_v_sequence", "_v_synonym", "SELECT ",
                 "CREATE TABLE", "DISTRIBUTE ON"):
        assert word not in code, "catalog.py holds %r" % word
    print("ok   #944 catalog.py holds no catalog SQL and no DDL text")


def test_unsupported_or_damaged_file_is_refused(tmp=None):
    import tempfile
    doc = json.load(open(COPY, encoding="utf8"))
    cases = {"version 2": lambda d: d.update(version=2),
             "no queries": lambda d: d.update(queries=[]),
             "view with SQL": lambda d: d["queries"][2].update(
                 view="_v_schema; DROP TABLE x"),
             "unknown param kind": lambda d: d["queries"][2]["params"][0]
             .update(kind="raw"),
             "no terminator": lambda d: d["ddl"].update(
                 statement_terminator="")}
    with tempfile.TemporaryDirectory() as folder:
        path = os.path.join(folder, "catalog-queries.json")
        for name, damage in cases.items():
            bad = copy.deepcopy(doc)
            damage(bad)
            with open(path, "w", encoding="utf8") as f:
                json.dump(bad, f)
            expect(catalog.CatalogError, lambda: catalog.document(path))
        with open(path, "w") as f:
            f.write("{not json")
        expect(catalog.CatalogError, lambda: catalog.document(path))
        expect(catalog.CatalogError,
               lambda: catalog.document(os.path.join(folder, "none.json")))
    print("ok   #944 a file of another version, a damaged file and a "
          "missing file raise CatalogError")


# ---------------------------------------------------------------- SQL

def test_build_equals_the_reference_reader():
    """The driver and the gate reader give the same SQL and values for
    every recorded call."""
    doc = catalog.document()
    for call in RECORDED:
        row = catalog._query_row(doc, call["key"], VERSION)
        assert tuple(catalog.build(row, call["params"])) \
            == tuple(gate.build(gate.query(doc, call["key"], VERSION),
                                call["params"])), call["key"]
    print("ok   #944 build() equals the reference reader for %d recorded "
          "calls" % len(RECORDED))


def test_values_are_bound_and_identifiers_are_quoted():
    doc = catalog.document()
    row = catalog._query_row(doc, "columns", VERSION)
    hostile = "T' OR '1'='1"
    sql, values = catalog.build(row, {"schema": S, "relation": hostile,
                                      "database": 'D"B'})
    assert hostile not in sql and values == [S, hostile], (sql, values)
    assert 'FROM "D""B".._v_relation_column' in sql, sql
    assert sql.count("?") == 2
    # One pass: a name that looks like a placeholder stays a name.
    seq = catalog._query_row(doc, "sequence_attributes", VERSION)
    sql, values = catalog.build(seq, {"database": "{IDENT:schema}",
                                      "schema": ":x", "sequence": "?"})
    assert 'FROM "{IDENT:schema}".":x"."?"' in sql and values == [], sql
    print("ok   #944 a value is a bound parameter, an identifier is quoted "
          "with \" doubled, and a placeholder text in a name stays a name")


def test_parameter_guards():
    doc = catalog.document()
    tables = catalog._query_row(doc, "tables", VERSION)
    columns = catalog._query_row(doc, "columns", VERSION)
    seq = catalog._query_row(doc, "sequence_attributes", VERSION)
    # None takes the default, never a NULL bind.
    sql, values = catalog.build(tables, {"schema_pattern": None})
    assert values == ["%", "%", "%", 200000], values
    E = catalog.CatalogError
    expect(E, lambda: catalog.build(columns, {"schema": S}), "relation")
    expect(E, lambda: catalog.build(columns, {"schema": S, "relation": None}))
    expect(E, lambda: catalog.build(columns, {"schema": S, "relation": "T",
                                              "table": "T"}), "table")
    expect(E, lambda: catalog.build(columns, {"schema": S, "relation": 5}))
    expect(E, lambda: catalog.build(columns, {"schema": S,
                                              "relation": b"T"}))
    expect(E, lambda: catalog.build(columns, {"schema": S,
                                              "relation": "T\x00"}))
    expect(E, lambda: catalog.build(columns, {"schema": S, "relation": "T",
                                              "database": ""}), "empty")
    expect(E, lambda: catalog.build(columns, {"schema": S, "relation": "T",
                                              "database": "A\x00B"}))
    expect(E, lambda: catalog.build(tables, {"min_objid": "0"}))
    expect(E, lambda: catalog.build(tables, {"min_objid": True}))
    expect(E, lambda: catalog.build(seq, {"schema": S, "sequence": "Q"}),
           "database")
    # A damaged row must not put a value into the SQL text, and must not
    # bind an identifier.
    raw = dict(copy.deepcopy(columns),
               sql="SELECT 1 FROM {FROM} WHERE name = {IDENT:relation}")
    expect(E, lambda: catalog.build(raw, {"schema": S, "relation": "T"}),
           "not an identifier")
    raw = dict(copy.deepcopy(columns), sql="SELECT 1 FROM {FROM} t "
               "WHERE schema = :schema AND name = :relation AND d = :database")
    expect(E, lambda: catalog.build(raw, {"schema": S, "relation": "T",
                                          "database": "D"}), ":database")
    expect(E, lambda: catalog.build(dict(raw, sql="SELECT :nothere"), {}))
    for bad in (None, 5, "", "A\x00"):
        expect(E, lambda: catalog.quote_identifier(bad))
    assert catalog.quote_identifier('a"b') == '"a""b"'
    assert catalog.escape_like("A_B%C\\D") == "A\\_B\\%C\\\\D"
    print("ok   #944 None takes the default; a missing, unknown, empty, "
          "NUL or wrongly typed parameter raises before any SQL")


def test_row_selection_by_version_and_rule_order():
    doc = copy.deepcopy(catalog.document())
    base = [r for r in doc["queries"] if r["key"] == "tables"][0]
    old = dict(copy.deepcopy(base), rule_order=5, max_nps="7.2",
               sql=base["sql"].replace("ORDER BY", "/* old */ ORDER BY"))
    off = dict(copy.deepcopy(base), rule_order=1, is_active=False,
               sql="SELECT 1")
    doc["queries"] += [old, off]
    pick = catalog._query_row
    assert "/* old */" in pick(doc, "tables", (7, 2, 1, 11))["sql"]
    assert "/* old */" not in pick(doc, "tables", (11, 2, 1, 10))["sql"]
    base["min_nps"] = "11.2"
    old["is_active"] = False
    expect(catalog.CatalogError, lambda: pick(doc, "tables", (7, 2, 1, 11)),
           "no active row")
    expect(catalog.CatalogError, lambda: pick(doc, "no_such_key", VERSION))
    assert catalog.parse_version("Release 7.2.1.11-P2 [Build 7]") \
        == (7, 2, 1, 11)
    expect(catalog.CatalogError, lambda: catalog.parse_version("no number"))
    print("ok   #944 the first active row in rule_order for the server "
          "version wins; no row is an error")


def test_every_nps_11_release_takes_the_row_of_11_2():
    # Owner rule: NPS 11.0 to 11.3 are one version. A row that names a minor
    # release would refuse an 11.x server with "no active row".
    doc = catalog.document()
    v112 = (11, 2, 1, 10)
    for v in ((11, 0, 0), (11, 1, 0, 0), (11, 3, 0), (11, 3, 2, 1)):
        for key in sorted({r["key"] for r in doc["queries"]}):
            assert catalog._query_row(doc, key, v) \
                is catalog._query_row(doc, key, v112), (key, v)
        for kind in sorted({o["object"] for o in doc["ddl"]["objects"]}):
            assert catalog._ddl_object(doc, kind, v) \
                is catalog._ddl_object(doc, kind, v112), (kind, v)
    assert catalog._query_row(doc, "external_table", (11, 0, 0))["min_nps"] == "11"
    print("ok   catalog: NPS 11.0, 11.1 and 11.3 take the row of 11.2 for "
          "every query and DDL object")


# ---------------------------------------------------------------- reading

def test_list_functions_replay():
    c = ReplayConnection()
    like = catalog.escape_like
    assert [r["database"] for r in catalog.databases(c, "TESTDB")] \
        == ["TESTDB"]
    assert [r["schema"] for r in catalog.schemas(c, like(S))] == [S]
    names = [r["tablename"] for r in
             catalog.tables(c, "I944%", schema_pattern=like(S))]
    assert sorted(names) == ["I944 Q-T", "I944_EXT", "I944_Mixed",
                             "I944_PARENT", "I944_R", "I944_T"], names
    assert [r["viewname"] for r in
            catalog.views(c, "I944%", schema_pattern=like(S))] \
        == ["I944_V", "I944_vMixed"]
    assert [r["arguments"] for r in
            catalog.procedures(c, "I944%", schema_pattern=like(S))] == [ARGS]
    assert [r["refobjname"] for r in
            catalog.synonyms(c, "I944%", schema_pattern=like(S))] == ["I944_T"]
    assert [r["seqname"] for r in
            catalog.sequences(c, "I944%", schema_pattern=like(S))] \
        == ["I944_SEQ"]
    cols = catalog.columns(c, "I944_T", S)
    assert [r["attname"] for r in cols] == ["ID", "CUST", "AMT", "CREATED",
                                            "PID", "NOTE"]
    assert set(cols[0]) == set(catalog._query_row(
        catalog.document(), "columns", VERSION)["columns"])
    keys = catalog.keys(c, "I944_T", S)
    assert [r["attname"] for r in keys["primary_key"]] == ["ID", "CUST"]
    assert [r["attname"] for r in keys["unique_keys"]] == ["AMT", "CREATED"]
    assert [r["pkrelation"] for r in keys["foreign_keys"]] == ["I944_PARENT"]
    assert [r["constraintname"] for r in keys["referencing_keys"]] \
        == ["i944_mixed_fk", "i944_mixed_fk"]
    assert catalog.keys(c, "I944_R", S) == {
        "primary_key": [], "unique_keys": [], "foreign_keys": [],
        "referencing_keys": []}
    assert all(cur.closed for cur in c.cursors), "a cursor stayed open"
    print("ok   #944 databases, schemas, tables, views, columns, keys, "
          "procedures, synonyms and sequences return the recorded rows")


def test_include_system_sets_the_minimum_to_zero():
    c = ReplayConnection(calls=[])
    for call in (lambda: catalog.views(c, include_system=True),
                 lambda: catalog.tables(c, include_system=True),
                 lambda: catalog.schemas(c, include_system=True),
                 lambda: catalog.sequences(c, include_system=True)):
        c.executed[:] = []
        setattr(c, catalog._VERSION_ATTR, VERSION)
        expect(core.ProgrammingError, call)
        assert c.executed[-1][1][-1] == 0, c.executed[-1]
    print("ok   #944 include_system=True binds the minimum object id 0")


def test_failed_read_raises_and_is_never_an_empty_list():
    c = ReplayConnection()
    setattr(c, catalog._VERSION_ATTR, VERSION)
    c.fail = core.OperationalError("ERROR:  Permission denied")
    for call in (lambda: catalog.tables(c), lambda: catalog.databases(c),
                 lambda: catalog.columns(c, "I944_T", S),
                 lambda: catalog.keys(c, "I944_T", S),
                 lambda: catalog.ddl(c, "table", "I944_T", S)):
        expect(core.OperationalError, call, "Permission denied")
    assert all(cur.closed for cur in c.cursors), "a cursor stayed open"
    # The version read fails too: no default version is assumed.
    c2 = ReplayConnection()
    c2.fail = core.OperationalError("ERROR:  no version")
    expect(core.OperationalError, lambda: catalog.tables(c2))
    print("ok   #944 a failed catalog read raises the driver error in "
          "every function; the cursor is closed")


def test_missing_object_is_an_error():
    c = ReplayConnection()
    empty = [dict(key=k, params=dict(schema=S, relation="NONE"), rows=[])
             for k in ("columns", "table", "primary_key")]
    empty.append(dict(key="view", params=dict(schema=S, view="NONE"),
                      rows=[]))
    c.calls += empty
    nf = catalog.ObjectNotFoundError
    expect(nf, lambda: catalog.columns(c, "NONE", S), "no such object")
    # keys(): the key queries give no row for a missing table too; the
    # table lookup makes that an error.
    expect(nf, lambda: catalog.keys(c, "NONE", S))
    expect(nf, lambda: catalog.ddl(c, "table", "NONE", S))
    expect(nf, lambda: catalog.ddl(c, "view", "NONE", S))
    assert issubclass(nf, catalog.CatalogError)
    assert issubclass(catalog.CatalogError, smartwire.Error)
    print("ok   #944 columns(), keys() and ddl() of a missing object raise "
          "ObjectNotFoundError")


def test_other_result_columns_are_refused():
    c = ReplayConnection()
    c.rename = {"attname": "column_name"}
    expect(catalog.CatalogError, lambda: catalog.columns(c, "I944_T", S),
           "columns")
    c = ReplayConnection()
    setattr(c, catalog._VERSION_ATTR, VERSION)
    c.no_result_set = True
    expect(catalog.CatalogError,
           lambda: catalog.columns(c, "I944_T", S), "no result set")
    print("ok   #944 a result whose columns differ from the file is "
          "refused, never mapped by position")


def test_server_version_is_read_once():
    c = ReplayConnection()
    assert catalog.server_version(c) == VERSION
    catalog.tables(c, "I944%", schema_pattern=catalog.escape_like(S))
    catalog.server_version(c)
    assert sum(1 for sql, _ in c.executed if "version()" in sql) == 1, \
        c.executed
    c2 = ReplayConnection(calls=[dict(key="nps_version", params={},
                                      rows=[{"version": None}])])
    expect(catalog.CatalogError, lambda: catalog.server_version(c2))
    c3 = ReplayConnection(calls=[dict(key="nps_version", params={}, rows=[])])
    expect(catalog.CatalogError, lambda: catalog.server_version(c3), "0 ")
    print("ok   #944 the server version is read once for each connection; "
          "an empty version is an error")


# ---------------------------------------------------------------- DDL

def _reference_ddl(c, kind, params):
    doc = catalog.document()

    def fetch(key, query_params):
        row = gate.query(doc, key, VERSION)
        sql, values = gate.build(row, query_params)
        return c.answer(sql, values)[1]
    return gate.render_ddl(doc, kind, VERSION, params, fetch)


def test_ddl_equals_the_reference_renderer():
    c = ReplayConnection()
    plan = [("table", n, dict(schema=S, relation=n), {})
            for n in ("I944_PARENT", "I944_R", "I944_T", "I944_Mixed",
                      "I944 Q-T")]
    plan += [("view", "I944_V", dict(schema=S, view="I944_V"), {}),
             ("view", "I944_vMixed", dict(schema=S, view="I944_vMixed"), {}),
             ("procedure", "I944_P", dict(schema=S, procedure="I944_P",
                                          arguments=ARGS),
              dict(arguments=ARGS)),
             ("sequence", "I944_SEQ", dict(database="TESTDB", schema=S,
                                           sequence="I944_SEQ"),
              dict(database="TESTDB")),
             ("synonym", "I944_S", dict(schema=S, synonym="I944_S"), {})]
    for kind, name, params, more in plan:
        # A plain name folds to upper case; the recorded objects have mixed
        # case, so the name goes in double quotes.
        got = catalog.ddl_statements(
            c, kind, '"%s"' % name.replace('"', '""'), S, **more)
        assert got == _reference_ddl(c, kind, params), (kind, name, got)
        assert all(s.rstrip().endswith(";") for s in got), got
    print("ok   #944 ddl_statements() equals the reference renderer for "
          "%d objects" % len(plan))


def test_table_ddl_text():
    c = ReplayConnection()
    text = catalog.ddl(c, "table", "I944_T", S)
    want = '''CREATE TABLE "ADMIN"."I944_T"
(
    "ID" INTEGER NOT NULL,
    "CUST" CHARACTER VARYING(20) DEFAULT 'x'::"NVARCHAR" NOT NULL,
    "AMT" NUMERIC(12,3) DEFAULT 0,
    "CREATED" TIMESTAMP DEFAULT NOW(),
    "PID" INTEGER,
    "NOTE" NATIONAL CHARACTER VARYING(30),
    CONSTRAINT "I944_T_PK" PRIMARY KEY ("ID", "CUST"),
    CONSTRAINT "I944_T_UQ" UNIQUE ("AMT", "CREATED"),
    CONSTRAINT "I944_T_FK" FOREIGN KEY ("PID") REFERENCES "ADMIN"."I944_PARENT" ("ID") ON UPDATE NO ACTION ON DELETE CASCADE
)
DISTRIBUTE ON ("CUST", "ID")
ORGANIZE ON ("CREATED", "AMT");
COMMENT ON TABLE "ADMIN"."I944_T" IS 'issue 944 table';
COMMENT ON COLUMN "ADMIN"."I944_T"."CUST" IS 'customer''s name';'''
    assert text == want, text
    assert catalog.ddl(c, "TABLE", "I944_R", S).endswith(
        "DISTRIBUTE ON RANDOM;")
    seq = catalog.ddl(c, "sequence", "I944_SEQ", S, database="TESTDB")
    assert seq == ('CREATE SEQUENCE "ADMIN"."I944_SEQ" AS BIGINT START WITH 5 '
                   'INCREMENT BY 3 MINVALUE 1 MAXVALUE 1000 CYCLE;'), seq
    proc = catalog.ddl_statements(c, "procedure", "I944_P", S, arguments=ARGS)
    assert proc[0].startswith('CREATE OR REPLACE PROCEDURE "ADMIN"."I944_P"'
                              + ARGS + "\nRETURNS INTEGER\nEXECUTE AS CALLER")
    assert "RETURN n + 1;" in proc[0] and proc[0].endswith("END_PROC;")
    assert proc[1] == ('COMMENT ON PROCEDURE "ADMIN"."I944_P"' + ARGS
                       + " IS 'issue 944 procedure';")
    print("ok   #944 the DDL text of a table (keys, DEFAULT 0, comment with "
          "a quote), a sequence and a procedure")


def test_ddl_guards():
    E = catalog.CatalogError
    c = ReplayConnection()
    # The table rule refuses an external table, with the reason of the
    # row. The other sources of the rule answer as for a plain table.
    ext = ReplayConnection()
    for call in list(ext.calls):
        if call["params"] == dict(schema=S, relation="I944_R") \
                and call["key"] != "table":
            ext.calls.append(dict(call, params=dict(schema=S,
                                                    relation="I944_EXT")))
    expect(E, lambda: catalog.ddl(ext, "table", "I944_EXT", S), "EXTERNAL")
    # Two object rows must not give the DDL of one of them.
    two = ReplayConnection()
    for call in two.calls:
        if call["key"] == "table" and call["params"].get("relation") \
                == "I944_R":
            call["rows"] = call["rows"] * 2
    expect(E, lambda: catalog.ddl(two, "table", "I944_R", S), "2 object rows")
    # A sequence with a type that the file does not know.
    odd = ReplayConnection()
    for call in odd.calls:
        if call["key"] == "sequence_attributes":
            call["rows"][0]["data_type"] = None
    expect(E, lambda: catalog.ddl(odd, "sequence", "I944_SEQ", S,
                                  database="TESTDB"), "DATATYPE")
    # A materialized view, a system view and a management view are in _v_view
    # for an ADMIN user (live 2026-12-13). The view rule must refuse them: no
    # CREATE VIEW for an object that is not a plain view.
    for objtype in ("MATERIALIZED VIEW", "SYSTEM VIEW", "MANAGEMENT VIEW"):
        mat = ReplayConnection()
        mat.rows("view", schema=S, view="I944_V")[0]["objtype"] = objtype
        expect(E, lambda: catalog.ddl(mat, "view", "I944_V", S),
               "not rendered as CREATE VIEW")
    # A NULL in a {field:literal} or {field:ident} placeholder is an error:
    # never the text 'None', never an empty literal.
    for spec, text in ((":literal", "a literal"), (":ident", "an identifier")):
        doc = copy.deepcopy(catalog.document())
        rule = [o for o in doc["ddl"]["objects"] if o["object"] == "view"][0]
        del rule["clauses"]["comment"]["if_set"]
        rule["clauses"]["comment"]["template"] = (
            "COMMENT ON VIEW {schema:ident} IS {description%s}" % spec)
        nul = ReplayConnection(doc=doc)
        nul.rows("view", schema=S, view="I944_V")[0]["description"] = None
        expect(E, lambda: catalog._render(
            doc, "view", VERSION, dict(schema=S, view="I944_V"),
            lambda key, p: catalog._fetch(nul, doc, key, VERSION, p)),
            "description' is NULL and cannot be " + text)
    expect(E, lambda: catalog.ddl(c, "index", "X", S), "no active row")
    expect(E, lambda: catalog.ddl(c, None, "X", S))
    expect(E, lambda: catalog.ddl(c, "procedure", "I944_P", S), "arguments")
    expect(E, lambda: catalog.ddl(c, "table", "I944_T", S, arguments="()"),
           "no parameter")
    expect(E, lambda: catalog.ddl(c, "sequence", "I944_SEQ", S), "database")
    expect(E, lambda: catalog.ddl(c, "table", None, S))
    # A comment with a NUL cannot be written as a literal.
    nul = ReplayConnection()
    nul.rows("table", schema=S, relation="I944_T")[0]["description"] = "a\x00b"
    expect(E, lambda: catalog.ddl(nul, "table", "I944_T", S), "NUL")
    assert set(catalog.DDL_KINDS) == {"table", "external_table", "view",
                                      "procedure", "synonym", "sequence"}
    print("ok   #944 the DDL guards: external table, two object rows, an "
          "unknown sequence type, an unknown kind, missing parameters")


def test_ddl_quotes_hostile_names_and_comments():
    c = ReplayConnection()
    table = c.rows("table", schema=S, relation="I944_R")[0]
    table["tablename"] = 'R"; DROP TABLE X; --'
    table["description"] = "it's; DROP TABLE Y"
    c.rows("columns", schema=S, relation="I944_R")[0]["attname"] = 'x"y'
    got = catalog.ddl_statements(c, "table", "I944_R", S)
    assert got[0].startswith('CREATE TABLE "ADMIN"."R""; DROP TABLE X; --"\n'
                             '(\n    "x""y" INTEGER'), got[0]
    assert got[1] == ('COMMENT ON TABLE "ADMIN"."R""; DROP TABLE X; --" IS '
                      "'it''s; DROP TABLE Y';"), got[1]
    assert len(got) == 2
    print("ok   #944 a quote in a name or in a comment is doubled in the DDL")


def _with(key, field, value, **params):
    """A replay in which one catalog field of one recorded row is other
    text, as when another user owns the object."""
    c = ReplayConnection()
    rows = c.rows(key, **params)
    for row in rows:
        if field in row and (row[field] is not None or len(rows) == 1):
            row[field] = value
            break
    else:
        raise AssertionError("no row to change")
    return c


def test_untrusted_catalog_text_is_data_or_is_refused():
    """A column default, a view definition and a procedure body are raw
    catalog text of an object that another user can own. The text must
    stay inside its statement, or the DDL is refused."""
    E = catalog.CatalogError
    T = dict(schema=S, relation="I944_T")

    def table(default):
        return catalog.ddl_statements(_with("columns", "coldefault", default,
                                            **T), "table", "I944_T", S)

    def view(definition):
        return catalog.ddl_statements(
            _with("view", "definition", definition, schema=S, view="I944_V"),
            "view", "I944_V", S)

    def proc(body):
        return catalog.ddl_statements(
            _with("procedure_definition", "proceduresource", body, schema=S,
                  procedure="I944_P", arguments=ARGS),
            "procedure", "I944_P", S, arguments=ARGS)

    # Data stays data: ', \ and ; inside a literal, a quoted name or a
    # comment that ends.
    quoted = "'it''s \\ ; x'::\"NVARCHAR\""
    assert (' DEFAULT ' + quoted + ' NOT NULL') in table(quoted)[0]
    assert 'DEFAULT "a;b"(1)' in table('"a;b"(1)')[0]
    assert "DEFAULT 1 /* ; */ + 2" in table("1 /* ; */ + 2")[0]
    assert "DEFAULT 1 -- ;\n + 2" in table("1 -- ;\n + 2")[0]
    text = "SELECT ID FROM ADMIN.I944_T WHERE (CUST <> 'a''b\\ ;c');"
    got = view(text)
    assert got[0].endswith("AS\n" + text) and len(got) == 2, got
    assert view(text[:-1])[0].endswith("c');"), "the terminator is added"
    body = "\nBEGIN\n  RETURN 'x;y';  -- end; proc\nEND;\n"
    assert ("BEGIN_PROC" + body + "END_PROC;") in proc(body)[0]

    # A ';' outside a literal would start a second statement.
    expect(E, lambda: table("0; DROP TABLE X"), "';'")
    expect(E, lambda: table("0;"), "';'")
    expect(E, lambda: view("SELECT 1; DROP TABLE X;"), "';'")
    expect(E, lambda: view("SELECT 1;;"), "';'")
    # A literal, a quoted name or a comment that does not end would take
    # the rest of the DDL with it.
    expect(E, lambda: table("'abc"), "not complete")
    expect(E, lambda: table('"abc'), "not complete")
    expect(E, lambda: table("0 /* x"), "not complete")
    expect(E, lambda: table("0 -- x"), "comment")
    expect(E, lambda: view("SELECT 1 -- x"), "comment")
    expect(E, lambda: view("SELECT 'a"), "not complete")
    expect(E, lambda: table("0\x00"), "NUL")
    # The closing word ends a procedure body early, in any case and place.
    for bad in ("\nBEGIN RETURN 1; END;\nEND_PROC; DROP TABLE X; "
                "BEGIN_PROC\n", "\n-- end_proc\n", "\nx := 'End_Proc';\n"):
        expect(E, lambda: proc(bad), "END_PROC")
    expect(E, lambda: proc("\nBEGIN\x00END;"), "NUL")
    # A rule that adds text after a definition with a final ';' would
    # make a second statement: refused.
    doc = copy.deepcopy(catalog.document())
    rule = [o for o in doc["ddl"]["objects"] if o["object"] == "view"][0]
    rule["clauses"]["tail"] = {"template": " WITH NO DATA"}
    rule["clause_order"].insert(1, "tail")
    c = ReplayConnection(doc=doc)
    expect(E, lambda: catalog._render(
        doc, "view", VERSION, dict(schema=S, view="I944_V"),
        lambda key, p: catalog._fetch(c, doc, key, VERSION, p)),
        "after the end")
    # Only a fragment that ends its statement may end with ';'.
    expect(E, lambda: catalog.ddl_statements(
        _with("procedure_definition", "returns", "INTEGER;", schema=S,
              procedure="I944_P", arguments=ARGS),
        "procedure", "I944_P", S, arguments=ARGS), "';'")
    doc = copy.deepcopy(catalog.document())
    rule = [o for o in doc["ddl"]["objects"] if o["object"] == "table"][0]
    rule["clauses"]["close"]["template"] = "\n)\n{description}"
    c = ReplayConnection(doc=doc)
    c.rows("table", schema=S, relation="I944_T")[0]["description"] = "x;"
    expect(E, lambda: catalog._render(
        doc, "table", VERSION, dict(schema=S, relation="I944_T"),
        lambda key, p: catalog._fetch(c, doc, key, VERSION, p)), "';'")
    # The other raw fields have the same rule (a type text, RETURNS).
    expect(E, lambda: catalog.ddl_statements(
        _with("columns", "format_type", "INTEGER); DROP TABLE X; --", **T),
        "table", "I944_T", S))
    expect(E, lambda: catalog.ddl_statements(
        _with("procedure_definition", "returns", "INTEGER; DROP TABLE X",
              schema=S, procedure="I944_P", arguments=ARGS),
        "procedure", "I944_P", S, arguments=ARGS), "';'")
    print("ok   #944 untrusted catalog text: ', \\ and ; in a literal stay "
          "data; a top-level ';', text that does not end, and END_PROC in "
          "a body are refused")


def test_a_rule_row_changes_the_ddl_with_no_code_change():
    """The rules are data: a new row of a higher priority changes the
    text."""
    doc = copy.deepcopy(catalog.document())
    base = [o for o in doc["ddl"]["objects"] if o["object"] == "synonym"][0]
    new = dict(copy.deepcopy(base), rule_order=1)
    new["clauses"]["create"]["template"] = \
        "CREATE SYNONYM {synonym_name:ident} FOR {refobjname:ident}"
    doc["ddl"]["objects"].append(new)
    c = ReplayConnection(doc=doc)

    def fetch(key, params):
        return catalog._fetch(c, doc, key, VERSION, params)
    got = catalog._render(doc, "synonym", VERSION,
                          dict(schema=S, synonym="I944_S"), fetch)
    assert got == ['CREATE SYNONYM "I944_S" FOR "I944_T";'], got
    print("ok   #944 a new DDL rule row changes the DDL with no code change")


# ---------------------------------------------------------------- catalog extension
# (smartwire-drivers-program/CATALOG-AND-LOAD.md sections 3 to 5)

def _replay(calls):
    conn = ReplayConnection(calls=calls)
    setattr(conn, catalog._VERSION_ATTR, VERSION)
    return conn


def _row_of(key, **values):
    """A result row with every column of the query, NULL where not given."""
    row = {c: None for c in catalog._query_row(catalog.document(), key,
                                               VERSION)["columns"]}
    row.update(values)
    return row


def test_new_list_functions_run_the_file_sql():
    """Each named function sends exactly the SQL and values of its row in
    the file, with its own filter parameters, and gives the rows back."""
    cases = [
        ("table_sizes", lambda c: catalog.table_sizes(c, "T%", schema_pattern=S),
         {"schema_pattern": S, "table_pattern": "T%"}),
        ("sessions", lambda c: catalog.sessions(c, user_pattern="U1"),
         {"user_pattern": "U1"}),
        ("running_queries", lambda c: catalog.running_queries(c), {}),
        ("query_history", lambda c: catalog.query_history(
            c, user_pattern="U1", database_pattern="DB1"),
         {"user_pattern": "U1", "database_pattern": "DB1"}),
        ("users", lambda c: catalog.users(c, "U%"), {"user_pattern": "U%"}),
        ("groups", lambda c: catalog.groups(c), {}),
        ("group_members", lambda c: catalog.group_members(c, "G1", "U1"),
         {"group_pattern": "G1", "user_pattern": "U1"}),
        ("functions", lambda c: catalog.functions(c, "F%", include_system=True),
         {"function_pattern": "F%", "min_objid": 0}),
        ("aggregates", lambda c: catalog.aggregates(c, "A%", database="DB2"),
         {"aggregate_pattern": "A%", "database": "DB2"}),
        ("objects", lambda c: catalog.objects(c, "O%", objtype_pattern="VIEW"),
         {"object_pattern": "O%", "objtype_pattern": "VIEW"}),
        ("external_table", lambda c: catalog.external_table(c, "E1", S),
         {"schema": S, "relation": "E1"}),
        ("plain_views", lambda c: catalog.plain_views(c, "V%",
                                                      schema_pattern=S),
         {"view_pattern": "V%", "schema_pattern": S}),
    ]
    for key, call, params in cases:
        rows = [_row_of(key)]
        conn = _replay([{"key": key, "params": params, "rows": rows}])
        assert call(conn) == rows, key
        sql, values = gate.build(gate.query(catalog.document(), key, VERSION),
                                 params)
        executed = [e for e in conn.executed
                    if e[0] != "SELECT identifier_case"]
        assert executed == [(sql, values)], (key, conn.executed)
    # No such external table: ObjectNotFoundError, never an empty list.
    conn = _replay([{"key": "external_table",
                     "params": {"schema": S, "relation": "NONE"}, "rows": []}])
    expect(catalog.ObjectNotFoundError,
           lambda: catalog.external_table(conn, "NONE", S))
    # An empty answer of a list is a valid answer.
    conn = _replay([{"key": "running_queries", "params": {}, "rows": []}])
    assert catalog.running_queries(conn) == []
    print("ok   catalog extension: the 11 list functions and external_table "
          "run the SQL of the file and give its rows")


_EXT = dict(database="DB1", schema=S, tablename="E1", description="ext",
            dataobject="/tmp/e1.dat", delim="\t", escape="\\", nullvalue="",
            nullvalue_given=True, quotedvalue="NO", maxerrors=0,
            datestyle="YMD", datedelim="", timestyle="24HOUR", timedelim=":",
            datetimedelim=" ", meridiandelim=" ", boolstyle="1_0",
            encoding="INTERNAL", logdir="/tmp", socketbufsize=8388608,
            fillrecord=True, recorddelim="\\r\\n", recorddelim_given=True,
            format="TEXT", compress="FALSE", other_options="NONE",
            dataobject_quote="NO")
_EXT_COLS = [{"attnum": 1, "attname": "ID", "format_type": "INTEGER",
              "attnotnull": True, "coldefault": None, "description": None}]


def _ext_calls(**change):
    params = {"database": "DB1", "schema": S, "relation": "E1"}
    return [{"key": "external_table", "params": params,
             "rows": [_row_of("external_table", **dict(_EXT, **change))]},
            {"key": "columns", "params": params,
             "rows": [_row_of("columns", **c) for c in _EXT_COLS]}]


def test_external_table_ddl_equals_the_reference():
    calls = _ext_calls()
    got = catalog.ddl_statements(_replay(calls), "external_table", "E1", S,
                                 database="DB1")
    rows = {c["key"]: c["rows"] for c in calls}
    ref = gate.render_ddl(catalog.document(), "external_table", VERSION,
                          {"database": "DB1", "schema": S, "relation": "E1"},
                          lambda k, p: rows[k])
    assert got == ref, (got, ref)
    text = got[0]
    for part in ("DATAOBJECT ('/tmp/e1.dat')", "DELIMITER '\t'",
                 "NULLVALUE ''", "MAXERRORS 0", "DATEDELIM ''",
                 "FILLRECORD TRUE", "RECORDDELIM '\\r\\n'"):
        assert part in text, (part, text)
    assert "TRUNCSTRING" not in text and "REMOTESOURCE" not in text, text
    assert got[1] == """COMMENT ON TABLE "ADMIN"."E1" IS 'ext';""", got
    assert "external_table" in catalog.DDL_KINDS
    print("ok   catalog extension: the external table DDL equals the "
          "reference reader; '' and 0 render, NULL options do not")


def test_external_table_guards_refuse():
    for change, text in (({"format": "FIXED"}, "format is 'FIXED'"),
                         ({"compress": "TRUE"}, "compress is 'TRUE'"),
                         ({"other_options": "SET"}, "other_options is"),
                         ({"dataobject_quote": "YES"}, "dataobject_quote is")):
        conn = _replay(_ext_calls(**change))
        expect(catalog.CatalogError, lambda: catalog.ddl_statements(
            conn, "external_table", "E1", S, database="DB1"), text)
    print("ok   catalog extension: each guard of the external table rule "
          "refuses (fixed, compressed, unrendered option, quote in path)")


def _schema_call(name="MY_S", found="MY_S"):
    """The schema_check call of the export; found None gives no row."""
    return {"key": "schemas",
            "params": {"schema_pattern": name.replace("_", "\\_"),
                       "min_schemaid": 0},
            "rows": [] if found is None else
            [_row_of("schemas", database="DB1", schema=found)]}


def _view_export_calls():
    lst = [_row_of("plain_views", database="DB1", schema="MY_S", viewname=n,
                   objtype="VIEW", objid=o)
           for n, o in (("VA", 12), ("VB", 11))]
    calls = [_schema_call(),
             {"key": "plain_views", "params": {"schema_pattern": "MY\\_S"},
              "rows": lst}]
    for n, src in (("VA", "VB"), ("VB", "T")):
        calls.append({"key": "view",
                      "params": {"database": "DB1", "schema": "MY_S", "view": n},
                      "rows": [_row_of("view", database="DB1", schema="MY_S",
                                       viewname=n, objtype="VIEW",
                                       definition="SELECT ID FROM %s;" % src)]})
    return calls


def test_export_ddl():
    """The public call: the schema goes to the LIKE parameter escaped, the
    views come in OBJID order, and the result equals the reference."""
    calls = _view_export_calls()
    conn = _replay(calls)
    got = catalog.export_ddl(conn, "MY_S", objects=["view"])
    assert got == ['CREATE OR REPLACE VIEW "MY_S"."VB" AS\nSELECT ID FROM T;',
                   'CREATE OR REPLACE VIEW "MY_S"."VA" AS\nSELECT ID FROM VB;'
                   ], got
    rows = {}
    for c in calls:
        rows[(c["key"], c["params"].get("view"))] = c["rows"]
    ref = gate.export_ddl(catalog.document(), VERSION, "MY_S",
                          lambda k, p: rows[(k, p.get("view"))],
                          objects=["view"])
    assert got == ref, (got, ref)
    E = catalog.CatalogError
    expect(E, lambda: catalog.export_ddl(conn, ""), "schema")
    expect(E, lambda: catalog.export_ddl(conn, "MY_S", objects="view"),
           "list")
    expect(E, lambda: catalog.export_ddl(conn, "MY_S",
                                         objects=["view", "index"]), "index")
    # An empty filter is a caller error, not an empty schema.
    expect(E, lambda: catalog.export_ddl(conn, "MY_S", objects=[]),
           "objects is empty")
    # Kinds fold to lower case.
    assert catalog.export_ddl(_replay(_view_export_calls()), "MY_S",
                              objects=["VIEW"]) == got
    # A schema that does not exist raises ObjectNotFoundError, never [].
    missing = _replay([_schema_call("NO_S", None)])
    expect(catalog.ObjectNotFoundError,
           lambda: catalog.export_ddl(missing, "NO_S"), "no such schema")
    assert [e[0] for e in missing.executed].count(
        "SELECT identifier_case") == 1, missing.executed
    assert len(missing.executed) == 2, missing.executed
    # A name in the wrong case: a LIKE that ignored case would give MY_S,
    # and the exact compare still refuses.
    expect(catalog.ObjectNotFoundError,
           lambda: catalog.export_ddl(_replay([_schema_call("my_s")]),
                                      '"my_s"'), "no such schema")
    # A plain name folds: my_s exports MY_S.
    assert catalog.export_ddl(_replay(_view_export_calls()), "my_s",
                              objects=["view"]) == got
    # An existing schema with no view is an empty export.
    empty = _replay([_schema_call(),
                     {"key": "plain_views",
                      "params": {"schema_pattern": "MY\\_S"}, "rows": []}])
    assert catalog.export_ddl(empty, "MY_S", objects=["view"]) == []
    # A view that is gone between the list and its DDL stops the export and
    # names the view: a skip would give a schema with a hole.
    calls = _view_export_calls()
    calls[2]["rows"] = []
    expect(catalog.ObjectNotFoundError,
           lambda: catalog.export_ddl(_replay(calls), "MY_S",
                                      objects=["view"]), "view='VA'")
    # A guard stops the export and names the object.
    ext = _ext_calls(format="FIXED")
    for c in ext:
        c["params"] = dict(c["params"], schema="MY_S")
    ext.append(_schema_call())
    ext.append({"key": "tables",
                "params": {"schema_pattern": "MY\\_S",
                           "objtype_pattern": "EXTERNAL TABLE"},
                "rows": [_row_of("tables", database="DB1", schema="MY_S",
                                 tablename="E1", objtype="EXTERNAL TABLE",
                                 objid=8)]})
    expect(E, lambda: catalog.export_ddl(_replay(ext), "MY_S",
                                         objects=["external_table"]),
           "DDL export of external_table")
    print("ok   catalog extension: export_ddl orders by the file, escapes "
          "the schema, equals the reference and stops at a refused or "
          "missing object")


# ---------------------------------------------------------------- the wire

class CatalogNps(FakeNps):
    """FakeNps plus one answer of several text columns for a statement
    that starts with SELECT DATABASE."""

    answer = ((), ())

    def _run(self, stmt):
        if stmt.strip().lower().startswith("select database"):
            names, rows = self.answer
            body = struct.pack("!h", len(names))
            for name in names:
                body += name + b"\x00" + struct.pack("!ihic", 25, 4, -1,
                                                     b"\x00")
            self._frame(b"T", body)
            for row in rows:
                data = bytes([sum(0x80 >> i for i in range(len(row)))])
                for value in row:
                    data += struct.pack("!i", len(value) + 4) + value
                self._frame(b"D", data)
            self._tag("SELECT %d" % len(rows))
            return True
        return FakeNps._run(self, stmt)


def test_names_fold_like_sql_does():
    """A plain name folds to the identifier_case of the server; a name in
    double quotes keeps its case ("" is one quote); a LIKE pattern follows
    the same rule; an unknown identifier_case is an error."""
    # UPPERCASE: a plain lower-case name finds the UPPER object.
    c = ReplayConnection()
    got = catalog.columns(c, "i944_t", "admin")
    assert got == c.rows("columns", schema="ADMIN", relation="I944_T")
    # A quoted name keeps its case; the plain schema folds.
    got = catalog.columns(c, '"I944_Mixed"', "admin")
    assert got == c.rows("columns", schema="ADMIN", relation="I944_Mixed")
    # "" is one quote and a quoted name keeps blanks and hyphens.
    assert catalog.fold_name(catalog.document(), "UPPERCASE",
                             '"a""b c-d"') == 'a"b c-d'
    # A LIKE pattern: plain folds, quoted keeps; '\_' stays.
    pat = _replay([{"key": "tables", "params": {
        "schema_pattern": "ADMIN", "table_pattern": "I944\\_%",
        "min_objid": 200000}, "rows": []}])
    assert catalog.tables(pat, "i944\\_%", schema_pattern="admin") == []
    # A number, an object type and the arguments of a procedure stay.
    assert catalog._fold_params(c, dict(min_objid=5, objtype_pattern="view",
                                        arguments="(integer)")) == dict(
        min_objid=5, objtype_pattern="view", arguments="(integer)")
    # A LOWERCASE server folds to lower case.
    low = _replay([
        {"key": "identifier_case", "params": {},
         "rows": [{"identifier_case": "LOWERCASE"}]},
        {"key": "columns", "params": {"schema": "admin", "relation": "t"},
         "rows": [_row_of("columns", attname="x")]}])
    assert catalog.columns(low, "T", "ADMIN")[0]["attname"] == "x"
    # An unknown identifier_case is an error and sends no catalog query.
    odd = _replay([
        {"key": "identifier_case", "params": {},
         "rows": [{"identifier_case": "MIXEDCASE"}]}])
    expect(catalog.CatalogError, lambda: catalog.columns(odd, "t", "admin"),
           "no active identifier_folds row")
    assert not any("_v_relation_column" in sql for sql, _ in odd.executed), \
        odd.executed
    # A quoted name that is not complete is an error.
    for bad in ('"abc', '"a"b"', '"'):
        expect(catalog.CatalogError,
               lambda: catalog.fold_name(catalog.document(), "UPPERCASE", bad),
               "not complete")
    print("ok   names fold like SQL: plain folds, quoted keeps, a LOWERCASE "
          "server folds to lower case, an unknown case is an error")


def test_fold_keeps_a_character_with_no_single_character_form():
    """NPS folds each character on its own: it stores icx_stra\u00dfe as
    ICX_STRA\u00dfE (live 7.2 and 11.2), while str.upper() on the whole
    text gives ICX_STRASSE. The lower case of a dotted capital I (two
    characters in Python) stays a capital. An apostrophe in a quoted name
    is a normal character."""
    doc = catalog.document()
    assert catalog.fold_name(doc, "UPPERCASE", "icx_stra\u00dfe") \
        == "ICX_STRA\u00dfE"
    assert catalog.fold_name(doc, "UPPERCASE", "\u00e4\u00f6\u00fc") \
        == "\u00c4\u00d6\u00dc"
    assert catalog.fold_name(doc, "LOWERCASE", "ICX_\u0130") \
        == "icx_\u0130"
    assert catalog.fold_name(doc, "LOWERCASE", "ICX_\u00c4B") \
        == "icx_\u00e4b"
    assert catalog.fold_name(doc, "UPPERCASE", '"O\'Brien"') == "O'Brien"
    assert catalog.fold_name(doc, "UPPERCASE", "o'brien") == "O'BRIEN"
    print("ok   fold keeps a character with no single-character form; "
          "'O'Brien' in quotes is O'Brien")


def test_through_the_real_driver():
    """The boundary with the driver: the values arrive as quoted literals,
    the '?' in a quoted database name is not a placeholder, and the rows
    come back as dicts."""
    srv = CatalogNps()
    srv.answer = ((b"DATABASE", b"SCHEMA", b"SEQNAME", b"OWNER", b"OBJID"),
                  ((b"D", b"S", b"Q1", b"O", b"1"),))
    c = _connection(srv, autocommit=True)
    setattr(c, catalog._VERSION_ATTR, VERSION)
    setattr(c, catalog._CASE_ATTR, "UPPERCASE")
    # Double quotes keep the case of the odd names ("" is one quote).
    rows = catalog.sequences(c, '"it\'s_%"', schema_pattern="S",
                             database='"odd?""db"')
    assert rows == [{"database": "D", "schema": "S", "seqname": "Q1",
                     "owner": "O", "objid": "1"}], rows
    # The driver first sends its describe form of a SELECT with
    # parameters ("... ANALYZE", every value NULL); then the statement.
    sent = [s for s in srv.sent if "_v_sequence" in s
            and not s.endswith(" ANALYZE")]
    assert len(sent) == 1, srv.sent
    assert 'FROM "odd?""db".._v_sequence' in sent[0], sent[0]
    assert "schema LIKE 'S' AND seqname LIKE 'it''s_%' AND objid >" \
        in sent[0] and sent[0].count("200000") == 1, sent[0]
    print("ok   #944 through the real driver: bound values are literals with "
          "'' doubled, a '?' in a quoted name is kept, rows are dicts")


if __name__ == "__main__":
    tests = [v for k, v in sorted(globals().items())
             if k.startswith("test_") and callable(v)]
    failed = 0
    for t in tests:
        try:
            t()
        except Exception as exc:  # report every test, then fail
            failed += 1
            print("FAIL %s: %s: %s" % (t.__name__, type(exc).__name__, exc))
    if failed:
        print("%d of %d #944 tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d #944 tests passed" % len(tests))
