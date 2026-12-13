#!/usr/bin/env python3
"""Write test/catalog_948_cases.h: the cases of catalog_948_test.c (#948).

Each expected SQL text and each expected DDL statement comes from the
reference reader packaging/catalog_queries.py, run on the same parameters
and the same catalog rows. The C test then proves that the C port gives
the same text as the reference reader.

Run it after a change of catalog-queries.json or of the cases below:
    python3 tools/gen_catalog_test_cases.py          (write the header)
    python3 tools/gen_catalog_test_cases.py --check  (fail when it is stale)
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "packaging"))
import catalog_queries as cq  # noqa: E402

OUT = os.path.join(HERE, "..", "test", "catalog_948_cases.h")
VERSION_TEXT = "Release 11.2.1.10 [Build 300]"

# (name, key, params). A value None means "not given".
QUERY_CASES = [
    ("tables: the defaults", "tables", {}),
    ("tables: patterns", "tables", {"schema_pattern": "ADMIN", "table_pattern": "I948\\_%"}),
    ("tables: another database", "tables", {"database": "OTHER_DB", "table_pattern": "T%"}),
    ("tables: a quote in the database name", "tables", {"database": 'A"B'}),
    ("tables: a quote in a value", "tables", {"table_pattern": "O'Brien"}),
    ("tables: a value that looks like a placeholder", "tables",
     {"database": "{IDENT:schema}", "schema_pattern": ":table_pattern", "table_pattern": "{FROM}"}),
    ("tables: min_objid given", "tables", {"min_objid": "0"}),
    ("tables: min_objid negative", "tables", {"min_objid": "-5"}),
    ("tables: min_objid is not a number", "tables", {"min_objid": "0 OR 1=1"}),
    ("tables: an empty database name", "tables", {"database": ""}),
    ("tables: an unknown parameter", "tables", {"table": "T"}),
    ("databases", "databases", {"database_pattern": "SW%"}),
    ("schemas", "schemas", {"schema_pattern": "A%"}),
    ("views", "views", {"view_pattern": "V%"}),
    ("columns", "columns", {"schema": "ADMIN", "relation": "I948_T"}),
    ("columns: no schema", "columns", {"relation": "I948_T"}),
    ("columns: no relation", "columns", {"schema": "ADMIN", "relation": None}),
    ("columns: another database", "columns", {"database": "D2", "schema": "S", "relation": "R"}),
    ("primary_key", "primary_key", {"schema": "ADMIN", "relation": "I948_T"}),
    ("foreign_keys", "foreign_keys", {"schema": "ADMIN", "relation": "I948_T"}),
    ("procedures", "procedures", {}),
    ("procedure_definition", "procedure_definition",
     {"schema": "ADMIN", "procedure": "P", "arguments": "(INTEGER)"}),
    ("synonyms", "synonyms", {}),
    ("sequences", "sequences", {}),
    ("sequence_attributes", "sequence_attributes",
     {"database": "TESTDB", "schema": "ADMIN", "sequence": 'S"1'}),
    ("sequence_attributes: no database", "sequence_attributes",
     {"schema": "ADMIN", "sequence": "S1"}),
    ("sequence_attributes: an empty schema", "sequence_attributes",
     {"database": "D", "schema": "", "sequence": "S1"}),
    ("an unknown key", "no_such_key", {}),
]

T = {"database": "TESTDB", "schema": "ADMIN", "tablename": "I948_T", "objtype": "TABLE",
     "owner": "ADMIN", "description": None, "objid": "300001"}


def col(n, name, typ, notnull="f", default=None, desc=None):
    return {"database": "TESTDB", "schema": "ADMIN", "relation": "I948_T", "relation_type": "TABLE",
            "attnum": str(n), "attname": name, "format_type": typ, "attnotnull": notnull,
            "coldefault": default, "description": desc, "atttypid": "23", "attcolleng": "4"}


def key(name, seq, att, **more):
    r = {"database": "TESTDB", "schema": "ADMIN", "relation": "I948_T", "constraintname": name,
         "conseq": str(seq), "attname": att, "deferrable": "f", "deferred": "f"}
    r.update(more)
    return r


def fk(name, seq, att, pkatt):
    return key(name, seq, att, pkdatabase="TESTDB", pkschema="ADMIN", pkrelation="I948_P",
               pkattname=pkatt, pkconseq=str(seq), updt_type="NO ACTION", del_type="CASCADE",
               match_type="SIMPLE", refconstrname="I948_P_PK")


def dist(n, att):
    return {"database": "TESTDB", "schema": "ADMIN", "tablename": "I948_T", "distseqno": str(n),
            "attname": att}


def org(n, att):
    return {"database": "TESTDB", "schema": "ADMIN", "tablename": "I948_T", "orgseqno": str(n),
            "attname": att}


TP = {"schema": "ADMIN", "relation": "I948_T"}
COLS = [col(1, "ID", "INTEGER", "t"), col(2, "NAME", "CHARACTER VARYING(20)", "f", "'x'"),
        col(3, "QTY", "INTEGER", "f", "0", "it's the quantity"), col(4, 'we"ird name', "DATE")]
SEQ = {"sequence_name": "S1", "data_type": "BIGINT", "datatype": "20", "last_value": "7",
       "increment_by": "2", "min_value": "1", "max_value": "100", "is_cycled": "f",
       "is_called": "t", "cache_value": "1", "start_with": "9"}
PROC = {"database": "TESTDB", "schema": "ADMIN", "procedure": "I948_P",
        "proceduresignature": "I948_P(INTEGER)", "arguments": "(INTEGER)", "returns": "INTEGER",
        "varargs": "f", "executedasowner": "t", "owner": "ADMIN", "description": None,
        "proceduresource": "\nBEGIN\n  RETURN $1 + 1;\nEND;\n"}
VIEW = {"database": "TESTDB", "schema": "ADMIN", "viewname": "I948_V", "owner": "ADMIN",
        "description": "a view; with 'quotes'", "definition": "SELECT 1 AS ONE;", "objtype": "VIEW"}
SYN = {"database": "TESTDB", "schema": "ADMIN", "synonym_name": "I948_S", "refdatabase": "TESTDB",
       "refschema": "ADMIN", "refobjname": "I948_T", "owner": "ADMIN", "description": None}

# (name, object, params, {query key: rows})
DDL_CASES = [
    ("table: every clause", "table", TP, {
        "table": [dict(T, description="the table's comment")], "columns": COLS,
        "primary_key": [key("I948_T_PK", 1, "ID")],
        "unique_keys": [key("U1", 1, "NAME"), key("U1", 2, "QTY"), key("U2", 1, "QTY")],
        "foreign_keys": [fk("FK1", 1, "ID", "PID"), fk("FK1", 2, "QTY", "PQ")],
        "distribution_columns": [dist(1, "ID"), dist(2, "NAME")],
        "organize_columns": [org(1, "QTY")]}),
    ("table: no key, RANDOM distribution, no comment", "table", TP, {
        "table": [T], "columns": [col(1, "ID", "INTEGER")], "primary_key": [], "unique_keys": [],
        "foreign_keys": [], "distribution_columns": [], "organize_columns": []}),
    ("table: another database", "table", dict(TP, database="D2"), {
        "table": [T], "columns": [col(1, "ID", "INTEGER")], "primary_key": [], "unique_keys": [],
        "foreign_keys": [], "distribution_columns": [dist(1, "ID")], "organize_columns": []}),
    ("table: no such table", "table", TP, {"table": []}),
    ("table: two object rows", "table", TP, {
        "table": [T, dict(T, database="OTHER")], "columns": [col(1, "ID", "INTEGER")],
        "primary_key": [], "unique_keys": [], "foreign_keys": [], "distribution_columns": [],
        "organize_columns": []}),
    ("table: an external table is refused", "table", TP, {
        "table": [dict(T, objtype="EXTERNAL TABLE")], "columns": [col(1, "ID", "INTEGER")],
        "primary_key": [], "unique_keys": [], "foreign_keys": [], "distribution_columns": [],
        "organize_columns": []}),
    ("table: the table row but no column row", "table", TP, {"table": [T], "columns": []}),
    ("table: no relation parameter", "table", {"schema": "ADMIN"}, {}),
    ("view: with a comment", "view", {"schema": "ADMIN", "view": "I948_V"}, {"view": [VIEW]}),
    ("view: the definition has no terminator", "view", {"schema": "ADMIN", "view": "I948_V"},
     {"view": [dict(VIEW, description=None, definition="SELECT 1 AS ONE\n")]}),
    ("view: a materialized view is refused", "view", {"schema": "ADMIN", "view": "I948_V"},
     {"view": [dict(VIEW, objtype="MATERIALIZED VIEW")]}),
    ("view: no such view", "view", {"schema": "ADMIN", "view": "I948_V"}, {"view": []}),
    ("procedure", "procedure", {"schema": "ADMIN", "procedure": "I948_P", "arguments": "(INTEGER)"},
     {"procedure_definition": [PROC]}),
    ("procedure: VARARGS, caller rights, a comment", "procedure",
     {"schema": "ADMIN", "procedure": "I948_P", "arguments": "(VARARGS)"},
     {"procedure_definition": [dict(PROC, arguments="(VARARGS)", varargs="t", executedasowner="f",
                                    description="adds one")]}),
    ("synonym", "synonym", {"schema": "ADMIN", "synonym": "I948_S"}, {"synonym": [SYN]}),
    ("sequence", "sequence", {"database": "TESTDB", "schema": "ADMIN", "sequence": "S1"},
     {"sequence_attributes": [SEQ]}),
    ("sequence: CYCLE", "sequence", {"database": "TESTDB", "schema": "ADMIN", "sequence": "S1"},
     {"sequence_attributes": [dict(SEQ, is_cycled="t")]}),
    ("sequence: an unknown data type is refused", "sequence",
     {"database": "TESTDB", "schema": "ADMIN", "sequence": "S1"},
     {"sequence_attributes": [dict(SEQ, data_type=None)]}),
    ("an unknown object kind", "index", {"schema": "ADMIN"}, {}),
]


def cstr(s):
    if s is None:
        return "NULL"
    out = []
    for ch in s:
        if ch == "\\":
            out.append("\\\\")
        elif ch == '"':
            out.append('\\"')
        elif ch == "\n":
            out.append("\\n")
        elif ch == "?":
            out.append("\\?")
        else:
            out.append(ch)
    return '"' + "".join(out) + '"'


def pairs(params):
    flat = []
    for k, v in params.items():
        flat += [cstr(k), cstr(v)]
    return "{ " + ", ".join(flat + ["NULL"]) + " }"


def final_sql(row, params):
    """The SQL as the C library sends it: an int as digits, each other value as a literal."""
    mark = "\x00"
    sql, ordered = cq.build(row, {k: v for k, v in params.items() if v is not None}, placeholder=mark)
    out, parts = [], sql.split(mark)
    for i, v in enumerate(ordered):
        out.append(parts[i])
        out.append("NULL" if v is None else str(v) if isinstance(v, int) else cq.quote_literal(v))
    out.append(parts[-1])
    return "".join(out)


def render():
    doc = cq.load()
    version = cq.parse_version(VERSION_TEXT)
    L = ["/* GENERATED by tools/gen_catalog_test_cases.py from the reference reader",
         " * packaging/catalog_queries.py. Do not edit: change the cases in the tool. */",
         "#define CASE_VERSION_TEXT " + cstr(VERSION_TEXT), "",
         "static const struct q_case { const char *name, *key; const char *params[13];",
         "                             const char *sql; } q_cases[] = {"]
    for name, key_, params in QUERY_CASES:
        try:
            sql = final_sql(cq.query(doc, key_, version), params)
        except (cq.CatalogError, ValueError):
            sql = None                                  # the reference reader refuses it
        L.append("    { %s, %s, %s,\n      %s }," % (cstr(name), cstr(key_), pairs(params), cstr(sql)))
    L += ["};", "",
          "#define CASE_MAX_SRC 8", "#define CASE_MAX_COLS 20", "#define CASE_MAX_ROWS 6",
          "static const struct ddl_case {", "    const char *name, *object; const char *params[9];",
          "    int nsrc;                       /* the answers that the fake server has ready */",
          "    struct { const char *sql; int ncols; const char *names[CASE_MAX_COLS]; int nrows;",
          "             const char *vals[CASE_MAX_ROWS][CASE_MAX_COLS]; } src[CASE_MAX_SRC];",
          "    int nstmts;                     /* 0 = the reference reader refuses */",
          "    const char *stmts[8];", "} ddl_cases[] = {"]
    for name, obj_name, params, data in DDL_CASES:
        srcs = []

        def fetch(k, p, srcs=srcs, data=data):
            row = cq.query(doc, k, version)
            rows = data[k]
            srcs.append((final_sql(row, p), row["columns"], rows))
            return rows
        try:
            stmts = cq.render_ddl(doc, obj_name, version, params, fetch)
        except (cq.CatalogError, KeyError):
            stmts = []
        L.append("    { %s, %s, %s, %d, {" % (cstr(name), cstr(obj_name), pairs(params), len(srcs)))
        for sql, cols, rows in srcs:
            assert len(cols) <= 20 and len(rows) <= 6
            L.append("        { %s,\n          %d, { %s }, %d, {" % (
                cstr(sql), len(cols), ", ".join(cstr(c.upper()) for c in cols), len(rows)))
            for r in rows:
                L.append("            { %s }," % ", ".join(cstr(r.get(c)) for c in cols))
            L.append("        } },")
        L.append("      }, %d, { %s } }," % (len(stmts), ", ".join(cstr(s) for s in stmts) or "NULL"))
    L += ["};", ""]
    return "\n".join(L)


def main():
    text = render()
    if "--check" in sys.argv:
        with open(OUT, encoding="utf-8") as f:
            if f.read() != text:
                print("FAIL test/catalog_948_cases.h is stale: run tools/gen_catalog_test_cases.py")
                return 1
        print("ok   catalog test cases match the reference reader")
        return 0
    with open(OUT, "w", encoding="utf-8") as f:
        f.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
