#!/usr/bin/env python3
"""Make test/support/catalog_1039_cases.json from the reference reader (#1039).

The Elixir catalog reader must give the same SQL and the same DDL as
packaging/catalog_queries.py for the same rows. This script runs the
reference on fixed inputs and stores the results; catalog_1039_test.exs
compares. Run it again after a change of smartwire-drivers/catalog-queries.json:

    python3 test/support/catalog_1039_gen.py
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, *[os.pardir] * 4))
sys.path.insert(0, os.path.join(ROOT, "packaging"))
import catalog_queries as cq  # noqa: E402

doc = cq.load()
VERSIONS = ["Release 7.2.1.11-P2 [Build 7]", "Release 11.2.1.10 [Build 3]"]

# ---- SQL: every query key, with no parameter, and with every parameter set.
SAMPLE = {
    "identifier": ['DB1', 'My "Db"', "{IDENT:schema}"],
    "value": ["ADMIN", "it's :schema", "Mixed Case-x"],
    "like": ["%", "I1039\\_%", "a'b"],
    "int": [0, 123456],
}
builds = []
for vtext in VERSIONS:
    version = cq.parse_version(vtext)
    for key in sorted({r["key"] for r in doc["queries"]}):
        row = cq.query(doc, key, version)
        sets = [{}]
        for i in range(3):
            sets.append({p["name"]: SAMPLE[p["kind"]][i % len(SAMPLE[p["kind"]])] for p in row["params"]})
        sets.append({p["name"]: SAMPLE[p["kind"]][0] for p in row["params"] if p.get("required")})
        for params in sets:
            try:
                sql, values = cq.build(row, params)
                builds.append({"version": vtext, "key": key, "params": params, "sql": sql, "values": values})
            except cq.CatalogError as exc:
                builds.append({"version": vtext, "key": key, "params": params, "error": str(exc)})

# ---- DDL: fixed catalog rows, as the text values that the Elixir driver reads.
def cols(key, **kw):
    names = cq.query(doc, key, (11, 2))["columns"]
    row = {n: None for n in names}
    for k, v in kw.items():
        assert k in row, (key, k)
        row[k] = v
    return row


def col(n, name, typ, notnull="f", default=None, desc=None):
    return cols("columns", database="DB1", schema="ADMIN", relation="T1", relation_type="TABLE", attnum=str(n),
                attname=name, format_type=typ, attnotnull=notnull, coldefault=default, description=desc)


def key(kind, cname, seq, att, **kw):
    return cols(kind, database="DB1", schema="ADMIN", relation="T1", constraintname=cname, conseq=str(seq),
                attname=att, **kw)


FULL = {
    "table": [cols("table", database="DB1", schema="ADMIN", tablename="T1", objtype="TABLE", owner="ADMIN",
                   description="the table's comment", objid="300001")],
    "columns": [col(1, "ID", "INTEGER", "t"), col(2, "Cust Name", "CHARACTER VARYING(20)", "t", "'x'", "it's a name"),
                col(3, "AMT", "NUMERIC(12,3)", "f", "0"), col(4, "select", "TIMESTAMP", "f", "NOW()"),
                col(5, "PID", "INTEGER"), col(6, "P2", "INTEGER", "false", "", "")],
    "primary_key": [key("primary_key", "T1_PK", 1, "ID"), key("primary_key", "T1_PK", 2, "Cust Name")],
    "unique_keys": [key("unique_keys", "T1_UQ", 1, "AMT"), key("unique_keys", "t1 uq2", 1, "select"),
                    key("unique_keys", "T1_UQ", 2, "select")],
    "foreign_keys": [key("foreign_keys", "T1_FK", 1, "PID", pkschema="ADMIN", pkrelation="PARENT", pkattname="ID",
                         updt_type="NO ACTION", del_type="CASCADE"),
                     key("foreign_keys", "T1_FK", 2, "P2", pkschema="ADMIN", pkrelation="PARENT", pkattname="Co de",
                         updt_type="NO ACTION", del_type="CASCADE"),
                     key("foreign_keys", "T1_FK2", 1, "ID", pkschema="Other", pkrelation="P \"2\"", pkattname="X",
                         updt_type="RESTRICT", del_type="SET NULL")],
    "distribution_columns": [cols("distribution_columns", attname="Cust Name", distseqno="1"),
                             cols("distribution_columns", attname="ID", distseqno="2")],
    "organize_columns": [cols("organize_columns", attname="select", orgseqno="1"),
                         cols("organize_columns", attname="AMT", orgseqno="2")],
}
PLAIN = {
    "table": [cols("table", database="DB1", schema="ADMIN", tablename="R", objtype="TABLE", owner="ADMIN", objid="300002")],
    "columns": [cols("columns", attnum="1", attname="X", format_type="INTEGER", attnotnull="f")],
    "primary_key": [], "unique_keys": [], "foreign_keys": [], "distribution_columns": [], "organize_columns": [],
}
EXTERNAL = dict(PLAIN, table=[cols("table", schema="ADMIN", tablename="E", objtype="EXTERNAL TABLE")])
TWO = dict(PLAIN, table=PLAIN["table"] * 2)
GONE = dict(PLAIN, table=[])
NO_COLUMNS = dict(PLAIN, columns=[])


def proc(**kw):
    base = dict(database="DB1", schema="ADMIN", procedure="P1", proceduresignature="P1(INTEGER)",
                arguments="(INTEGER, CHARACTER VARYING(20))", returns="INTEGER", varargs="f", executedasowner="t",
                owner="ADMIN", description=None, proceduresource="\nBEGIN\n  RETURN 1;\nEND;\n")
    base.update(kw)
    return {"procedure_definition": [cols("procedure_definition", **base)]}


def seq(**kw):
    base = dict(sequence_name="SEQ1", data_type="BIGINT", datatype="20", last_value="5", increment_by="3",
                min_value="1", max_value="1000", is_cycled="t", is_called="f", cache_value="100000", start_with="5")
    base.update(kw)
    return {"sequence_attributes": [cols("sequence_attributes", **base)]}


TP = {"schema": "ADMIN", "relation": "T1"}
SQP = {"database": "DB1", "schema": "ADMIN", "sequence": "SEQ1"}
DDL = [
    ("table", TP, FULL), ("table", dict(TP, database="DB1"), FULL), ("table", TP, PLAIN), ("table", TP, EXTERNAL),
    ("table", TP, TWO), ("table", TP, GONE), ("table", TP, NO_COLUMNS),
    ("view", {"schema": "ADMIN", "view": "V1"},
     {"view": [cols("view", schema="ADMIN", viewname="V 1", definition="SELECT 1;", description="a 'view'", objtype="VIEW")]}),
    ("view", {"schema": "ADMIN", "view": "V1"},
     {"view": [cols("view", schema="ADMIN", viewname="V1", definition="SELECT ID FROM T1 WHERE A = '{x}'", objtype="VIEW")]}),
    ("view", {"schema": "ADMIN", "view": "V1"},
     {"view": [cols("view", schema="ADMIN", viewname="V1", definition="SELECT 1;", objtype="MATERIALIZED VIEW")]}),
    ("view", {"schema": "ADMIN", "view": "V1"}, {"view": []}),
    ("procedure", {"schema": "ADMIN", "procedure": "P1", "arguments": "(INTEGER)"}, proc()),
    ("procedure", {"schema": "ADMIN", "procedure": "P1", "arguments": "(INTEGER)"},
     proc(varargs="t", executedasowner="f", description="does it")),
    ("synonym", {"schema": "ADMIN", "synonym": "S1"},
     {"synonym": [cols("synonym", schema="ADMIN", synonym_name="S1", refdatabase="DB1", refschema="ADMIN",
                       refobjname="T 1")]}),
    ("sequence", SQP, seq()), ("sequence", SQP, seq(is_cycled="f", data_type="INTEGER")),
    ("sequence", SQP, seq(data_type=None)),
]
ddl = []
for vtext in VERSIONS:
    version = cq.parse_version(vtext)
    for name, params, rows in DDL:
        case = {"version": vtext, "object": name, "params": params, "rows": rows}
        try:
            case["statements"] = cq.render_ddl(doc, name, version, params, lambda k, p: rows[k])
        except cq.CatalogError as exc:
            case["error"] = str(exc)
        ddl.append(case)

out = os.path.join(HERE, "catalog_1039_cases.json")
with open(out, "w", encoding="utf-8") as handle:
    json.dump({"_about": "Made by catalog_1039_gen.py from the reference reader. Do not edit by hand.",
               "builds": builds, "ddl": ddl}, handle, indent=1, ensure_ascii=True)
    handle.write("\n")
print("wrote", out, len(builds), "builds,", len(ddl), "DDL cases")
