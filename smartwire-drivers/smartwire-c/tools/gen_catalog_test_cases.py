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
    # (CATALOG-AND-LOAD.md section 3) the lists of the extension
    ("table_sizes: the defaults", "table_sizes", {}),
    ("table_sizes: patterns", "table_sizes", {"schema_pattern": "ADMIN", "table_pattern": "I948%"}),
    ("sessions: patterns", "sessions", {"user_pattern": "A%", "database_pattern": "SW%"}),
    ("running_queries", "running_queries", {}),
    ("query_history", "query_history", {"user_pattern": "A%"}),
    ("users", "users", {"user_pattern": "A%"}),
    ("groups", "groups", {"group_pattern": "G%"}),
    ("group_members", "group_members", {"group_pattern": "G%", "user_pattern": "U%"}),
    ("functions", "functions", {"function_pattern": "F%"}),
    ("aggregates", "aggregates", {"aggregate_pattern": "A%"}),
    ("objects", "objects", {"object_pattern": "O%", "objtype_pattern": "EXTERNAL TABLE"}),
    ("plain_views", "plain_views", {"database": "D2", "view_pattern": "V%"}),
    ("external_table", "external_table", {"schema": "ADMIN", "relation": "I948_E"}),
    ("external_table: no relation", "external_table", {"schema": "ADMIN"}),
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

EXT = {"database": "TESTDB", "schema": "ADMIN", "tablename": "I948_E", "description": None,
       "dataobject": "/tmp/i948 data.csv", "delim": "|", "escape": None,
       "nullvalue": "NULL", "nullvalue_given": "t", "quotedvalue": "DOUBLE", "requirequotes": "t",
       "maxerrors": "5", "maxrows": None, "skiprows": "1", "fillrecord": "f", "truncstring": "t",
       "crinstring": "f", "ctrlchars": "f", "lfinstring": "f", "ignorezero": "f", "datestyle": "YMD",
       "datedelim": "-", "timestyle": "24HOUR", "timedelim": ":", "datetimedelim": " ",
       "meridiandelim": "", "decimaldelim": None, "boolstyle": "1_0", "encoding": "INTERNAL",
       "y2base": None, "logdir": "/tmp", "remotesource": None, "socketbufsize": None,
       "includezeroseconds": "f", "timeextrazeros": "f", "disablenfc": "f", "includeheader": "f",
       "adjustdistzeroint": "f", "recorddelim": None, "recorddelim_given": "f", "format": "TEXT",
       "compress": "FALSE", "other_options": "NONE", "dataobject_quote": "NO"}
EP = {"schema": "ADMIN", "relation": "I948_E"}
ECOLS = [dict(col(1, "ID", "INTEGER", "t"), relation="I948_E", relation_type="EXTERNAL TABLE"),
         dict(col(2, "NAME", "CHARACTER VARYING(20)", "f", None, "the name"), relation="I948_E",
              relation_type="EXTERNAL TABLE")]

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
    ("external_table: every option, a comment", "external_table", EP,
     {"external_table": [dict(EXT, description="the external table")], "columns": ECOLS}),
    ("external_table: another database", "external_table", dict(EP, database="D2"),
     {"external_table": [EXT], "columns": ECOLS[:1]}),
    ("external_table: a fixed-length table is refused", "external_table", EP,
     {"external_table": [dict(EXT, format="FIXED")], "columns": ECOLS}),
    ("external_table: a compressed table is refused", "external_table", EP,
     {"external_table": [dict(EXT, compress="TRUE")], "columns": ECOLS}),
    ("external_table: an option that the rule does not render is refused", "external_table", EP,
     {"external_table": [dict(EXT, other_options="SET")], "columns": ECOLS}),
    ("external_table: a DATAOBJECT path with a quote is refused", "external_table", EP,
     {"external_table": [dict(EXT, dataobject_quote="YES")], "columns": ECOLS}),
    ("external_table: a NULL DATAOBJECT is an error, not an empty literal", "external_table", EP,
     {"external_table": [dict(EXT, dataobject=None)], "columns": ECOLS}),
    ("external_table: no such external table", "external_table", EP, {"external_table": []}),
]

# The DDL export (CATALOG-AND-LOAD.md section 5). (name, database, schema, objects, identifier_case,
# data, err): data = {query key: rows}; err = a text of the error that the C port must give, or None.
SCH = {"database": "TESTDB", "schema": "ADMIN", "owner": "ADMIN", "schemaid": "300000"}
SEQL = {"database": "TESTDB", "schema": "ADMIN", "seqname": "S1", "owner": "ADMIN", "objid": "300005"}
TL = [dict(T, tablename="I948_B", objid="300020"), dict(T, tablename="I948_A", objid="300010")]
EXTL = dict(T, tablename="I948_E", objtype="EXTERNAL TABLE", objid="300030")
VIEWL = {"database": "TESTDB", "schema": "ADMIN", "viewname": "I948_V", "objtype": "VIEW",
         "owner": "ADMIN", "description": None, "objid": "300040"}
PROCL = {k: PROC[k] for k in ("database", "schema", "procedure", "proceduresignature", "arguments",
                              "returns", "varargs", "executedasowner", "owner", "description")}
PROCL.update(numargs="1", objid="300050")
SYNL = dict(SYN, objid="300060")


def serve(data, key, params):
    """The rows that a fake server gives for a catalog query of the export."""
    if key == "tables":
        return [r for r in data["tables"] if r["objtype"] == params["objtype_pattern"]]
    if key == "table":
        return [dict(T, tablename=params["relation"])]
    return data[key]


EXPORT_DATA = {
    "schemas": [SCH], "sequences": [SEQL], "tables": TL + [EXTL], "plain_views": [VIEWL],
    "procedures": [PROCL], "synonyms": [SYNL],
    "sequence_attributes": [SEQ], "view": [VIEW], "procedure_definition": [PROC], "synonym": [SYN],
    "external_table": [EXT], "columns": [col(1, "ID", "INTEGER")],
    "primary_key": [], "unique_keys": [], "foreign_keys": [], "distribution_columns": [],
    "organize_columns": [],
}

EXPORT_CASES = [
    ("every kind, in the order of the file", None, "ADMIN", None, "UPPERCASE", EXPORT_DATA, None),
    ("a plain lower-case schema folds to the upper-case schema", None, "admin", ["sequence", "synonym"],
     "UPPERCASE", EXPORT_DATA, None),
    ("a LOWERCASE server folds to lower case", "Db2", "ADMIN", ["synonym"], "LOWERCASE",
     dict(EXPORT_DATA, schemas=[dict(SCH, schema="admin")], synonyms=[dict(SYNL, schema="admin")]), None),
    ("the kinds fold to lower case; the file order holds", None, '"ADMIN"', ["VIEW", "Sequence"], None,
     EXPORT_DATA, None),
    ("a quoted schema keeps its case: no such schema", None, '"admin"', None, None,
     dict(EXPORT_DATA, schemas=[]), "found no schema"),
    ("an existing schema with no object: an empty list", None, '"ADMIN"', None, None,
     dict(EXPORT_DATA, sequences=[], tables=[], plain_views=[], procedures=[], synonyms=[]), None),
    ("a schema that LIKE finds but that is not the name: not found", None, '"ADMIN"', None, None,
     dict(EXPORT_DATA, schemas=[dict(SCH, schema="ADMIN2")]), "found no schema"),
    ("a guard refuses a listed view: an error that names it", None, '"ADMIN"', ["view"], None,
     dict(EXPORT_DATA, view=[dict(VIEW, objtype="MATERIALIZED VIEW")]), "DDL export of view"),
    ("a listed object that is gone: an error that names it", None, '"ADMIN"', ["synonym"], None,
     dict(EXPORT_DATA, synonym=[]), "DDL export of synonym"),
    ("a schema with an underscore: the list pattern is escaped", None, '"MY_S"', ["synonym"], None,
     dict(EXPORT_DATA, schemas=[dict(SCH, schema="MY_S")], synonyms=[]), None),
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
          "#define CASE_MAX_SRC 8", "#define CASE_MAX_COLS 48", "#define CASE_MAX_ROWS 6",
          "#define CASE_MAX_EXP_SRC 32",
          "/* One answer of the fake server, and the SQL that the client must send for it. */",
          "typedef struct { const char *sql; int ncols; const char *names[CASE_MAX_COLS]; int nrows;",
          "                 const char *vals[CASE_MAX_ROWS][CASE_MAX_COLS]; } case_src;",
          "static const struct ddl_case {", "    const char *name, *object; const char *params[9];",
          "    int nsrc;                       /* the answers that the fake server has ready */",
          "    case_src src[CASE_MAX_SRC];",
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
            assert len(cols) <= 48 and len(rows) <= 6
            L.append("        { %s,\n          %d, { %s }, %d, {" % (
                cstr(sql), len(cols), ", ".join(cstr(c.upper()) for c in cols), len(rows)))
            for r in rows:
                L.append("            { %s }," % ", ".join(cstr(r.get(c)) for c in cols))
            L.append("        } },")
        L.append("      }, %d, { %s } }," % (len(stmts), ", ".join(cstr(s) for s in stmts) or "NULL"))
    L += ["};", ""]
    L += ["static const struct exp_case {",
          "    const char *name, *database, *schema;",
          "    const char *objects[8];         /* NULL-ended; used only when has_objects */",
          "    int has_objects;",
          "    const char *icase;              /* the identifier_case that the server answers; NULL: the call is",
          "                                       fully quoted and sends no identifier_case query */",
          "    int nsrc;", "    case_src src[CASE_MAX_EXP_SRC];",
          "    int nstmts;                     /* -1 = the reference reader refuses */",
          "    const char *stmts[16];", "    const char *err_has;            /* a text in the error, when it refuses */",
          "} exp_cases[] = {"]
    for name, db, schema, objects, icase, data, err in EXPORT_CASES:
        srcs = []

        def fetch(k, p, srcs=srcs, data=data):
            row = cq.query(doc, k, version)
            rows = serve(data, k, p)
            srcs.append((final_sql(row, p), row["columns"], rows))
            return rows
        try:
            stmts = cq.export_ddl(doc, version, schema, fetch, database=db, objects=objects,
                                  identifier_case=icase or "UPPERCASE")
        except (cq.CatalogError, KeyError):
            stmts = None
        assert (stmts is None) == (err is not None), name
        assert len(srcs) <= 32
        L.append("    { %s, %s, %s,\n      { %s }, %d, %s, %d, {" % (
            cstr(name), cstr(db), cstr(schema), ", ".join([cstr(o) for o in objects or []] + ["NULL"]),
            1 if objects is not None else 0, cstr(icase), len(srcs)))
        for sql, cols, rows in srcs:
            assert len(cols) <= 48 and len(rows) <= 6
            L.append("        { %s,\n          %d, { %s }, %d, {" % (
                cstr(sql), len(cols), ", ".join(cstr(c.upper()) for c in cols), len(rows)))
            for r in rows:
                L.append("            { %s }," % ", ".join(cstr(r.get(c)) for c in cols))
            L.append("        } },")
        L.append("      }, %d, { %s }, %s }," % (-1 if stmts is None else len(stmts),
                                               ", ".join(cstr(x) for x in (stmts or [])) or "NULL", cstr(err)))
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
