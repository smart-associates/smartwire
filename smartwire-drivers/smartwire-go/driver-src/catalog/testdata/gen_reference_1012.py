#!/usr/bin/env python3
"""Make testdata/reference_1012.json with the reference reader (#1012).

The reference reader of catalog-queries.json is packaging/catalog_queries.py
of the repository. This script runs it on the recorded catalog answers of
testdata/record_1012_*.json and on a list of query builds, and writes what it
gives. The Go test reference_1012_test.go checks that the Go reader gives the
same SQL, the same values and the same DDL statements.

    python3 testdata/gen_reference_1012.py           write the file
    python3 testdata/gen_reference_1012.py --check   exit 1 when the file is stale
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, *[os.pardir] * 5))
sys.path.insert(0, os.path.join(ROOT, "packaging"))
import catalog_queries as cq  # noqa: E402

OUT = os.path.join(HERE, "reference_1012.json")
RECORDS = ["record_1012_nps112.json", "record_1012_nps72.json"]

# (key, params). A name with a double quote, a single quote, a '?', a ':name'
# and a placeholder of the file must stay inside its quotes.
BUILD_CASES = [
    ("nps_version", {}),
    ("databases", {}),
    ("databases", {"database_pattern": "SW%"}),
    ("schemas", {}),
    ("schemas", {"database": "DB1", "schema_pattern": "A\\_B%", "min_schemaid": 0}),
    ("tables", {}),
    ("tables", {"database": 'We"ird ?:x {IDENT:schema} {FROM}', "table_pattern": "O'Brien?%"}),
    ("tables", {"min_objid": "5"}),
    ("table", {"schema": "ADMIN", "relation": "T"}),
    ("table", {"database": "DB1", "schema": "ADMIN", "relation": "it's :schema ?"}),
    ("table", {"schema": "ADMIN"}),                                  # relation is required
    ("table", {"schema": "ADMIN", "relation": "T", "nope": 1}),      # unknown parameter
    ("table", {"database": "", "schema": "ADMIN", "relation": "T"}),  # empty identifier
    ("views", {"database": "DB1"}),
    ("view", {"schema": "S", "view": "V"}),
    ("columns", {"database": "DB1", "schema": "S", "relation": "T"}),
    ("distribution_columns", {"schema": "S", "relation": "T"}),
    ("organize_columns", {"database": "D B", "schema": "S", "relation": "T"}),
    ("primary_key", {"schema": "S", "relation": "T"}),
    ("unique_keys", {"schema": "S", "relation": "T"}),
    ("foreign_keys", {"database": "DB1", "schema": "S", "relation": "T"}),
    ("referencing_keys", {"schema": "S", "relation": "T"}),
    ("procedures", {"procedure_pattern": "P%"}),
    ("procedure_definition", {"schema": "S", "procedure": "P", "arguments": "(INTEGER)"}),
    ("synonyms", {}),
    ("synonym", {"schema": "S", "synonym": "X"}),
    ("sequences", {"database": "DB1", "sequence_pattern": "SEQ%"}),
    ("sequence_attributes", {"database": "DB1", "schema": "S", "sequence": 'Se"q'}),
    ("sequence_attributes", {"schema": "S", "sequence": "SEQ"}),     # database is required
    # The catalog extension (CATALOG-AND-LOAD.md section 3).
    ("table_sizes", {}),
    ("table_sizes", {"database": "DB1", "schema_pattern": "S%", "table_pattern": "T_%", "min_objid": 0}),
    ("sessions", {"user_pattern": "AD%"}),
    ("running_queries", {}),
    ("query_history", {"database_pattern": "SW%"}),
    ("users", {"user_pattern": "U%"}),
    ("groups", {}),
    ("group_members", {"group_pattern": "G%", "user_pattern": "U%"}),
    ("functions", {"database": "DB1", "function_pattern": "F%"}),
    ("aggregates", {"schema_pattern": "S"}),
    ("objects", {"object_pattern": "O%", "objtype_pattern": "VIEW"}),
    ("external_table", {"database": "DB1", "schema": "S", "relation": "X"}),
    ("external_table", {"schema": "S"}),                             # relation is required
]
BUILD_VERSIONS = ["7.2.1.11", "11.2.1.10"]


def reference():
    doc = cq.load(os.path.join(HERE, os.pardir, "catalog-queries.json"))
    errors = cq.validate(doc)
    if errors:
        raise SystemExit("the copy of catalog-queries.json is not valid: %s" % errors)
    out = {"_about": "Made by testdata/gen_reference_1012.py with the reference reader "
                     "packaging/catalog_queries.py. Do not edit: run the script again.",
           "builds": [], "records": {}}
    for version in BUILD_VERSIONS:
        for key, params in BUILD_CASES:
            case = {"version": version, "key": key, "params": params}
            try:
                case["sql"], case["values"] = cq.build(cq.query(doc, key, version), params)
            except (cq.CatalogError, ValueError) as exc:
                case["error"] = str(exc)
            out["builds"].append(case)
    for name in RECORDS:
        with open(os.path.join(HERE, name), encoding="utf-8") as handle:
            rec = json.load(handle)
        answers = {}
        for q in rec["queries"]:
            cols = [c.lower() for c in q["columns"]]
            answers[(q["sql"], json.dumps(q["args"]))] = [dict(zip(cols, r)) for r in q["rows"]]

        def fetch(key, params, version=rec["version"]):
            sql, values = cq.build(cq.query(doc, key, version), params)
            try:
                return answers[(sql, json.dumps(values))]
            except KeyError:
                raise SystemExit("%s: the reference reader built a query that the record does not have:\n%s\n%r"
                                 % (name, sql, values))
        out["records"][name] = [
            {"object": r["object"], "params": r["params"],
             "statements": cq.render_ddl(doc, r["object"], rec["version"], r["params"], fetch)}
            for r in rec["rendered"]]
    # The list queries of an export of an empty schema: the order, the schema
    # check and the (escaped) parameters come from ddl.export. The names
    # follow the identifier_folds section: a plain name folds to the
    # identifier_case of the server, a quoted name keeps its case.
    out["exports"] = []
    check_key = doc["ddl"]["export"]["schema_check"]["list_query"]
    for version in BUILD_VERSIONS:
        for database, schema, objects, case, stored in [
                (None, "MY_S", None, "UPPERCASE", "MY_S"),
                ("DB1", "S", ["view", "table"], "UPPERCASE", "S"),
                (None, "my_s", None, "UPPERCASE", "MY_S"),
                ("db1", "s", ["view", "table"], "UPPERCASE", "S"),
                (None, '"My_s"', None, "UPPERCASE", "My_s"),
                (None, "MY_S", None, "LOWERCASE", "my_s")]:
            calls = []

            def fetch(key, params, version=version, calls=calls, stored=stored):
                sql, values = cq.build(cq.query(doc, key, version), params)
                calls.append({"sql": sql, "values": values})
                # The schema check needs a row with the exact name.
                return [{"schema": stored}] if key == check_key else []
            cq.export_ddl(doc, version, schema, fetch, database=database, objects=objects,
                          identifier_case=case)
            out["exports"].append({"version": version, "database": database, "schema": schema,
                                   "objects": objects, "identifier_case": case, "stored": stored,
                                   "queries": calls})
    # The name fold: the same names for every identifier_case of the file and
    # one that it does not have. An unknown case or a bad quoted name is an
    # error.
    out["folds"] = []
    for case in ["UPPERCASE", "LOWERCASE", "MIXED"]:
        for name in ["admin", "Admin", "ADMIN", "icx_stra\u00dfe", "ICX_STRA\u00dfE", "\u0130stanbul",
                     "i\u0307", "\u1fb3", "\u0149", "\ufb01", "caf\u00e9", "\u03c3\u03c2", "O'Brien",
                     '"Quoted"', '"a""b"', '"O\'Brien"', '"ADMIN"', '"admin"', '"', '"abc', '"a"b"', 'abc"',
                     '"a"x"', ""]:
            case_out = {"identifier_case": case, "name": name}
            try:
                case_out["folded"] = cq.fold_name(doc, case, name)
            except cq.CatalogError as exc:
                case_out["error"] = str(exc)
            out["folds"].append(case_out)
    return json.dumps(out, indent=1, ensure_ascii=False, sort_keys=True) + "\n"


def main():
    text = reference()
    if "--check" in sys.argv[1:]:
        with open(OUT, encoding="utf-8") as handle:
            if handle.read() != text:
                print("FAIL testdata/reference_1012.json is stale: run testdata/gen_reference_1012.py")
                return 1
        print("ok   testdata/reference_1012.json is what the reference reader gives")
        return 0
    with open(OUT, "w", encoding="utf-8") as handle:
        handle.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
