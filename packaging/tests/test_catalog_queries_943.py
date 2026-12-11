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
    assert objects == {"table", "view", "procedure", "synonym", "sequence"}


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
    row = {"schema": "ADMIN", "viewname": "V", "description": None,
           "definition": "SELECT T.\"ID\" FROM ADMIN.T WHERE (T.AMT > '0'::NUMERIC);"}
    stmts = cq.render_ddl(doc, "view", V72, {"schema": "ADMIN", "view": "V"}, lambda k, p: [row])
    assert stmts == ['CREATE OR REPLACE VIEW "ADMIN"."V" AS\n' + row["definition"]]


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
