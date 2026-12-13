#!/usr/bin/env python3
"""Write test/catalog_1020_expected.json for catalog_1020_test.pl (#1020).

The reference reader packaging/catalog_queries.py builds the SQL of each
catalog query and renders the DDL of each object from recorded rows. The
Perl reader must give the same SQL, the same values and the same DDL text.

    python3 smartwire-drivers/smartwire-perl/test/catalog_1020_fixture.py          write the file
    python3 smartwire-drivers/smartwire-perl/test/catalog_1020_fixture.py --print  print it (the test compares)

The rows are the values as the Perl driver gives them: every value is text,
a BOOLEAN is 'true' or 'false', and NULL is null.
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, os.pardir, os.pardir, os.pardir))
sys.path.insert(0, os.path.join(ROOT, "packaging"))
import catalog_queries as cq  # noqa: E402

VERSIONS = ["7.2.1.11", "11.2.1.10"]

BUILD_CASES = [
    ("nps_version", {}),
    ("databases", {}),
    ("databases", {"database_pattern": "SW%"}),
    ("schemas", {}),
    ("schemas", {"database": "OTHER", "schema_pattern": "A%", "min_schemaid": 0}),
    ("tables", {}),
    ("tables", {"database": 'Od"d', "schema_pattern": "ADMIN", "table_pattern": "I1020\\_%",
                "objtype_pattern": "TABLE", "min_objid": 0}),
    ("tables", {"table_pattern": "x' OR '1'='1"}),
    ("tables", {"database": "{IDENT:schema}"}),
    ("table", {"schema": "ADMIN", "relation": "I1020_T"}),
    ("table", {"schema": "ADMIN"}),                      # error: relation is required
    ("table", {"schema": "ADMIN", "relation": "T", "bogus": "1"}),   # error: unknown parameter
    ("views", {"view_pattern": "V%"}),
    ("view", {"database": "DB", "schema": "ADMIN", "view": "I1020_V"}),
    ("columns", {"schema": "ADMIN", "relation": "mixed Case"}),
    ("distribution_columns", {"schema": "ADMIN", "relation": "T"}),
    ("organize_columns", {"database": "DB", "schema": "ADMIN", "relation": "T"}),
    ("primary_key", {"schema": "ADMIN", "relation": "T"}),
    ("unique_keys", {"schema": "ADMIN", "relation": "T"}),
    ("foreign_keys", {"schema": "ADMIN", "relation": "T"}),
    ("referencing_keys", {"schema": "ADMIN", "relation": "T"}),
    ("procedures", {"procedure_pattern": "P%"}),
    ("procedure_definition", {"schema": "ADMIN", "procedure": "P", "arguments": "(INTEGER)"}),
    ("synonyms", {}),
    ("synonym", {"schema": "ADMIN", "synonym": "S"}),
    ("sequences", {"sequence_pattern": "SEQ%"}),
    ("sequence_attributes", {"database": "DB", "schema": "ADMIN", "sequence": "I1020_SEQ"}),
    ("sequence_attributes", {"schema": "ADMIN", "sequence": "S"}),   # error: database is required
    ("sequence_attributes", {"database": "", "schema": "ADMIN", "sequence": "S"}),   # error: empty identifier
    ("no_such_key", {}),                                 # error: no row
]

TABLE = {"database": "DB", "schema": "ADMIN", "tablename": "I1020_T", "objtype": "TABLE",
         "owner": "ADMIN", "description": "it's a table", "objid": "300001"}


def col(n, name, ftype, notnull="false", default=None, desc=None):
    return {"database": "DB", "schema": "ADMIN", "relation": "I1020_T", "relation_type": "TABLE",
            "attnum": str(n), "attname": name, "format_type": ftype, "attnotnull": notnull,
            "coldefault": default, "description": desc, "atttypid": "23", "attcolleng": "4"}


def key(cname, seq, att, **more):
    row = {"database": "DB", "schema": "ADMIN", "relation": "I1020_T", "constraintname": cname,
           "conseq": str(seq), "attname": att, "deferrable": "NOT DEFERRABLE", "deferred": "INITIALLY IMMEDIATE"}
    row.update(more)
    return row


def fk(cname, seq, att, pkatt):
    return key(cname, seq, att, pkdatabase="DB", pkschema="ADMIN", pkrelation="I1020_P", pkattname=pkatt,
               pkconseq=str(seq), updt_type="NO ACTION", del_type="CASCADE", match_type="SIMPLE",
               refconstrname="I1020_P_PK")


def dist(seq, att, field="distseqno"):
    return {"database": "DB", "schema": "ADMIN", "tablename": "I1020_T", field: str(seq), "attname": att}


FULL_TABLE = {
    "table": [TABLE],
    "columns": [col(1, "ID", "INTEGER", "true"), col(2, "CUST", "CHARACTER VARYING(20)", "false", "'x'::\"VARCHAR\""),
                col(3, "AMT", "NUMERIC(10,2)", "true", "0", "the amount"), col(4, 'odd "name"', "DATE"),
                col(5, "FLAG", "BOOLEAN", "f", "")],
    "primary_key": [key("I1020_T_PK", 1, "ID"), key("I1020_T_PK", 2, "CUST")],
    "unique_keys": [key("U1", 1, "AMT"), key("U2", 1, "CUST"), key("U2", 2, "AMT")],
    "foreign_keys": [fk("FK1", 1, "ID", "PID"), fk("FK1", 2, "CUST", "PCUST")],
    "distribution_columns": [dist(1, "CUST"), dist(2, "ID")],
    "organize_columns": [dist(1, "AMT", "orgseqno")],
}
PLAIN_TABLE = {"table": [dict(TABLE, description=None)], "columns": [col(1, "ID", "INTEGER")],
               "primary_key": [], "unique_keys": [], "foreign_keys": [], "distribution_columns": [],
               "organize_columns": []}
VIEW = {"database": "DB", "schema": "ADMIN", "viewname": "I1020_V", "owner": "ADMIN", "description": None,
        "definition": "SELECT T.\"ID\", T.CUST FROM ADMIN.I1020_T T WHERE (T.AMT > '0'::NUMERIC);", "objtype": "VIEW"}
PROC = {"database": "DB", "schema": "ADMIN", "procedure": "I1020_P", "proceduresignature": "I1020_P(INTEGER)",
        "arguments": "(INTEGER)", "returns": "INTEGER", "varargs": "false", "executedasowner": "true",
        "owner": "ADMIN", "description": "a proc; with 'quotes'",
        "proceduresource": "\nBEGIN\n  RETURN $1 + 1;\nEND;\n"}
SYN = {"database": "DB", "schema": "ADMIN", "synonym_name": "I1020_S", "refdatabase": "DB", "refschema": "ADMIN",
       "refobjname": "I1020_T", "owner": "ADMIN", "description": None}
SEQ = {"sequence_name": "I1020_SEQ", "data_type": "BIGINT", "datatype": "20", "last_value": "100",
       "increment_by": "5", "min_value": "1", "max_value": "9223372036854775807", "is_cycled": "false",
       "is_called": "true", "cache_value": "100000", "start_with": "105"}

TP = {"schema": "ADMIN", "relation": "I1020_T"}
DDL_CASES = [
    ("table", TP, FULL_TABLE),
    ("table", dict(TP, database="DB"), PLAIN_TABLE),
    ("table", TP, dict(PLAIN_TABLE, table=[dict(TABLE, objtype="EXTERNAL TABLE")])),   # error: the guard
    ("table", TP, dict(PLAIN_TABLE, table=[])),                                         # error: not found
    ("table", TP, dict(PLAIN_TABLE, table=[TABLE, TABLE])),                             # error: 2 object rows
    ("table", TP, dict(PLAIN_TABLE, columns=[])),                                       # error: columns not found
    ("view", {"schema": "ADMIN", "view": "I1020_V"}, {"view": [VIEW]}),
    ("view", {"schema": "ADMIN", "view": "I1020_V"}, {"view": [dict(VIEW, description="a view")]}),
    ("procedure", {"schema": "ADMIN", "procedure": "I1020_P", "arguments": "(INTEGER)"},
     {"procedure_definition": [PROC]}),
    ("procedure", {"schema": "ADMIN", "procedure": "I1020_P", "arguments": "()"},
     {"procedure_definition": [dict(PROC, varargs="true", executedasowner="false", description=None)]}),
    ("synonym", {"schema": "ADMIN", "synonym": "I1020_S"}, {"synonym": [SYN]}),
    ("sequence", {"database": "DB", "schema": "ADMIN", "sequence": "I1020_SEQ"}, {"sequence_attributes": [SEQ]}),
    ("sequence", {"database": "DB", "schema": "ADMIN", "sequence": "I1020_SEQ"},
     {"sequence_attributes": [dict(SEQ, is_cycled="true", increment_by="-1")]}),
    ("sequence", {"database": "DB", "schema": "ADMIN", "sequence": "I1020_SEQ"},
     {"sequence_attributes": [dict(SEQ, data_type=None)]}),                              # error: the guard
    ("no_such_kind", {}, {}),                                                           # error
]


def main():
    doc = cq.load()
    out = {"_about": "Written by catalog_1020_fixture.py from packaging/catalog_queries.py. Do not edit.",
           "build": [], "ddl": []}
    for version in VERSIONS:
        for qkey, params in BUILD_CASES:
            case = {"version": version, "key": qkey, "params": params}
            try:
                sql, values = cq.build(cq.query(doc, qkey, version), params)
                case.update(sql=sql, values=[None if v is None else str(v) for v in values])
            except cq.CatalogError:
                case["error"] = True
            out["build"].append(case)
        for kind, params, rows in DDL_CASES:
            case = {"version": version, "kind": kind, "params": params, "rows": rows}
            try:
                case["statements"] = cq.render_ddl(doc, kind, version, params,
                                                   lambda k, p, rows=rows: rows[k])
            except cq.CatalogError:
                case["error"] = True
            out["ddl"].append(case)
    text = json.dumps(out, indent=1, sort_keys=True, ensure_ascii=True) + "\n"
    if "--print" in sys.argv:
        sys.stdout.write(text)
        return 0
    with open(os.path.join(HERE, "catalog_1020_expected.json"), "w", encoding="ascii", newline="\n") as handle:
        handle.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
