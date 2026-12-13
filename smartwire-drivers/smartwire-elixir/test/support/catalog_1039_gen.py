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


def ext(**kw):
    base = dict(database="DB1", schema="ADMIN", tablename="E1", description="the 'ext' table", dataobject="/tmp/e 1.csv",
                delim="|", nullvalue="NULL", nullvalue_given="t", maxerrors="5", skiprows="1", fillrecord="TRUE",
                datestyle="YMD", datedelim="-", timedelim=":", datetimedelim=" ", meridiandelim=" ", format="TEXT", compress="FALSE", other_options="NONE", dataobject_quote="NO")
    base.update(kw)
    return {"external_table": [cols("external_table", **base)],
            "columns": [col(1, "ID", "INTEGER"), col(2, "Cust Name", "CHARACTER VARYING(20)", "t", None, "a name")]}


ET = {"schema": "ADMIN", "relation": "E1"}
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
    ("external_table", ET, ext()), ("external_table", dict(ET, database="DB1"), ext(delim=None, nullvalue_given="f")),
    ("external_table", ET, ext(format="FIXED")), ("external_table", ET, ext(compress="TRUE")),
    ("external_table", ET, ext(other_options="LAYOUT")), ("external_table", ET, ext(dataobject_quote="YES")),
    ("external_table", ET, dict(ext(), external_table=[])),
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

# ---- Export: fixed list rows, as text. The Elixir driver reads every column as
# text, so OBJID is text there; the reference reads it as a number (the Python
# driver types its rows), so the fetch below makes it a number for the reference.
def listing(key, **kw):
    names = cq.query(doc, key, (11, 2))["columns"]
    row = {n: None for n in names}
    row.update(kw)
    return row


def tbl(name, objid, objtype="TABLE"):
    return listing("tables", database="DB1", schema="ADMIN", tablename=name, objtype=objtype, objid=objid)


def table_rows(name):
    return dict(PLAIN, table=[cols("table", database="DB1", schema="ADMIN", tablename=name, objtype="TABLE",
                                   owner="ADMIN")])


EXPORT_SCHEMA = [listing("schemas", database="DB1", schema="ADMIN", schemaid="1"),
                 listing("schemas", database="DB1", schema="ADMIN2", schemaid="2")]
EXPORT_LISTS = {
    "schemas": EXPORT_SCHEMA,
    "sequences": [listing("sequences", database="DB1", schema="ADMIN", seqname="SEQ1", objid="5")],
    # OBJID as text: "99" is the older table, and sorts after "300001" as text.
    "tables": [tbl("T_NEW", "300001"), tbl("T_OLD", "99"), tbl("T_SAME", "99"), tbl("E1", "100", "EXTERNAL TABLE")],
    "plain_views": [listing("plain_views", database="DB1", schema="ADMIN", viewname="V2", objtype="VIEW", objid="20"),
                    listing("plain_views", database="DB1", schema="ADMIN", viewname="V1", objtype="VIEW", objid="9")],
    "procedures": [listing("procedures", database="DB1", schema="ADMIN", procedure="P1", arguments="(INTEGER)")],
    "synonyms": [listing("synonyms", database="DB1", schema="ADMIN", synonym_name="S1")],
}
EXPORT_SOURCES = {
    "sequence_attributes": seq()["sequence_attributes"],
    "view": [cols("view", schema="ADMIN", viewname="V", definition="SELECT 1;", objtype="VIEW")],
    "procedure_definition": proc()["procedure_definition"],
    "synonym": [cols("synonym", schema="ADMIN", synonym_name="S1", refdatabase="DB1", refschema="ADMIN",
                     refobjname="T1")],
}


def export_fetch(lists, sources):
    """The fetch of one export case. calls records each call: key, params and the rows (as text)."""
    calls = []

    def fetch(key, params):
        if key in lists and key != "tables":
            rows = lists[key]
        elif key == "tables":
            rows = [r for r in lists[key] if r["objtype"] == params["objtype_pattern"]]
        elif key == "table":
            rows = table_rows(params["relation"])["table"]
        elif key == "external_table":
            rows = ext(tablename=params["relation"])["external_table"]
        elif key == "columns":
            rows = PLAIN["columns"]
        elif key in PLAIN:
            rows = PLAIN[key]
        else:
            rows = sources[key]
        calls.append([key, dict(params), rows])
        # The reference reads OBJID as a number, as the Python driver does.
        return [dict(r, objid=int(r["objid"])) if r.get("objid") else r for r in rows]

    return fetch, calls


exports = []
EXPORT_ARGS = [
    {"schema": "ADMIN"},
    {"schema": "ADMIN", "database": "DB1"},
    {"schema": "ADMIN", "objects": ["table", "VIEW"]},
    {"schema": "ADMIN", "objects": ["sequence"]},
    {"schema": "ADMIN", "objects": []},
    {"schema": "ADMIN", "objects": "view"},
    {"schema": "ADMIN", "objects": ["index"]},
    {"schema": "admin"},
    {"schema": ""},
    {"schema": "AD_MIN"},
]
for vtext in VERSIONS:
    version = cq.parse_version(vtext)
    for args in EXPORT_ARGS:
        case = {"version": vtext, "args": args}
        fetch, calls = export_fetch(EXPORT_LISTS, EXPORT_SOURCES)
        try:
            case["statements"] = cq.export_ddl(doc, version, args["schema"], fetch,
                                               database=args.get("database"), objects=args.get("objects"))
        except cq.CatalogError as exc:
            case["error"] = str(exc)
        case["calls"] = calls
        exports.append(case)

out = os.path.join(HERE, "catalog_1039_cases.json")
with open(out, "w", encoding="utf-8") as handle:
    json.dump({"_about": "Made by catalog_1039_gen.py from the reference reader. Do not edit by hand.",
               "builds": builds, "ddl": ddl, "exports": exports}, handle, indent=1, ensure_ascii=True)
    handle.write("\n")
print("wrote", out, len(builds), "builds,", len(ddl), "DDL cases,", len(exports), "export cases")
