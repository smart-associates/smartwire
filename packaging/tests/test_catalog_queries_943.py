"""Gate for smartwire-drivers/catalog-queries.json (#943).

The file holds the catalog queries and the DDL rules of every driver as data.
These tests check that the master file is valid, that every driver copy is
byte-equal to it, and that the reference reader follows the data: a new row
changes the result with no code change. The live proof is
testing/catalog_queries/catalog_queries_943_live.py.
"""
import copy
import json
import os
import shutil
import sys

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import catalog_queries as cq  # noqa: E402

V72 = "Release 7.2.1.11-P2 [Build 7]"
V112 = "Release 11.2.1.10 [Build 300]"


@pytest.fixture
def doc():
    return cq.load()


# ---------------------------------------------------------------- the master and its copies

def test_master_is_valid(doc):
    assert cq.validate(doc) == []


def test_master_has_every_query_of_the_issue(doc):
    keys = {q["key"] for q in doc["queries"]}
    for key in ("databases", "schemas", "tables", "views", "columns", "distribution_columns",
                "organize_columns", "primary_key", "unique_keys", "foreign_keys", "procedures",
                "procedure_definition", "synonyms", "sequences", "sequence_attributes"):
        assert key in keys, key
    objects = {o["object"] for o in doc["ddl"]["objects"]}
    assert objects == {"table", "external_table", "view", "procedure", "synonym", "sequence"}


def test_every_tracked_copy_equals_the_master():
    bad = cq.differing_copies(cq.REPO_ROOT, cq.tracked_files())
    assert not bad, "copy %s from %s again" % (", ".join(bad), cq.MASTER_REL)


def _tree(tmp_path, copies):
    root = tmp_path / "repo"
    (root / "smartwire-drivers").mkdir(parents=True)
    shutil.copy(cq.MASTER, root / cq.MASTER_REL)
    rels = [cq.MASTER_REL]
    for rel, data in copies.items():
        (root / rel).parent.mkdir(parents=True, exist_ok=True)
        (root / rel).write_bytes(data)
        rels.append(rel)
    return str(root), rels


def test_gate_passes_with_no_copy(tmp_path):
    root, rels = _tree(tmp_path, {})
    assert cq.differing_copies(root, rels) == []


def test_gate_passes_with_an_equal_copy(tmp_path):
    with open(cq.MASTER, "rb") as handle:
        master = handle.read()
    root, rels = _tree(tmp_path, {"smartwire-drivers/smartwire-go/catalog-queries.json": master})
    assert cq.differing_copies(root, rels) == []


def test_gate_fires_on_a_copy_that_differs(tmp_path):
    with open(cq.MASTER, "rb") as handle:
        master = handle.read()
    rel = "smartwire-drivers/smartwire-go/catalog-queries.json"
    # One changed byte (a space at the end) is enough to fail.
    root, rels = _tree(tmp_path, {rel: master + b" ",
                                  "smartwire-drivers/smartwire-rust/catalog-queries.json": master})
    assert cq.differing_copies(root, rels) == [rel]


def test_cli_fails_on_an_invalid_file(tmp_path, doc):
    bad = copy.deepcopy(doc)
    bad["queries"][0]["sql"] += " WHERE x = :nobody"
    path = tmp_path / "catalog-queries.json"
    path.write_text(json.dumps(bad))
    assert cq.main(["--file", str(path)]) == 1


# ---------------------------------------------------------------- the reader follows the data

def _write(tmp_path, data):
    path = tmp_path / "catalog-queries.json"
    path.write_text(json.dumps(data, indent=2))
    return cq.load(str(path))


def test_an_inserted_row_wins_with_no_code_change(tmp_path, doc):
    data = copy.deepcopy(doc)
    row = copy.deepcopy(cq.query(data, "tables", V112))
    row.update(rule_order=5, min_nps="11.2", sql=row["sql"].replace("ORDER BY", "AND 1=1 ORDER BY"),
               source="test row")
    data["queries"].append(row)
    loaded = _write(tmp_path, data)
    assert cq.validate(loaded) == []
    # 11.2 takes the new row (rule_order 5 comes first); 7.2 is outside its range.
    assert "AND 1=1" in cq.build(cq.query(loaded, "tables", V112), {})[0]
    assert "AND 1=1" not in cq.build(cq.query(loaded, "tables", V72), {})[0]


def test_a_new_key_is_usable_with_no_code_change(tmp_path, doc):
    data = copy.deepcopy(doc)
    data["queries"].append({
        "key": "external_tables", "rule_order": 10, "is_active": True, "status": "enabled",
        "min_nps": "7.2", "max_nps": None, "view": "_v_external", "xdb_view": None, "empty_means": "empty",
        "sql": "SELECT tablename FROM {FROM} WHERE tablename LIKE :table_pattern",
        "params": [{"name": "table_pattern", "kind": "like", "required": False, "default": "%"}],
        "columns": ["tablename"], "used_by": [], "source": "test row", "first_seen": "2026-12-11",
        "last_confirmed": None, "reason_excluded": None, "notes": ""})
    loaded = _write(tmp_path, data)
    assert cq.validate(loaded) == []
    assert cq.build(cq.query(loaded, "external_tables", V72), {}) == (
        "SELECT tablename FROM _v_external WHERE tablename LIKE ?", ["%"])


def test_an_inactive_row_is_skipped(tmp_path, doc):
    data = copy.deepcopy(doc)
    for row in data["queries"]:
        if row["key"] == "views":
            row.update(is_active=False, status="disabled", reason_excluded="test")
    loaded = _write(tmp_path, data)
    with pytest.raises(cq.CatalogError):
        cq.query(loaded, "views", V112)


def test_version_ranges():
    rows = [{"key": "k", "rule_order": 10, "is_active": True, "min_nps": "7.2", "max_nps": "7.2", "id": "old"},
            {"key": "k", "rule_order": 20, "is_active": True, "min_nps": "11", "max_nps": None, "id": "new"}]
    d = {"queries": rows}
    assert cq.query(d, "k", V72)["id"] == "old"        # max_nps 7.2 holds 7.2.1.11
    assert cq.query(d, "k", V112)["id"] == "new"
    with pytest.raises(cq.CatalogError):
        cq.query(d, "k", "Release 9.0.0")


# ---------------------------------------------------------------- building SQL

def test_build_binds_named_values_in_order(doc):
    sql, values = cq.build(cq.query(doc, "foreign_keys", V72), {"schema": "ADMIN", "relation": "T"})
    assert sql.endswith("WHERE contype = 'f' AND schema = ? AND relation = ? ORDER BY constraintname, conseq")
    assert values == ["ADMIN", "T"]


def test_build_qualifies_the_view_with_the_database(doc):
    sql, _ = cq.build(cq.query(doc, "schemas", V72), {"database": 'my"db'})
    assert 'FROM "my""db".._v_schema WHERE' in sql


def test_build_keeps_casts_and_literals():
    row = {"key": "k", "view": None,
           "sql": "SELECT '0'::NUMERIC, ':notaparam', \"a:b\" FROM t WHERE x = :x AND y = :x",
           "params": [{"name": "x", "kind": "value", "required": True, "default": None}]}
    assert cq.build(row, {"x": 1}) == (
        "SELECT '0'::NUMERIC, ':notaparam', \"a:b\" FROM t WHERE x = ? AND y = ?", [1, 1])


def test_build_takes_the_default_for_none(doc):
    # JDBC and SQLAlchemy pass None for "any schema". A NULL bind gave
    # "schema LIKE NULL" and "objid > NULL": zero rows, read as "no tables".
    sql, values = cq.build(cq.query(doc, "tables", V72),
                           {"schema_pattern": None, "table_pattern": None, "min_objid": None, "database": None})
    assert values == ["%", "%", "%", 200000]
    assert "FROM _v_table WHERE" in sql


def test_build_refuses_an_empty_database(doc):
    # "" must not silently mean "the current database".
    with pytest.raises(cq.CatalogError, match="empty"):
        cq.build(cq.query(doc, "tables", V72), {"database": ""})


def test_build_fills_placeholders_in_one_pass(doc):
    # A database name that looks like a placeholder stays inside its quotes:
    # the schema value must not escape into the SQL.
    evil = 'x" FROM t; DROP TABLE y; --'
    sql, values = cq.build(cq.query(doc, "sequence_attributes", V72),
                           {"database": "{IDENT:schema}", "schema": evil, "sequence": "S"})
    assert sql.endswith('FROM "{IDENT:schema}"."x"" FROM t; DROP TABLE y; --"."S"')
    sql, _ = cq.build(cq.query(doc, "tables", V72), {"database": "{IDENT:schema}"})
    assert 'FROM "{IDENT:schema}".._v_table WHERE' in sql


def test_build_names_a_second_view_with_the_database(doc):
    sql, values = cq.build(cq.query(doc, "organize_columns", V112),
                           {"database": "DB", "schema": "ADMIN", "relation": "T"})
    assert 'FROM "DB".._v_table_organize_column o JOIN "DB".._v_table t ON t.objid = o.objid' in sql
    assert values == ["ADMIN", "T"]


def test_system_object_filters_are_parameters(doc):
    for key, name in (("schemas", "min_schemaid"), ("table", "min_objid"), ("sequences", "min_objid"),
                      ("tables", "min_objid"), ("views", "min_objid")):
        p = {x["name"]: x for x in cq.query(doc, key, V72)["params"]}[name]
        assert p["kind"] == "int" and p["default"] == 200000, key


def test_parameter_contract_is_data(doc):
    pc = doc["parameter_contract"]
    assert pc["identifier_case"] == "stored" and pc["like_escape"] == "\\"
    assert pc["null_means_default"] is True
    for row in doc["queries"]:
        exact = any(p["kind"] == "value" for p in row["params"])
        assert not (exact and row["xdb_view"]), row["key"]
    for key in ("table", "view", "columns", "procedure_definition", "synonym", "sequence_attributes"):
        assert cq.query(doc, key, V72)["empty_means"] == "not_found", key


def test_check_rows_refuses_not_found(doc):
    with pytest.raises(cq.CatalogError, match="no such object"):
        cq.check_rows(cq.query(doc, "table", V72), [])
    assert cq.check_rows(cq.query(doc, "primary_key", V72), []) == []


def test_build_refuses_a_missing_required_value(doc):
    with pytest.raises(cq.CatalogError, match="relation"):
        cq.build(cq.query(doc, "columns", V72), {"schema": "ADMIN"})


def test_build_refuses_an_unknown_parameter(doc):
    with pytest.raises(cq.CatalogError, match="tabel"):
        cq.build(cq.query(doc, "tables", V72), {"tabel": "T"})


def test_build_quotes_identifiers(doc):
    sql, values = cq.build(cq.query(doc, "sequence_attributes", V112),
                           {"database": "DB", "schema": "ADMIN", "sequence": 'S"1'})
    assert sql.endswith('FROM "DB"."ADMIN"."S""1"') and values == []


# ---------------------------------------------------------------- validation fires

@pytest.mark.parametrize("change, text", [
    (lambda d: d["queries"][1].update(sql=d["queries"][1]["sql"] + " AND x = :ghost"), ":ghost"),
    (lambda d: d["queries"][1].update(is_active=False, status="disabled"), "reason_excluded"),
    (lambda d: d["queries"].append(copy.deepcopy(d["queries"][1])), "not unique"),
    (lambda d: d["queries"][1].update(min_nps="seven"), "min_nps"),
    (lambda d: d["queries"][2].update(view=None), "{FROM}"),
    (lambda d: d["ddl"]["objects"][0]["clause_order"].append("nothing"), "unknown clause"),
    (lambda d: d["ddl"]["objects"][0]["sources"].update(x="no_such_key"), "unknown query"),
    (lambda d: d["ddl"]["objects"][0]["clauses"]["create"].update(colour="red"), "unknown fields"),
    (lambda d: d["queries"][4].update(xdb_view="_v_table_xdb"), "xdb_view"),
    (lambda d: d["queries"][4].pop("empty_means"), "empty_means"),
    (lambda d: d["ddl"]["objects"][0]["guards"].append({"field": "objtype"}), "guard"),
    (lambda d: d["parameter_contract"].pop("like_escape"), "parameter_contract"),
])
def test_validate_fires(doc, change, text):
    bad = copy.deepcopy(doc)
    change(bad)
    errors = cq.validate(bad)
    assert any(text in e for e in errors), errors


# ---------------------------------------------------------------- DDL rendering (rows as read live)

def _fake_catalog():
    """Catalog rows as the live run read them on 7.2 and 11.2, with neutral names."""
    t = {"database": "DB1", "schema": "ADMIN", "tablename": "T", "objtype": "TABLE", "owner": "U1",
         "description": None, "objid": 300001}
    col = lambda n, a, f, nn, d=None, desc=None: {  # noqa: E731
        "attnum": n, "attname": a, "format_type": f, "attnotnull": nn, "coldefault": d, "description": desc}
    rows = {
        ("table", "T"): [dict(t, description="it's T")],
        ("columns", "T"): [col(1, "ID", "INTEGER", True), col(2, "CUST", "CHARACTER VARYING(20)", True,
                                                             "'x'::\"NVARCHAR\"", "customer"),
                           col(3, "AMT", "NUMERIC(12,3)", False, "0"), col(4, "PID", "INTEGER", False)],
        ("primary_key", "T"): [{"constraintname": "T_PK", "attname": "ID"},
                               {"constraintname": "T_PK", "attname": "CUST"}],
        ("unique_keys", "T"): [{"constraintname": "T_UQ", "attname": "AMT"}],
        ("foreign_keys", "T"): [{"constraintname": "T_FK", "attname": "PID", "pkschema": "ADMIN",
                                 "pkrelation": "P", "pkattname": "ID", "updt_type": "NO ACTION",
                                 "del_type": "CASCADE"}],
        ("distribution_columns", "T"): [{"attname": "CUST"}, {"attname": "ID"}],
        ("organize_columns", "T"): [{"attname": "AMT"}],
        ("table", "R"): [dict(t, tablename="R")],
        ("columns", "R"): [col(1, "X", "INTEGER", "f")],
        ("table", "EXT"): [dict(t, tablename="EXT", objtype="EXTERNAL TABLE")],
        ("columns", "EXT"): [col(1, "X", "INTEGER", False)],
        ("table", "TMP"): [dict(t, tablename="TMP", objtype="TEMP TABLE")],
        ("columns", "TMP"): [col(1, "X", "INTEGER", False)],
        ("table", "NOCOLS"): [dict(t, tablename="NOCOLS")],
        ("table", "TWICE"): [dict(t, tablename="TWICE"), dict(t, tablename="TWICE", database="DB2")],
        ("columns", "TWICE"): [col(1, "X", "INTEGER", False)],
    }

    def fetch(key, params):
        return rows.get((key, params.get("relation")), [])
    return fetch


def test_render_table_ddl(doc):
    stmts = cq.render_ddl(doc, "table", V112, {"schema": "ADMIN", "relation": "T"}, _fake_catalog())
    assert stmts == [
        'CREATE TABLE "ADMIN"."T"\n(\n'
        '    "ID" INTEGER NOT NULL,\n'
        '    "CUST" CHARACTER VARYING(20) DEFAULT \'x\'::"NVARCHAR" NOT NULL,\n'
        # DEFAULT 0 stays: '0' is set, although it is not true (the live round trip found it).
        '    "AMT" NUMERIC(12,3) DEFAULT 0,\n'
        '    "PID" INTEGER,\n'
        '    CONSTRAINT "T_PK" PRIMARY KEY ("ID", "CUST"),\n'
        '    CONSTRAINT "T_UQ" UNIQUE ("AMT"),\n'
        '    CONSTRAINT "T_FK" FOREIGN KEY ("PID") REFERENCES "ADMIN"."P" ("ID") ON UPDATE NO ACTION ON DELETE CASCADE\n'
        ')\nDISTRIBUTE ON ("CUST", "ID")\nORGANIZE ON ("AMT");',
        'COMMENT ON TABLE "ADMIN"."T" IS \'it\'\'s T\';',
        'COMMENT ON COLUMN "ADMIN"."T"."CUST" IS \'customer\';',
    ]


def test_render_random_table_and_text_false(doc):
    stmts = cq.render_ddl(doc, "table", V72, {"schema": "ADMIN", "relation": "R"}, _fake_catalog())
    # "f" is the text form of a false BOOLEAN: no NOT NULL.
    assert stmts == ['CREATE TABLE "ADMIN"."R"\n(\n    "X" INTEGER\n)\nDISTRIBUTE ON RANDOM;']


def test_render_refuses_a_missing_object(doc):
    with pytest.raises(cq.CatalogError, match="no table"):
        cq.render_ddl(doc, "table", V72, {"schema": "ADMIN", "relation": "NONE"}, _fake_catalog())


@pytest.mark.parametrize("relation, text", [
    ("EXT", "EXTERNAL TABLE"),   # would render a permanent table with DISTRIBUTE ON RANDOM
    ("TMP", "TEMP TABLE"),
    ("NOCOLS", "no such object"),  # would render "(\n\n)"
    ("TWICE", "2 object rows"),   # would take the first database's row
])
def test_render_table_refuses(doc, relation, text):
    with pytest.raises(cq.CatalogError, match=text):
        cq.render_ddl(doc, "table", V112, {"schema": "ADMIN", "relation": relation}, _fake_catalog())


def test_render_view_keeps_one_terminator(doc):
    row = {"schema": "ADMIN", "viewname": "V", "description": None, "objtype": "VIEW",
           "definition": "SELECT T.\"ID\" FROM ADMIN.T WHERE (T.AMT > '0'::NUMERIC);"}
    stmts = cq.render_ddl(doc, "view", V72, {"schema": "ADMIN", "view": "V"}, lambda k, p: [row])
    assert stmts == ['CREATE OR REPLACE VIEW "ADMIN"."V" AS\n' + row["definition"]]


@pytest.mark.parametrize("objtype", ["MATERIALIZED VIEW", "SYSTEM VIEW", "MANAGEMENT VIEW", None])
def test_render_view_guard_refuses_a_view_that_is_not_plain(doc, objtype):
    # _v_view also lists a materialized, system and management view for an ADMIN user. The renderer must
    # refuse them, and give no CREATE VIEW (a NULL objtype is refused too: no guard passes on a missing value).
    row = {"schema": "ADMIN", "viewname": "M", "description": None, "objtype": objtype,
           "definition": "SELECT A FROM ADMIN.T;"}
    with pytest.raises(cq.CatalogError, match="not rendered as CREATE VIEW"):
        cq.render_ddl(doc, "view", V112, {"schema": "ADMIN", "view": "M"}, lambda k, p: [row])


@pytest.mark.parametrize("spec, text", [(":literal", "a literal"), (":ident", "an identifier")])
def test_render_refuses_a_null_in_a_literal_or_identifier_placeholder(doc, spec, text):
    # A NULL must never become the text 'None' in DDL. A rule that can meet a NULL uses if_set.
    rule = next(o for o in doc["ddl"]["objects"] if o["object"] == "view")
    del rule["clauses"]["comment"]["if_set"]
    rule["clauses"]["comment"]["template"] = "COMMENT ON VIEW {schema:ident} IS {description%s}" % spec
    row = {"schema": "ADMIN", "viewname": "V", "description": None, "objtype": "VIEW", "definition": "SELECT 1;"}
    with pytest.raises(cq.CatalogError, match="description' is NULL and cannot be " + text):
        cq.render_ddl(doc, "view", V72, {"schema": "ADMIN", "view": "V"}, lambda k, p: [row])


def test_render_procedure(doc):
    row = {"schema": "ADMIN", "procedure": "P", "arguments": "()", "returns": "INTEGER", "varargs": True,
           "executedasowner": True, "description": "", "proceduresource": "\nBEGIN\n RETURN 1;\nEND;\n"}
    stmts = cq.render_ddl(doc, "procedure", V112, {"schema": "ADMIN", "procedure": "P", "arguments": "()"},
                          lambda k, p: [row])
    assert stmts == ['CREATE OR REPLACE PROCEDURE "ADMIN"."P"(VARARGS)\nRETURNS INTEGER\nEXECUTE AS OWNER\n'
                     'LANGUAGE NZPLSQL AS\nBEGIN_PROC\nBEGIN\n RETURN 1;\nEND;\nEND_PROC;']


def test_render_sequence(doc):
    row = {"data_type": "BIGINT", "start_with": 5, "increment_by": 3, "min_value": 1, "max_value": 1000,
           "is_cycled": False}
    stmts = cq.render_ddl(doc, "sequence", V72, {"database": "DB1", "schema": "ADMIN", "sequence": "S"},
                          lambda k, p: [row])
    assert stmts == ['CREATE SEQUENCE "ADMIN"."S" AS BIGINT START WITH 5 INCREMENT BY 3 '
                     'MINVALUE 1 MAXVALUE 1000 NO CYCLE;']


def test_render_sequence_refuses_an_unknown_datatype(doc):
    # sequence_attributes gives a NULL DATA_TYPE for an OID it does not know;
    # the DDL must not read "AS  START WITH".
    row = {"data_type": None, "start_with": 5, "increment_by": 3, "min_value": 1, "max_value": 1000,
           "is_cycled": False}
    with pytest.raises(cq.CatalogError, match="data_type"):
        cq.render_ddl(doc, "sequence", V72, {"database": "DB1", "schema": "ADMIN", "sequence": "S"},
                      lambda k, p: [row])


def test_render_synonym(doc):
    row = {"schema": "ADMIN", "synonym_name": "S", "refdatabase": "DB1", "refschema": "ADMIN", "refobjname": 'T"1'}
    stmts = cq.render_ddl(doc, "synonym", V112, {"schema": "ADMIN", "synonym": "S"}, lambda k, p: [row])
    assert stmts == ['CREATE SYNONYM "ADMIN"."S" FOR "DB1"."ADMIN"."T""1";']


# ---------------------------------------------------------------- catalog extension (CATALOG-AND-LOAD.md 3 to 5)

NEW_KEYS = ("table_sizes", "sessions", "running_queries", "query_history", "users", "groups", "group_members",
            "functions", "aggregates", "objects", "external_table", "plain_views")


def test_master_has_every_query_of_the_extension(doc):
    keys = {q["key"] for q in doc["queries"]}
    assert set(NEW_KEYS) <= keys
    for key in NEW_KEYS:
        # Every row of every new key gives SQL for both lab versions.
        for v in (V72, V112):
            sql, _ = cq.build(cq.query(doc, key, v), {"schema": "S", "relation": "R"} if key == "external_table"
                              else {})
            assert sql.startswith("SELECT"), key


def test_masked_rows_stay_with_the_default_pattern(doc):
    # NPS gives a user without ADMIN the history rows of other users with QH_USER NULL (live).
    # "qh_user LIKE '%'" would drop them in silence: the filter must read COALESCE(qh_user, '').
    for key, cols in (("query_history", ("qh_user", "qh_database")), ("sessions", ("username", "dbname"))):
        sql = cq.query(doc, key, V112)["sql"]
        for c in cols:
            assert "COALESCE(%s, '') LIKE" % c in sql, (key, c)


def test_external_table_rows_by_version(doc):
    q72, q112 = cq.query(doc, "external_table", V72), cq.query(doc, "external_table", V112)
    # 7.2 has no CLOUD_CONNSTRING column and reads MAXERRORS 0 back as NULL (live).
    assert "cloud_connstring" not in q72["sql"] and "COALESCE(e.maxerrors, 0) AS maxerrors" in q72["sql"]
    assert "e.cloud_connstring IS NULL" in q112["sql"] and "COALESCE(e.maxerrors" not in q112["sql"]
    assert q72["columns"] == q112["columns"]
    for q in (q72, q112):
        # NPS reads DATEDELIM '' (and the other three) back as NULL, and fills the default when the option
        # is absent: NULL here means '', so the SQL must give ''. The default record delimiter (a newline)
        # must not come back as text, and '' must stay a given value.
        for c in ("datedelim", "timedelim", "datetimedelim", "meridiandelim"):
            assert "COALESCE(e.%s, '') AS %s" % (c, c) in q["sql"], c
        assert "CASE WHEN e.recorddelim = chr(10) THEN NULL ELSE e.recorddelim END AS recorddelim" in q["sql"]
        assert "e.nullvalue IS NOT NULL AS nullvalue_given" in q["sql"]
    sql, values = cq.build(q112, {"database": "DB1", "schema": "ADMIN", "relation": "E"})
    assert 'FROM "DB1".._v_external e JOIN "DB1".._v_extobject o' in sql and values == ["ADMIN", "E"]


def test_every_nps_11_release_takes_the_row_of_11_2(doc):
    # Owner rule: NPS 11.0, 11.1, 11.2 and 11.3 are one version. A row that names a minor
    # release would give an 11.x server "no active row", so every 11.x must get the row of 11.2.
    others = ("11.0.0", "11.1.0.0", "11.3.0", "11.3.2.1")
    for key in sorted({r["key"] for r in doc["queries"]}):
        ref = cq.query(doc, key, V112)
        for v in others:
            assert cq.query(doc, key, v) is ref, (key, v)
    for name in sorted({o["object"] for o in doc["ddl"]["objects"]}):
        ref = cq.ddl_object(doc, name, V112)
        for v in others:
            assert cq.ddl_object(doc, name, v) is ref, (name, v)
    for v in others:
        assert cq.export_rows(doc, v) == cq.export_rows(doc, V112), v
    # The rows of this extension: the external_table query has its own 11 row.
    assert cq.query(doc, "external_table", "11.0.0")["min_nps"] == "11"
    for row in doc["queries"] + doc["ddl"]["objects"] + doc["ddl"]["export"]["order"]:
        for bound in ("min_nps", "max_nps"):
            assert row[bound] is None or not row[bound].startswith("11."), (row.get("key", row.get("object")), bound)


# Rows of the external_table query as the live run read them (11.2), with neutral names.
EXT_ROW = {
    "database": "DB1", "schema": "ADMIN", "tablename": "E1", "description": "an external table",
    "dataobject": "/tmp/e1.dat", "delim": ";", "escape": "\\", "nullvalue": "N/A", "nullvalue_given": True,
    "quotedvalue": "DOUBLE", "requirequotes": True, "maxerrors": 7, "maxrows": 1000, "skiprows": 1,
    "fillrecord": True, "truncstring": True, "crinstring": True, "ctrlchars": True, "lfinstring": True,
    "ignorezero": True, "datestyle": "DMY", "datedelim": "/", "timestyle": "12HOUR", "timedelim": ".",
    "datetimedelim": "T", "meridiandelim": "_", "decimaldelim": ",", "boolstyle": "Y_N", "encoding": "INTERNAL",
    "y2base": 1950, "logdir": "/tmp", "remotesource": "ODBC", "socketbufsize": 65536, "includezeroseconds": True,
    "timeextrazeros": True, "disablenfc": True, "includeheader": True, "adjustdistzeroint": None,
    "recorddelim": None, "recorddelim_given": False, "format": "TEXT", "compress": "FALSE",
    "other_options": "NONE", "dataobject_quote": "NO"}
EXT_EMPTY = dict(
    {k: None for k in EXT_ROW}, database="DB1", schema="ADMIN", tablename="E2", dataobject="/tmp/e2.dat",
    delim="\t", nullvalue="", nullvalue_given=True, quotedvalue="SINGLE", maxerrors=0, datestyle="YMD",
    datedelim="", timestyle="24HOUR", timedelim="", datetimedelim="", meridiandelim="", boolstyle="1_0",
    encoding="UTF8", logdir="/tmp", socketbufsize=8388608, recorddelim="", recorddelim_given=True, format="TEXT",
    compress="FALSE", other_options="NONE", dataobject_quote="NO")
EXT_COLS = [{"attnum": 1, "attname": "ID", "format_type": "INTEGER", "attnotnull": True, "coldefault": None,
             "description": None},
            {"attnum": 2, "attname": "NAME", "format_type": "CHARACTER VARYING(20)", "attnotnull": False,
             "coldefault": None, "description": "the name's text"}]


def _ext_fetch(row):
    def fetch(key, params):
        return {"external_table": [row], "columns": EXT_COLS}[key]
    return fetch


def test_render_external_table_with_many_options(doc):
    stmts = cq.render_ddl(doc, "external_table", V112, {"schema": "ADMIN", "relation": "E1"}, _ext_fetch(EXT_ROW))
    assert stmts == [
        'CREATE EXTERNAL TABLE "ADMIN"."E1"\n(\n    "ID" INTEGER NOT NULL,\n    "NAME" CHARACTER VARYING(20)\n)\n'
        "USING\n(\n    DATAOBJECT ('/tmp/e1.dat')\n    DELIMITER ';'\n    ESCAPECHAR '\\'\n    NULLVALUE 'N/A'\n"
        "    QUOTEDVALUE 'DOUBLE'\n    REQUIREQUOTES TRUE\n    MAXERRORS 7\n    MAXROWS 1000\n    SKIPROWS 1\n"
        "    FILLRECORD TRUE\n    TRUNCSTRING TRUE\n    CRINSTRING TRUE\n    CTRLCHARS TRUE\n    LFINSTRING TRUE\n"
        "    IGNOREZERO TRUE\n    DATESTYLE 'DMY'\n    DATEDELIM '/'\n    TIMESTYLE '12HOUR'\n    TIMEDELIM '.'\n"
        "    DATETIMEDELIM 'T'\n    MERIDIANDELIM '_'\n    DECIMALDELIM ','\n    BOOLSTYLE 'Y_N'\n"
        "    ENCODING 'INTERNAL'\n    Y2BASE 1950\n    LOGDIR '/tmp'\n    REMOTESOURCE 'ODBC'\n"
        "    SOCKETBUFSIZE 65536\n    INCLUDEZEROSECONDS TRUE\n    TIMEEXTRAZEROS TRUE\n    DISABLENFC TRUE\n"
        "    INCLUDEHEADER TRUE\n    FORMAT 'TEXT'\n    COMPRESS 'FALSE'\n);",
        """COMMENT ON TABLE "ADMIN"."E1" IS 'an external table';""",
        """COMMENT ON COLUMN "ADMIN"."E1"."NAME" IS 'the name''s text';"""]


def test_render_external_table_keeps_empty_values(doc):
    # '' is a real value: NULLVALUE '', RECORDDELIM '' and the four delimiters must render, MAXERRORS 0 too.
    # A NULL BOOLEAN or a NULL optional value renders nothing.
    stmts = cq.render_ddl(doc, "external_table", V72, {"schema": "ADMIN", "relation": "E2"}, _ext_fetch(EXT_EMPTY))
    assert stmts == [
        'CREATE EXTERNAL TABLE "ADMIN"."E2"\n(\n    "ID" INTEGER NOT NULL,\n    "NAME" CHARACTER VARYING(20)\n)\n'
        "USING\n(\n    DATAOBJECT ('/tmp/e2.dat')\n    DELIMITER '\t'\n    NULLVALUE ''\n    QUOTEDVALUE 'SINGLE'\n"
        "    MAXERRORS 0\n    DATESTYLE 'YMD'\n    DATEDELIM ''\n    TIMESTYLE '24HOUR'\n    TIMEDELIM ''\n"
        "    DATETIMEDELIM ''\n    MERIDIANDELIM ''\n    BOOLSTYLE '1_0'\n    ENCODING 'UTF8'\n    LOGDIR '/tmp'\n"
        "    SOCKETBUFSIZE 8388608\n    RECORDDELIM ''\n    FORMAT 'TEXT'\n    COMPRESS 'FALSE'\n);",
        """COMMENT ON COLUMN "ADMIN"."E2"."NAME" IS 'the name''s text';"""]
    # The default record delimiter (a newline) reads as NULL and is not rendered.
    stmts = cq.render_ddl(doc, "external_table", V72, {"schema": "ADMIN", "relation": "E2"},
                          _ext_fetch(dict(EXT_EMPTY, recorddelim=None, recorddelim_given=False)))
    assert "RECORDDELIM" not in stmts[0]


@pytest.mark.parametrize("change, text", [
    ({"format": "FIXED"}, "format is 'FIXED'"),
    ({"format": "INTERNAL"}, "format is 'INTERNAL'"),
    ({"compress": "TRUE"}, "compress is 'TRUE'"),
    ({"other_options": "SET"}, "other_options is 'SET'"),
    ({"dataobject_quote": "YES"}, "dataobject_quote is 'YES'"),
])
def test_render_external_table_guards_fire(doc, change, text):
    # Each guard of the rule: the renderer refuses, and gives no DDL.
    with pytest.raises(cq.CatalogError, match=text):
        cq.render_ddl(doc, "external_table", V112, {"schema": "ADMIN", "relation": "E1"},
                      _ext_fetch(dict(EXT_ROW, **change)))


def test_render_external_table_refuses_a_missing_table(doc):
    with pytest.raises(cq.CatalogError, match="no such object"):
        cq.render_ddl(doc, "external_table", V112, {"schema": "ADMIN", "relation": "NONE"},
                      lambda k, p: cq.check_rows(cq.query(doc, k, V112), []))


# ---- DDL export

def _export_catalog():
    """List rows and DDL source rows of one schema MY_S, as the live run read them, with neutral names.
    Records each list call, so a test can check the parameters."""
    calls = []
    lists = {
        "sequences": [{"database": "DB1", "schema": "MY_S", "seqname": "Q", "owner": "U", "objid": 5}],
        # Name order and creation order differ: CHILD (objid 9) refers to PARENT (objid 7).
        "tables": {"TABLE": [{"database": "DB1", "schema": "MY_S", "tablename": "CHILD", "objtype": "TABLE",
                              "owner": "U", "description": None, "objid": 9},
                             {"database": "DB1", "schema": "MY_S", "tablename": "PARENT", "objtype": "TABLE",
                              "owner": "U", "description": None, "objid": 7}],
                   "EXTERNAL TABLE": [{"database": "DB1", "schema": "MY_S", "tablename": "E1",
                                       "objtype": "EXTERNAL TABLE", "owner": "U", "description": None,
                                       "objid": 8}]},
        "plain_views": [{"database": "DB1", "schema": "MY_S", "viewname": "VA", "objtype": "VIEW", "owner": "U",
                         "description": None, "objid": 12},
                        {"database": "DB1", "schema": "MY_S", "viewname": "VB", "objtype": "VIEW", "owner": "U",
                         "description": None, "objid": 11}],
        # schema_check: this fake LIKE ignores case, so only the exact compare refuses 'my_s'.
        "schemas": [{"database": "DB1", "schema": "MY_S", "owner": "U", "schemaid": 3}],
        "procedures": [{"database": "DB1", "schema": "MY_S", "procedure": "P", "arguments": "(INTEGER)",
                        "objid": 13}],
        "synonyms": [{"database": "DB1", "schema": "MY_S", "synonym_name": "SYN", "refdatabase": "DB1",
                      "refschema": "MY_S", "refobjname": "PARENT", "objid": 14}],
    }
    tab = lambda n: {"database": "DB1", "schema": "MY_S", "tablename": n, "objtype": "TABLE",  # noqa: E731
                     "description": None, "objid": 1}
    col = [{"attnum": 1, "attname": "ID", "format_type": "INTEGER", "attnotnull": True, "coldefault": None,
            "description": None}]
    ddl_rows = {
        ("sequence_attributes", "Q"): [{"sequence_name": "Q", "data_type": "INTEGER", "start_with": 1,
                                        "increment_by": 1, "min_value": 1, "max_value": 9, "is_cycled": False}],
        ("table", "CHILD"): [tab("CHILD")], ("table", "PARENT"): [tab("PARENT")],
        ("columns", "CHILD"): col, ("columns", "PARENT"): col, ("columns", "E1"): EXT_COLS,
        ("external_table", "E1"): [dict(EXT_ROW, schema="MY_S")],
        ("view", "VA"): [{"schema": "MY_S", "viewname": "VA", "description": None, "objtype": "VIEW",
                          "definition": "SELECT ID FROM MY_S.VB;"}],
        ("view", "VB"): [{"schema": "MY_S", "viewname": "VB", "description": None, "objtype": "VIEW",
                          "definition": "SELECT ID FROM MY_S.PARENT;"}],
        ("procedure_definition", "P"): [{"schema": "MY_S", "procedure": "P", "arguments": "(INTEGER)",
                                         "returns": "INTEGER", "varargs": False, "executedasowner": False,
                                         "description": None, "proceduresource": "\nBEGIN\n  RETURN 1;\nEND;\n"}],
        ("synonym", "SYN"): [{"schema": "MY_S", "synonym_name": "SYN", "refdatabase": "DB1", "refschema": "MY_S",
                              "refobjname": "PARENT"}],
    }

    def fetch(key, params):
        if key in lists:
            calls.append((key, dict(params)))
            got = lists[key]
            if key == "tables":
                return got[params["objtype_pattern"]]
            if key == "schemas":
                return [r for r in got if params.get("schema_pattern", "%").upper() in ("%", "MY\\_S")]
            return got
        name = params.get("relation") or params.get("view") or params.get("procedure") or params.get("synonym") \
            or params.get("sequence")
        return [] if key not in ("sequence_attributes", "table", "columns", "external_table", "view",
                                 "procedure_definition", "synonym") else ddl_rows.get((key, name), [])
    fetch.calls = calls
    return fetch


def _heads(stmts):
    first = [s.split("\n")[0].split(" IS ")[0] for s in stmts]
    return [f[:-3] if f.endswith(" AS") else f for f in first]


def test_export_order_and_parameters(doc):
    fetch = _export_catalog()
    stmts = cq.export_ddl(doc, V112, "MY_S", fetch)
    assert _heads(stmts) == [
        'CREATE SEQUENCE "MY_S"."Q" AS INTEGER START WITH 1 INCREMENT BY 1 MINVALUE 1 MAXVALUE 9 NO CYCLE;',
        'CREATE TABLE "MY_S"."PARENT"', 'CREATE TABLE "MY_S"."CHILD"',
        'CREATE EXTERNAL TABLE "MY_S"."E1"', 'COMMENT ON TABLE "MY_S"."E1"', 'COMMENT ON COLUMN "MY_S"."E1"."NAME"',
        'CREATE OR REPLACE VIEW "MY_S"."VB"', 'CREATE OR REPLACE VIEW "MY_S"."VA"',
        'CREATE OR REPLACE PROCEDURE "MY_S"."P"(INTEGER)', 'CREATE SYNONYM "MY_S"."SYN" FOR "DB1"."MY_S"."PARENT";']
    # The schema goes to a LIKE parameter escaped (MY_S must not match MYXS); no database means no database param.
    assert all(p["schema_pattern"] == "MY\\_S" and "database" not in p for _, p in fetch.calls), fetch.calls
    assert [p.get("objtype_pattern") for k, p in fetch.calls if k == "tables"] == ["TABLE", "EXTERNAL TABLE"]
    # With a database, every list query gets it.
    fetch = _export_catalog()
    cq.export_ddl(doc, V112, "MY_S", fetch, database="DB1")
    assert all(p["database"] == "DB1" for _, p in fetch.calls)


def test_export_objects_filter(doc):
    stmts = cq.export_ddl(doc, V72, "MY_S", _export_catalog(), objects=["view"])
    assert _heads(stmts) == ['CREATE OR REPLACE VIEW "MY_S"."VB"', 'CREATE OR REPLACE VIEW "MY_S"."VA"']
    with pytest.raises(cq.CatalogError, match="no active row for index"):
        cq.export_ddl(doc, V72, "MY_S", _export_catalog(), objects=["view", "index"])
    with pytest.raises(cq.CatalogError, match="needs a schema"):
        cq.export_ddl(doc, V72, "", _export_catalog())


def test_export_refuses_a_schema_that_does_not_exist(doc):
    fetch = _export_catalog()
    with pytest.raises(cq.CatalogError, match="no such schema"):
        cq.export_ddl(doc, V112, "NO_S", fetch)
    # The check runs first, with the escaped name and min_schemaid 0, and nothing else is listed.
    assert fetch.calls == [("schemas", {"schema_pattern": "NO\\_S", "min_schemaid": 0})], fetch.calls
    # A name in the wrong case: the list query (this fake ignores case) gives MY_S, the exact compare refuses.
    with pytest.raises(cq.CatalogError, match="no such schema 'my_s'|found no schema 'my_s'"):
        cq.export_ddl(doc, V112, "my_s", _export_catalog())
    with pytest.raises(cq.CatalogError, match="in database 'DB1'"):
        cq.export_ddl(doc, V112, "NO_S", _export_catalog(), database="DB1")
    # A schema that exists with no object of the six kinds is an empty export, not an error.
    def empty(key, params):
        return [{"database": "DB1", "schema": "MY_S", "owner": "U", "schemaid": 3}] if key == "schemas" else []
    assert cq.export_ddl(doc, V112, "MY_S", empty) == []


def test_export_objects_rules(doc):
    fetch = _export_catalog()
    # Kinds fold to lower case.
    assert _heads(cq.export_ddl(doc, V112, "MY_S", fetch, objects=["VIEW"])) == [
        'CREATE OR REPLACE VIEW "MY_S"."VB"', 'CREATE OR REPLACE VIEW "MY_S"."VA"']
    for bad, text in (("view", "must be a list"), (["view", 1], "must be a list"), ([], "objects is empty"),
                      ((), "objects is empty")):
        with pytest.raises(cq.CatalogError, match=text):
            cq.export_ddl(doc, V112, "MY_S", _export_catalog(), objects=bad)


def test_export_lists_views_with_plain_views(doc):
    # The view rule renders CREATE VIEW: the export must list only OBJTYPE 'VIEW', never a materialized view.
    row = _export_row(doc, "view")
    assert row["list_query"] == "plain_views"
    for v in (V72, V112):
        assert "objtype = 'VIEW'" in cq.query(doc, "plain_views", v)["sql"]
    fetch = _export_catalog()
    cq.export_ddl(doc, V112, "MY_S", fetch)
    assert "views" not in [k for k, _ in fetch.calls]


def test_export_stops_at_a_refused_object(doc):
    fetch = _export_catalog()

    def refusing(key, params):
        rows = fetch(key, params)
        return [dict(r, format="FIXED") for r in rows] if key == "external_table" else rows
    with pytest.raises(cq.CatalogError, match=r"DDL export of external_table .*E1.*format is 'FIXED'"):
        cq.export_ddl(doc, V112, "MY_S", refusing)


def test_export_order_is_data(doc):
    # A row change changes the export with no code change: switch the synonyms off, move views first.
    data = copy.deepcopy(doc)
    order = data["ddl"]["export"]["order"]
    syn = next(r for r in order if r["object"] == "synonym")
    syn.update(is_active=False, status="disabled", reason_excluded="test: no synonyms")
    next(r for r in order if r["object"] == "view")["rule_order"] = 1
    assert cq.validate(data) == []
    heads = _heads(cq.export_ddl(data, V112, "MY_S", _export_catalog()))
    assert heads[0] == 'CREATE OR REPLACE VIEW "MY_S"."VB"' and not any("SYNONYM" in h for h in heads)


def _export_row(d, obj):
    return next(r for r in d["ddl"]["export"]["order"] if r["object"] == obj)


@pytest.mark.parametrize("change, text", [
    (lambda d: d["ddl"].pop("export"), "ddl.export needs"),
    (lambda d: d["ddl"]["export"].update(order=[]), "ddl.export needs"),
    (lambda d: _export_row(d, "view").update(object="index"), "active DDL object"),
    (lambda d: d["ddl"]["export"]["order"].append(dict(_export_row(d, "view"), rule_order=99)), "twice"),
    (lambda d: _export_row(d, "view").update(rule_order=10), "rule_order is not unique"),
    (lambda d: _export_row(d, "view").update(list_query="nothing"), "unknown query"),
    (lambda d: _export_row(d, "view")["list_args"].update(nothing="schema"), "not a param of plain_views"),
    (lambda d: _export_row(d, "view")["list_args"].update(view_pattern="owner"), "must give one of"),
    (lambda d: _export_row(d, "view").update(list_args={"database": "database"}), "must pass the schema"),
    (lambda d: _export_row(d, "table")["list_values"].update(nothing="X"), "list_values names"),
    (lambda d: _export_row(d, "table")["list_values"].update(objtype_pattern=None), "text or an integer"),
    (lambda d: _export_row(d, "table")["list_values"].update(schema_pattern="X"), "in list_args and in list_values"),
    (lambda d: _export_row(d, "view")["ddl_params"].update(colour="owner"), "not a param of DDL object"),
    (lambda d: _export_row(d, "view")["ddl_params"].pop("view"), "misses the required param 'view'"),
    (lambda d: _export_row(d, "view")["ddl_params"].update(view="nothing"), "not a column of plain_views"),
    (lambda d: _export_row(d, "view").update(sort_field="nothing"), "sort_field"),
    (lambda d: _export_row(d, "view").update(is_active=False, status="disabled"), "reason_excluded"),
    (lambda d: _export_row(d, "view").pop("source"), "provenance"),
    (lambda d: d["ddl"]["export"].pop("schema_check"), "schema_check must be an object"),
    (lambda d: d["ddl"]["export"]["schema_check"].update(match_field="nothing"), "match_field"),
    (lambda d: d["ddl"]["export"]["schema_check"].update(list_query="nothing"), "schema_check: list_query names"),
    (lambda d: d["ddl"]["export"]["schema_check"].update(list_args={"database": "database"}),
     "schema_check: list_args must pass the schema"),
])
def test_validate_export_fires(doc, change, text):
    bad = copy.deepcopy(doc)
    change(bad)
    errors = cq.validate(bad)
    assert any(text in e for e in errors), errors


# ---------------------------------------------------------------- identifier_folds

@pytest.mark.parametrize("case, name, want", [
    ("UPPERCASE", "admin", "ADMIN"),
    ("UPPERCASE", "My_Table", "MY_TABLE"),
    ("LOWERCASE", "ADMIN", "admin"),
    ("UPPERCASE", '"MixedCase"', "MixedCase"),
    ("LOWERCASE", '"MixedCase"', "MixedCase"),
    ("UPPERCASE", '"a""b c-d"', 'a"b c-d'),
    ("UPPERCASE", '"lower"', "lower"),
    ("UPPERCASE", "I944\\_%", "I944\\_%"),
    # An apostrophe is a normal character in a quoted name: only a lone double quote is an error.
    ("UPPERCASE", '"O\'Brien"', "O'Brien"),
    ("UPPERCASE", "o'brien", "O'BRIEN"),
])
def test_fold_name(doc, case, name, want):
    assert cq.fold_name(doc, case, name) == want


@pytest.mark.parametrize("case, name, want", [
    # NPS folds each character on its own: it stores icx_straße as ICX_STRAßE (live 7.2 and 11.2), and
    # Python's str.upper() on the whole text gives ICX_STRASSE.
    ("UPPERCASE", "icx_straße", "ICX_STRAßE"),
    ("UPPERCASE", "ß", "ß"),
    # The lower case of a dotted capital I is two characters in Python: the capital stays.
    ("LOWERCASE", "ICX_İ", "icx_İ"),
    ("LOWERCASE", "ICX_ÄB", "icx_äb"),
    ("UPPERCASE", "äöü", "ÄÖÜ"),
])
def test_fold_name_folds_each_character_on_its_own(doc, case, name, want):
    assert cq.fold_name(doc, case, name) == want


@pytest.mark.parametrize("bad", ['"abc', '"a"b"', '"', '"a""'])
def test_fold_name_refuses_a_quoted_name_that_is_not_complete(doc, bad):
    with pytest.raises(cq.CatalogError, match="not complete"):
        cq.fold_name(doc, "UPPERCASE", bad)


@pytest.mark.parametrize("case", ["MIXEDCASE", "", None, "uppercase"])
def test_fold_name_refuses_an_unknown_identifier_case(doc, case):
    with pytest.raises(cq.CatalogError, match="no active identifier_folds row"):
        cq.fold_name(doc, case, "admin")


def test_fold_params_reads_names_and_patterns_and_leaves_the_rest(doc):
    got = cq.fold_params(doc, "UPPERCASE", {"schema": "my_s", "view_pattern": "v%", "database": '"Db"',
                                            "min_objid": 5, "objtype_pattern": "view",
                                            "arguments": "(integer)", "table_pattern": None})
    assert got == {"schema": "MY_S", "view_pattern": "V%", "database": "Db", "min_objid": 5,
                   "objtype_pattern": "view", "arguments": "(integer)", "table_pattern": None}


def test_a_new_fold_row_changes_the_behaviour_with_no_code(doc):
    # The fold is data: a row for another case works with no new code.
    doc["identifier_folds"]["rows"].append({"rule_order": 30, "is_active": True, "identifier_case": "SHOUT",
                                            "fold": "upper", "source": "test", "first_seen": "2026-12-13"})
    assert cq.fold_name(doc, "SHOUT", "x") == "X"
    for row in doc["identifier_folds"]["rows"]:
        row["is_active"] = False
    with pytest.raises(cq.CatalogError, match="no active identifier_folds row"):
        cq.fold_name(doc, "UPPERCASE", "x")


def test_export_folds_a_plain_schema_and_a_quoted_one_keeps_its_case(doc):
    plain = cq.export_ddl(doc, V112, "my_s", _export_catalog(), objects=["view"], identifier_case="UPPERCASE")
    assert plain == cq.export_ddl(doc, V112, "MY_S", _export_catalog(), objects=["view"])
    # No fold, no identifier_case: the name is as NPS stores it, so 'my_s' is not a schema.
    with pytest.raises(cq.CatalogError, match="no such schema"):
        cq.export_ddl(doc, V112, "my_s", _export_catalog(), objects=["view"])
    # A quoted name keeps its case, so it is not found either.
    with pytest.raises(cq.CatalogError, match="no such schema"):
        cq.export_ddl(doc, V112, '"my_s"', _export_catalog(), objects=["view"], identifier_case="UPPERCASE")
    # A LOWERCASE server folds to lower case: MY_S is then not found.
    with pytest.raises(cq.CatalogError, match="no such schema"):
        cq.export_ddl(doc, V112, "MY_S", _export_catalog(), objects=["view"], identifier_case="LOWERCASE")


@pytest.mark.parametrize("change, text", [
    (lambda d: d.pop("identifier_folds"), "identifier_folds is required"),
    (lambda d: d["identifier_folds"].update(query="nothing"), "must name a query"),
    (lambda d: d["identifier_folds"]["rows"][0].update(fold="title"), "fold must be one of"),
    (lambda d: d["identifier_folds"]["rows"].append(dict(d["identifier_folds"]["rows"][0])), "not unique"),
    (lambda d: d["identifier_folds"].update(name_params=[]), "name_params"),
    (lambda d: d["identifier_folds"].update(rows=[]), "rows must be a non-empty list"),
])
def test_validate_checks_identifier_folds(doc, change, text):
    change(doc)
    assert any(text in e for e in cq.validate(doc)), cq.validate(doc)
