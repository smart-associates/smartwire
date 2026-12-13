"""Live proof of smartwire-drivers/catalog-queries.json (#943).

Runs every active query of the file, and every active DDL rule, against real
NPS appliances with the smartwire-python driver of this repository:

1. Make the test objects (names I943_*): two tables with keys, DISTRIBUTE ON
   and ORGANIZE ON, NOT NULL and DEFAULT, a RANDOM table, a view, a procedure,
   a sequence, a synonym, and quoted names (mixed case, a reserved word, an
   embedded double quote) with a foreign key of two columns.
2. Run each query; check the result columns against the file and the values
   against the objects. Run each {FROM} query also as "<database>"..view and
   check the same rows. Check that each xdb_view exists (a "Permission
   denied" answer proves that it exists).
3. Render the DDL of each object, drop the objects, run the DDL, and compare
   the catalog rows before and after.
4. Drop every test object.

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_DB
(required), SMARTWIRE_TEST_PORT (default 5480), and SMARTWIRE_TEST_USER with
SMARTWIRE_TEST_PASSWORD, or SMARTWIRE_TEST_KERBEROS=1 with
SMARTWIRE_TEST_KRB_USER. Exit codes: 0 = pass on every host; 1 = a check
failed; 2 = no host or no database is set.
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, os.pardir, os.pardir)
sys.path.insert(0, os.path.join(ROOT, "packaging"))
sys.path.insert(0, os.path.join(ROOT, "smartwire-drivers", "smartwire-python", "driver-src"))
import catalog_queries as cq  # noqa: E402
import smartwire  # noqa: E402
sys.path.insert(0, HERE)
import catalog_ext_live  # noqa: E402

FAILS = []

SETUP = [
    "CREATE TABLE I943_PARENT (ID INTEGER NOT NULL, CODE VARCHAR(10) NOT NULL,"
    " CONSTRAINT I943_PARENT_PK PRIMARY KEY (ID), CONSTRAINT I943_PARENT_UQ UNIQUE (CODE)) DISTRIBUTE ON (ID)",
    "CREATE TABLE I943_T (ID INTEGER NOT NULL, CUST VARCHAR(20) NOT NULL DEFAULT 'x',"
    " AMT NUMERIC(12,3) DEFAULT 0, CREATED TIMESTAMP DEFAULT NOW(), PID INTEGER,"
    " NOTE NATIONAL CHARACTER VARYING(30), CONSTRAINT I943_T_PK PRIMARY KEY (ID, CUST),"
    " CONSTRAINT I943_T_UQ UNIQUE (AMT, CREATED), CONSTRAINT I943_T_FK FOREIGN KEY (PID)"
    " REFERENCES I943_PARENT (ID) ON DELETE CASCADE) DISTRIBUTE ON (CUST, ID) ORGANIZE ON (CREATED, AMT)",
    "CREATE TABLE I943_R (X INTEGER) DISTRIBUTE ON RANDOM",
    # Quoted names: mixed case, a reserved word, a space and a hyphen, and a
    # foreign key of two columns. NPS refuses a double quote inside a name
    # ("invalid character", 7.2 and 11.2), so no test name holds one.
    'CREATE TABLE "I943_Mixed" ("select" INTEGER NOT NULL, "Col Q-x" VARCHAR(20) NOT NULL, "lower_c" INTEGER,'
    ' CONSTRAINT "i943_mixed_fk" FOREIGN KEY ("select", "Col Q-x") REFERENCES I943_T (ID, CUST))'
    ' DISTRIBUTE ON ("Col Q-x") ORGANIZE ON ("lower_c")',
    'CREATE TABLE "I943 Q-T" ("A b" INTEGER) DISTRIBUTE ON RANDOM',
    'CREATE VIEW "I943_vMixed" AS SELECT "select", "Col Q-x" FROM "I943_Mixed"',
    "CREATE SYNONYM I943_S FOR I943_T",
    "COMMENT ON TABLE I943_T IS 'issue 943 table'",
    "COMMENT ON COLUMN I943_T.CUST IS 'customer''s name'",
    "CREATE VIEW I943_V AS SELECT ID, CUST FROM I943_T WHERE AMT > 0",
    "COMMENT ON VIEW I943_V IS 'issue 943 view'",
    "CREATE SEQUENCE I943_SEQ AS BIGINT START WITH 5 INCREMENT BY 3 MINVALUE 1 MAXVALUE 1000 CYCLE",
    "CREATE OR REPLACE PROCEDURE I943_P(INTEGER, VARCHAR(20)) RETURNS INTEGER EXECUTE AS CALLER"
    " LANGUAGE NZPLSQL AS\nBEGIN_PROC\nDECLARE\n  n ALIAS FOR $1;\nBEGIN\n  RETURN n + 1;\nEND;\nEND_PROC",
    "COMMENT ON PROCEDURE I943_P(INTEGER, VARCHAR(20)) IS 'issue 943 procedure'",
]
# Dependants first.
DROPS = ["DROP SYNONYM I943_S", "DROP VIEW I943_V", 'DROP VIEW "I943_vMixed"',
         "DROP PROCEDURE I943_P(INTEGER, VARCHAR(20))", "DROP SEQUENCE I943_SEQ", 'DROP TABLE "I943_Mixed"',
         'DROP TABLE "I943 Q-T"', "DROP TABLE I943_T", "DROP TABLE I943_PARENT", "DROP TABLE I943_R"]
TABLES = ["I943_PARENT", "I943_R", "I943_T", "I943_Mixed", "I943 Q-T"]
# A re-create changes the object ids. PROCEDURESIGNATURE keeps the name as the
# CREATE wrote it: the rendered DDL quotes it, so "I943_P"(...) follows I943_P(...).
VOLATILE = {"objid", "createdate", "schemaid", "proceduresignature"}


def check(label, what, ok, detail=""):
    print("%s %s %-44s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


class Runner:
    def __init__(self, cur, doc, version):
        self.cur, self.doc, self.version = cur, doc, version

    def run_sql(self, sql, values=()):
        self.cur.execute(sql, tuple(values)) if values else self.cur.execute(sql)
        names = [d[0].lower() for d in self.cur.description]
        return names, [dict(zip(names, r)) for r in self.cur.fetchall()]

    def fetch(self, key, params):
        sql, values = cq.build(cq.query(self.doc, key, self.version), params)
        return self.run_sql(sql, values)[1]


def snapshot(r, db, schema):
    """The catalog rows of every test object, without the values that a re-create changes."""
    out = {}
    calls = [("table", "relation", n) for n in TABLES]
    calls += [(k, "relation", n) for k in ("columns", "distribution_columns", "organize_columns", "primary_key",
                                          "unique_keys", "foreign_keys", "referencing_keys")
              for n in TABLES]
    calls += [("columns", "relation", "I943_V"), ("view", "view", "I943_V"),
              ("columns", "relation", "I943_vMixed"), ("view", "view", "I943_vMixed"),
              ("synonym", "synonym", "I943_S"),
              ("procedure_definition", "procedure", "I943_P")]
    extra = {"procedure_definition": {"arguments": "(INTEGER, CHARACTER VARYING(20))"}}
    for key, pname, name in calls:
        rows = r.fetch(key, dict(extra.get(key, {}), database=db, schema=schema, **{pname: name}))
        out[(key, name)] = [{k: v for k, v in row.items() if k not in VOLATILE} for row in rows]
    out[("sequence_attributes", "I943_SEQ")] = r.fetch(
        "sequence_attributes", {"database": db, "schema": schema, "sequence": "I943_SEQ"})
    return out


def run(label, host, db):
    if os.environ.get("SMARTWIRE_TEST_KERBEROS") == "1":
        conn = smartwire.connect(host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
                                 database=db, user=os.environ["SMARTWIRE_TEST_KRB_USER"],
                                 kerberos=True, logLevel=40)
    else:
        conn = smartwire.connect(host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
                                 database=db, user=os.environ["SMARTWIRE_TEST_USER"],
                                 password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40)
    conn.autocommit = True
    cur = conn.cursor()
    doc = cq.load()
    cur.execute("SELECT version()")
    version = cq.parse_version(cur.fetchall()[0][0])
    label = "%s %s" % (label, ".".join(map(str, version[:2])))
    r = Runner(cur, doc, version)

    def drop_all():
        for q in DROPS:
            try:
                cur.execute(q)
            except smartwire.Error:
                pass  # the object is not there: nothing to drop
    try:
        drop_all()
        for q in SETUP:
            cur.execute(q)
        cur.execute("SELECT current_schema")
        schema = cur.fetchall()[0][0]
        query_checks(label, r, doc, version, db, schema)
        quoted_name_checks(label, r, db, schema)
        ddl_round_trip(label, r, doc, version, db, schema)
    finally:
        drop_all()
        cur.execute("SELECT count(*) FROM _v_object_data WHERE objname LIKE 'I943%'")
        left = cur.fetchall()[0][0]
        check(label, "every test object dropped", left == 0, "%s left" % left)
        conn.close()


def query_checks(label, r, doc, version, db, schema):
    s = {"schema": schema}
    sig = "I943_P(INTEGER, CHARACTER VARYING(20))"
    calls = {
        "nps_version": {},
        "identifier_case": {},
        "databases": {"database_pattern": db},
        "schemas": {"schema_pattern": schema},
        "tables": {"schema_pattern": schema, "table_pattern": "I943%"},
        "table": dict(s, relation="I943_T"),
        "views": {"schema_pattern": schema, "view_pattern": "I943%"},
        "view": dict(s, view="I943_V"),
        "columns": dict(s, relation="I943_T"),
        "distribution_columns": dict(s, relation="I943_T"),
        "organize_columns": dict(s, relation="I943_T"),
        "primary_key": dict(s, relation="I943_T"),
        "unique_keys": dict(s, relation="I943_T"),
        "foreign_keys": dict(s, relation="I943_T"),
        "referencing_keys": dict(s, relation="I943_PARENT"),
        "procedures": {"schema_pattern": schema, "procedure_pattern": "I943%"},
        "procedure_definition": dict(s, procedure="I943_P", arguments="(INTEGER, CHARACTER VARYING(20))"),
        "synonyms": {"schema_pattern": schema, "synonym_pattern": "I943%"},
        "synonym": dict(s, synonym="I943_S"),
        "sequences": {"schema_pattern": schema, "sequence_pattern": "I943%"},
        "sequence_attributes": {"database": db, "schema": schema, "sequence": "I943_SEQ"},
    }
    col = lambda rows, f: [x[f] for x in rows]  # noqa: E731
    expect = {
        "nps_version": lambda rows: rows[0]["version"].startswith("Release"),
        "identifier_case": lambda rows: len(rows) == 1 and rows[0]["identifier_case"] in ("UPPERCASE", "LOWERCASE"),
        "databases": lambda rows: col(rows, "database") == [db],
        "schemas": lambda rows: col(rows, "schema") == [schema],
        "tables": lambda rows: sorted(col(rows, "tablename")) == sorted(TABLES),
        "table": lambda rows: len(rows) == 1 and rows[0]["description"] == "issue 943 table",
        "views": lambda rows: sorted(col(rows, "viewname")) == ["I943_V", "I943_vMixed"]
        and [x["description"] for x in rows if x["viewname"] == "I943_V"] == ["issue 943 view"],
        "view": lambda rows: len(rows) == 1 and "I943_T" in rows[0]["definition"],
        "columns": lambda rows: col(rows, "attname") == ["ID", "CUST", "AMT", "CREATED", "PID", "NOTE"]
        and [cq.is_true(x) for x in col(rows, "attnotnull")] == [True, True, False, False, False, False]
        and "'x'" in rows[1]["coldefault"] and rows[2]["coldefault"] == "0"
        and rows[2]["format_type"] == "NUMERIC(12,3)" and rows[1]["description"] == "customer's name",
        "distribution_columns": lambda rows: col(rows, "attname") == ["CUST", "ID"],
        "organize_columns": lambda rows: col(rows, "attname") == ["CREATED", "AMT"],
        "primary_key": lambda rows: col(rows, "attname") == ["ID", "CUST"]
        and set(col(rows, "constraintname")) == {"I943_T_PK"},
        "unique_keys": lambda rows: col(rows, "attname") == ["AMT", "CREATED"],
        "foreign_keys": lambda rows: [(x["attname"], x["pkrelation"], x["pkattname"], x["del_type"])
                                      for x in rows] == [("PID", "I943_PARENT", "ID", "CASCADE")],
        "referencing_keys": lambda rows: col(rows, "constraintname") == ["I943_T_FK"],
        "procedures": lambda rows: col(rows, "proceduresignature") == [sig]
        and not cq.is_true(rows[0]["executedasowner"]),
        "procedure_definition": lambda rows: len(rows) == 1 and "RETURN n + 1;" in rows[0]["proceduresource"],
        "synonyms": lambda rows: col(rows, "refobjname") == ["I943_T"],
        "synonym": lambda rows: [(x["refdatabase"], x["refschema"], x["refobjname"]) for x in rows]
        == [(db, schema, "I943_T")],
        "sequences": lambda rows: col(rows, "seqname") == ["I943_SEQ"],
        "sequence_attributes": lambda rows: [(x["data_type"], x["start_with"], x["increment_by"], x["min_value"],
                                              x["max_value"], cq.is_true(x["is_cycled"])) for x in rows]
        == [("BIGINT", 5, 3, 1, 1000, True)],
    }
    # catalog_ext_live.py proves the keys of the catalog extension (CATALOG-AND-LOAD.md section 3).
    keys = sorted({q["key"] for q in doc["queries"]} - set(catalog_ext_live.KEYS))
    check(label, "every key has a live check", set(keys) == set(calls), str(sorted(set(keys) ^ set(calls))))
    for key in keys:
        try:
            row = cq.query(doc, key, version)
        except cq.CatalogError as exc:
            check(label, key, False, str(exc))
            continue
        try:
            sql, values = cq.build(row, calls.get(key, {}))
            names, rows = r.run_sql(sql, values)
            ok_cols = names == row["columns"]
            ok_vals = expect[key](rows)
            detail = "%d rows" % len(rows)
            if not ok_cols:
                detail += "; columns %s" % names
            if not ok_vals:
                detail += "; rows %s" % rows[:4]
            if "{FROM}" in row["sql"] and "database" not in calls.get(key, {}):
                sql2, values2 = cq.build(row, dict(calls[key], database=db))
                same = r.run_sql(sql2, values2)[1] == rows
                detail += "; \"db\"..view %s" % ("same rows" if same else "OTHER ROWS")
                ok_vals = ok_vals and same
            check(label, key, ok_cols and ok_vals, detail)
        except Exception as exc:  # a failed query is a failed check, never an empty result
            check(label, key, False, "%s: %s" % (type(exc).__name__, str(exc).splitlines()[0][:120]))
        if row.get("xdb_view"):
            try:
                r.run_sql("SELECT * FROM %s WHERE 1=0" % row["xdb_view"])
                state = "readable"
            except smartwire.Error as exc:
                state = "Permission denied" if "Permission denied" in str(exc) else str(exc).splitlines()[0][:80]
            check(label, "%s exists" % row["xdb_view"], state in ("readable", "Permission denied"), state)


def quoted_name_checks(label, r, db, schema):
    s = {"schema": schema}
    cols = r.fetch("columns", dict(s, relation="I943_Mixed"))
    check(label, "columns of a mixed-case quoted table", [x["attname"] for x in cols] == ["select", "Col Q-x", "lower_c"],
          str([x["attname"] for x in cols]))
    fk = r.fetch("foreign_keys", dict(s, relation="I943_Mixed"))
    got = [(x["constraintname"], x["conseq"], x["attname"], x["pkrelation"], x["pkattname"]) for x in fk]
    check(label, "foreign key of two columns", got == [("i943_mixed_fk", 1, "select", "I943_T", "ID"),
                                                       ("i943_mixed_fk", 2, "Col Q-x", "I943_T", "CUST")], str(got))
    dist = [x["attname"] for x in r.fetch("distribution_columns", dict(s, relation="I943_Mixed"))]
    check(label, "DISTRIBUTE ON a quoted column", dist == ["Col Q-x"], str(dist))
    one = r.fetch("table", dict(s, relation="I943 Q-T"))
    check(label, "table with a space and a hyphen in its name", [x["tablename"] for x in one] == ["I943 Q-T"])
    # The LIKE escape of parameter_contract: an escaped '_' matches only '_'.
    # "I943 Q-T": an unescaped '_' matches the space and the hyphen.
    plain = [x["tablename"] for x in r.fetch("tables", {"schema_pattern": schema, "table_pattern": "I943_Q_T"})]
    lit = [x["tablename"] for x in r.fetch("tables", {"schema_pattern": schema, "table_pattern": "I943\\_Q\\_T"})]
    check(label, "LIKE escape: \\_ matches only '_'", plain == ["I943 Q-T"] and lit == [], "%s %s" % (plain, lit))
    # None means the default, not a NULL bind (review of #966).
    anyschema = [x["tablename"] for x in r.fetch("tables", {"schema_pattern": None, "table_pattern": "I943%",
                                                            "min_objid": None})]
    check(label, "None takes the default", sorted(anyschema) == sorted(TABLES), str(anyschema))
    # The table DDL rule refuses an object that is not there.
    try:
        cq.render_ddl(r.doc, "table", r.version, dict(s, database=db, relation="I943_NONE"), r.fetch)
        check(label, "DDL refuses a missing table", False, "rendered")
    except cq.CatalogError as exc:
        check(label, "DDL refuses a missing table", True, str(exc)[:60])


def ddl_round_trip(label, r, doc, version, db, schema):
    base = {"database": db, "schema": schema}
    plan = [("table", dict(base, relation=n)) for n in TABLES]
    plan += [("view", dict(base, view="I943_V")), ("view", dict(base, view="I943_vMixed")),
            ("procedure", dict(base, procedure="I943_P", arguments="(INTEGER, CHARACTER VARYING(20))")),
            ("sequence", dict(base, sequence="I943_SEQ")), ("synonym", dict(base, synonym="I943_S"))]
    before = snapshot(r, db, schema)
    scripts = []
    for obj, params in plan:
        stmts = cq.render_ddl(doc, obj, version, params, r.fetch)
        scripts.append((obj, params, stmts))
    print("---- %s rendered DDL\n%s\n----" % (label, "\n".join(s for _, _, st in scripts for s in st)))
    for q in DROPS:
        r.cur.execute(q)
    for obj, params, stmts in scripts:
        try:
            for st in stmts:
                r.cur.execute(st)
            check(label, "DDL %s %s runs" % (obj, list(params.values())[-1]), True, "%d statements" % len(stmts))
        except smartwire.Error as exc:
            check(label, "DDL %s %s runs" % (obj, list(params.values())[-1]), False, str(exc).splitlines()[0][:120])
    after = snapshot(r, db, schema)
    for k in before:
        check(label, "round trip %s %s" % k, before[k] == after[k],
              "" if before[k] == after[k] else "before %s after %s" % (before[k], after[k]))


def main():
    hosts = [h.strip() for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h.strip()]
    db = os.environ.get("SMARTWIRE_TEST_DB")
    if not hosts or not db:
        print("SKIP: set SMARTWIRE_TEST_HOSTS and SMARTWIRE_TEST_DB")
        return 2
    for i, host in enumerate(hosts):
        try:
            run("host%d" % (i + 1), host, db)
        except Exception as exc:
            check("host%d" % (i + 1), "run", False, "%s: %s" % (type(exc).__name__, exc))
    print("%d checks failed" % len(FAILS) if FAILS else "all checks passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
