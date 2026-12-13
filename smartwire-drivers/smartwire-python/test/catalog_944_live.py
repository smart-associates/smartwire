"""Live: the catalog API and the DDL reconstruction (issue #944).

On each host, through smartwire.catalog only:

1. Make the test objects (names I944_*): tables with keys, DISTRIBUTE ON,
   ORGANIZE ON, NOT NULL, DEFAULT and comments, quoted names (mixed case, a
   reserved word, a space and a hyphen), two views, a synonym, a sequence
   and a procedure.
2. Read them with databases(), schemas(), tables(), views(), columns(),
   keys(), procedures(), synonyms() and sequences(), with and without
   database=.
3. Error paths: a relation that is not there raises ObjectNotFoundError
   (columns, keys, ddl); a database that is not there raises the server
   error, never an empty list; inside a transaction the connection stays
   usable after a not-found.
4. Round trip: reconstruct the DDL of every object, drop the objects, run
   the DDL, and compare the catalog rows before and after. A column
   default and a view literal with a quote, a backslash and a semicolon
   come back as the same data.
5. Drop every test object.

Small catalog reads only; no cancel and no timeout is used.

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (required),
SMARTWIRE_TEST_PORT (default 5480).
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402
from smartwire import catalog  # noqa: E402

FAILS = []
ARGS = "(INTEGER, CHARACTER VARYING(20))"


def Q(name):
    """A named catalog function folds a plain name; the test objects have
    mixed case, so the exact name goes in double quotes."""
    return '"%s"' % name.replace('"', '""')

SETUP = [
    "CREATE TABLE I944_PARENT (ID INTEGER NOT NULL, CODE VARCHAR(10) NOT NULL,"
    " CONSTRAINT I944_PARENT_PK PRIMARY KEY (ID),"
    " CONSTRAINT I944_PARENT_UQ UNIQUE (CODE)) DISTRIBUTE ON (ID)",
    "CREATE TABLE I944_T (ID INTEGER NOT NULL,"
    " CUST VARCHAR(20) NOT NULL DEFAULT 'x', AMT NUMERIC(12,3) DEFAULT 0,"
    " CREATED TIMESTAMP DEFAULT NOW(), PID INTEGER,"
    " NOTE NATIONAL CHARACTER VARYING(30),"
    " CONSTRAINT I944_T_PK PRIMARY KEY (ID, CUST),"
    " CONSTRAINT I944_T_UQ UNIQUE (AMT, CREATED),"
    " CONSTRAINT I944_T_FK FOREIGN KEY (PID) REFERENCES I944_PARENT (ID)"
    " ON DELETE CASCADE) DISTRIBUTE ON (CUST, ID) ORGANIZE ON (CREATED, AMT)",
    "CREATE TABLE I944_R (X INTEGER) DISTRIBUTE ON RANDOM",
    # Untrusted catalog text: a default and a view literal with a quote, a
    # backslash and a semicolon must stay data.
    "CREATE TABLE I944_Q (ID INTEGER, D VARCHAR(30) DEFAULT 'it''s \\ ; x',"
    " N NVARCHAR(30) DEFAULT 'a;b''c\\') DISTRIBUTE ON (ID)",
    "CREATE VIEW I944_VQ AS SELECT ID, D FROM I944_Q"
    " WHERE D <> 'q''r\\ ;s' AND N <> '--;'",
    'CREATE TABLE "I944_Mixed" ("select" INTEGER NOT NULL,'
    ' "Col Q-x" VARCHAR(20) NOT NULL, "lower_c" INTEGER,'
    ' CONSTRAINT "i944_mixed_fk" FOREIGN KEY ("select", "Col Q-x")'
    ' REFERENCES I944_T (ID, CUST))'
    ' DISTRIBUTE ON ("Col Q-x") ORGANIZE ON ("lower_c")',
    'CREATE TABLE "I944 Q-T" ("A b" INTEGER) DISTRIBUTE ON RANDOM',
    'CREATE VIEW "I944_vMixed" AS SELECT "select", "Col Q-x" FROM "I944_Mixed"',
    "CREATE SYNONYM I944_S FOR I944_T",
    "COMMENT ON TABLE I944_T IS 'issue 944 table'",
    "COMMENT ON COLUMN I944_T.CUST IS 'customer''s name'",
    "CREATE VIEW I944_V AS SELECT ID, CUST FROM I944_T WHERE AMT > 0",
    "COMMENT ON VIEW I944_V IS 'issue 944 view'",
    "CREATE SEQUENCE I944_SEQ AS BIGINT START WITH 5 INCREMENT BY 3"
    " MINVALUE 1 MAXVALUE 1000 CYCLE",
    "CREATE OR REPLACE PROCEDURE I944_P(INTEGER, VARCHAR(20)) RETURNS INTEGER"
    " EXECUTE AS CALLER LANGUAGE NZPLSQL AS\nBEGIN_PROC\nDECLARE\n"
    "  n ALIAS FOR $1;\nBEGIN\n  RETURN n + 1;\nEND;\nEND_PROC",
    "COMMENT ON PROCEDURE I944_P(INTEGER, VARCHAR(20)) IS"
    " 'issue 944 procedure'",
]
# Dependants first.
DROPS = ["DROP SYNONYM I944_S", "DROP VIEW I944_V", 'DROP VIEW "I944_vMixed"',
         "DROP VIEW I944_VQ", "DROP TABLE I944_Q",
         "DROP PROCEDURE I944_P(INTEGER, VARCHAR(20))",
         "DROP SEQUENCE I944_SEQ", 'DROP TABLE "I944_Mixed"',
         'DROP TABLE "I944 Q-T"', "DROP TABLE I944_T",
         "DROP TABLE I944_PARENT", "DROP TABLE I944_R"]
TABLES = ["I944_PARENT", "I944_R", "I944_T", "I944_Mixed", "I944 Q-T",
          "I944_Q"]
QUOTED_DEFAULTS = ("it's \\ ; x", "a;b'c\\")
# A re-create changes the object ids. PROCEDURESIGNATURE keeps the name as
# the CREATE wrote it, and the rendered DDL quotes it.
VOLATILE = {"objid", "createdate", "schemaid", "proceduresignature"}


def check(label, what, ok, detail=""):
    print("%s %s %-52s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


def raises(label, what, kind, call):
    try:
        got = call()
    except kind as exc:
        check(label, what, True, "%s: %s" % (
            type(exc).__name__, str(exc).splitlines()[0][:70]))
    except Exception as exc:
        check(label, what, False, "%s, not %s: %s" % (
            type(exc).__name__, kind.__name__, exc))
    else:
        check(label, what, False, "no error; result %r" % (got,))


def col(rows, field):
    return [r[field] for r in rows]


def stable(rows):
    return [{k: v for k, v in r.items() if k not in VOLATILE} for r in rows]


def snapshot(conn, db, schema):
    """The catalog rows of every test object, without the values that a
    re-create changes."""
    out = {}
    for name in TABLES:
        out[("table", name)] = stable(catalog.query(
            conn, "table", schema=schema, relation=name))
        out[("columns", name)] = stable(catalog.columns(conn, Q(name), schema))
        for kind, rows in catalog.keys(conn, Q(name), schema).items():
            out[(kind, name)] = stable(rows)
        for key in ("distribution_columns", "organize_columns"):
            out[(key, name)] = stable(catalog.query(
                conn, key, schema=schema, relation=name))
    for name in ("I944_V", "I944_vMixed", "I944_VQ"):
        out[("columns", name)] = stable(catalog.columns(conn, Q(name), schema))
        out[("view", name)] = stable(catalog.query(
            conn, "view", schema=schema, view=name))
    out[("synonym", "I944_S")] = stable(catalog.query(
        conn, "synonym", schema=schema, synonym="I944_S"))
    out[("procedure", "I944_P")] = stable(catalog.query(
        conn, "procedure_definition", schema=schema, procedure="I944_P",
        arguments=ARGS))
    out[("sequence", "I944_SEQ")] = catalog.query(
        conn, "sequence_attributes", database=db, schema=schema,
        sequence="I944_SEQ")
    out[("data", "I944_Q")] = quoted_data(conn)
    return out


def quoted_data(conn):
    """The defaults of I944_Q as the server applies them, and the rows
    that the view I944_VQ lets through: the text with ', \\ and ; as
    data."""
    cur = conn.cursor()
    cur.execute("DELETE FROM I944_Q")
    cur.execute("INSERT INTO I944_Q (ID) VALUES (1)")
    cur.execute("INSERT INTO I944_Q VALUES (2, 'q''r\\ ;s', 'n')")
    cur.execute("INSERT INTO I944_Q VALUES (3, 'd', '--;')")
    cur.execute("SELECT ID, D, N FROM I944_Q ORDER BY ID")
    rows = [tuple(r) for r in cur.fetchall()]
    cur.execute("SELECT ID FROM I944_VQ ORDER BY ID")
    return rows, [r[0] for r in cur.fetchall()]


def read_checks(label, conn, db, schema):
    like = catalog.escape_like
    rows = catalog.databases(conn, like(db))
    check(label, "databases()", col(rows, "database") == [db], str(rows)[:80])
    check(label, "databases() with no pattern lists it",
          db in col(catalog.databases(conn), "database"))
    rows = catalog.schemas(conn, like(schema))
    check(label, "schemas()", col(rows, "schema") == [schema])
    rows = catalog.tables(conn, "I944%", schema_pattern=like(schema))
    check(label, "tables()", sorted(col(rows, "tablename")) == sorted(TABLES),
          str(col(rows, "tablename")))
    same = catalog.tables(conn, "I944%", schema_pattern=like(schema),
                          database=db)
    check(label, "tables(database=) gives the same rows", same == rows)
    rows = catalog.tables(conn, "I944%", objtype_pattern="EXTERNAL TABLE")
    check(label, "tables(objtype_pattern=) with no match is []", rows == [])
    plain = col(catalog.tables(conn, "I944_Q_T"), "tablename")
    exact = col(catalog.tables(conn, like("I944_Q_T")), "tablename")
    check(label, "escape_like: '_' matches only '_'",
          plain == ["I944 Q-T"] and exact == [], "%s %s" % (plain, exact))
    exact = col(catalog.tables(conn, like("I944_T")), "tablename")
    check(label, "escape_like finds the exact name", exact == ["I944_T"],
          str(exact))
    rows = catalog.views(conn, "I944%", schema_pattern=like(schema))
    check(label, "views()",
          sorted(col(rows, "viewname")) == ["I944_V", "I944_VQ",
                                             "I944_vMixed"]
          and [r["description"] for r in rows if r["viewname"] == "I944_V"]
          == ["issue 944 view"])
    n_user = len(catalog.views(conn, schema_pattern=like(schema)))
    n_all = len(catalog.views(conn, include_system=True))
    check(label, "views(include_system=True) lists the system views",
          n_all > n_user + 100, "%d user, %d with system" % (n_user, n_all))
    rows = catalog.columns(conn, "I944_T", schema)
    check(label, "columns()",
          col(rows, "attname") == ["ID", "CUST", "AMT", "CREATED", "PID",
                                   "NOTE"]
          and [bool(r["attnotnull"]) for r in rows] == [True, True, False,
                                                        False, False, False]
          and "'x'" in rows[1]["coldefault"] and rows[2]["coldefault"] == "0"
          and rows[2]["format_type"] == "NUMERIC(12,3)"
          and rows[1]["description"] == "customer's name",
          str(rows[1])[:100])
    check(label, "columns(database=) gives the same rows",
          catalog.columns(conn, "I944_T", schema, database=db) == rows)
    rows = catalog.columns(conn, Q("I944_Mixed"), schema)
    check(label, "columns() of a mixed-case quoted table",
          col(rows, "attname") == ["select", "Col Q-x", "lower_c"])
    keys = catalog.keys(conn, "I944_T", schema)
    check(label, "keys(): primary key",
          col(keys["primary_key"], "attname") == ["ID", "CUST"]
          and set(col(keys["primary_key"], "constraintname")) == {"I944_T_PK"})
    check(label, "keys(): unique key",
          col(keys["unique_keys"], "attname") == ["AMT", "CREATED"])
    check(label, "keys(): foreign key",
          [(r["attname"], r["pkrelation"], r["pkattname"], r["del_type"])
           for r in keys["foreign_keys"]]
          == [("PID", "I944_PARENT", "ID", "CASCADE")])
    check(label, "keys(): referencing keys",
          col(keys["referencing_keys"], "constraintname") == ["i944_mixed_fk",
                                                              "i944_mixed_fk"],
          str(col(keys["referencing_keys"], "constraintname")))
    keys = catalog.keys(conn, "I944_R", schema)
    check(label, "keys() of a table with no key: four empty lists",
          keys == {"primary_key": [], "unique_keys": [], "foreign_keys": [],
                   "referencing_keys": []}, str(keys))
    rows = catalog.procedures(conn, "I944%", schema_pattern=like(schema))
    check(label, "procedures()", col(rows, "arguments") == [ARGS]
          and not rows[0]["executedasowner"], str(rows)[:100])
    rows = catalog.synonyms(conn, "I944%", schema_pattern=like(schema))
    check(label, "synonyms()", [(r["refdatabase"], r["refschema"],
                                 r["refobjname"]) for r in rows]
          == [(db, schema, "I944_T")])
    rows = catalog.sequences(conn, "I944%", schema_pattern=like(schema))
    check(label, "sequences()", col(rows, "seqname") == ["I944_SEQ"])


def error_checks(label, conn, db, schema):
    nf = catalog.ObjectNotFoundError
    raises(label, "columns() of a missing relation", nf,
           lambda: catalog.columns(conn, "I944_NONE", schema))
    raises(label, "columns() with a lower-case name (stored: upper)", nf,
           lambda: catalog.columns(conn, Q("i944_t"), schema))
    raises(label, "keys() of a missing table", nf,
           lambda: catalog.keys(conn, "I944_NONE", schema))
    raises(label, "ddl() of a missing table", nf,
           lambda: catalog.ddl(conn, "table", "I944_NONE", schema))
    raises(label, "ddl() of a missing procedure overload", nf,
           lambda: catalog.ddl(conn, "procedure", "I944_P", schema,
                               arguments="(INTEGER)"))
    raises(label, "ddl('table') of a view", nf,
           lambda: catalog.ddl(conn, "table", "I944_V", schema))
    raises(label, "ddl('sequence') with no database", catalog.CatalogError,
           lambda: catalog.ddl(conn, "sequence", "I944_SEQ", schema))
    # A failed read is an error of the driver, never an empty list.
    raises(label, "tables() in a database that is not there",
           smartwire.DatabaseError,
           lambda: catalog.tables(conn, database="I944_NO_SUCH_DB"))
    # A hostile name stays inside its quotes or its literal.
    raises(label, "a quote in the database name stays quoted",
           smartwire.DatabaseError,
           lambda: catalog.tables(conn, database='X".._v_table; --'))
    raises(label, "a quote in a relation name stays a value", nf,
           lambda: catalog.columns(conn, "I944_T' OR '1'='1", schema))
    # Inside a transaction a not-found leaves the transaction usable.
    conn.autocommit = False
    try:
        cur = conn.cursor()
        cur.execute("INSERT INTO I944_R VALUES (7)")
        raises(label, "not found inside a transaction", nf,
               lambda: catalog.columns(conn, "I944_NONE", schema))
        cur.execute("SELECT count(*) FROM I944_R")
        check(label, "the transaction stays usable after it",
              cur.fetchall()[0][0] == 1)
        conn.rollback()
    finally:
        conn.autocommit = True


def round_trip(label, conn, db, schema):
    plan = [("table", n, {}) for n in TABLES]
    plan += [("view", "I944_V", {}), ("view", "I944_vMixed", {}),
             ("view", "I944_VQ", {}),
             ("procedure", "I944_P", {"arguments": ARGS}),
             ("sequence", "I944_SEQ", {"database": db}),
             ("synonym", "I944_S", {})]
    before = snapshot(conn, db, schema)
    check(label, "defaults with ' \\ ; are data; the view filters by them",
          before[("data", "I944_Q")] == (
              [(1,) + QUOTED_DEFAULTS, (2, "q'r\\ ;s", "n"),
               (3, "d", "--;")], [1]), str(before[("data", "I944_Q")]))
    scripts = [(kind, name, catalog.ddl_statements(conn, kind, Q(name), schema,
                                                   **more))
               for kind, name, more in plan]
    text = catalog.ddl(conn, "table", "I944_T", schema)
    check(label, "ddl() is the statements of ddl_statements()",
          text == "\n".join(scripts[2][2]) and text.count("COMMENT ON") == 2)
    if os.environ.get("SMARTWIRE_TEST_SHOW_DDL") == "1":
        print("\n".join(s for _, _, st in scripts for s in st))
    cur = conn.cursor()
    for sql in DROPS:
        cur.execute(sql)
    for kind, name, statements in scripts:
        try:
            for statement in statements:
                cur.execute(statement)
            check(label, "DDL of %s %s runs" % (kind, name), True,
                  "%d statements" % len(statements))
        except smartwire.Error as exc:
            check(label, "DDL of %s %s runs" % (kind, name), False,
                  str(exc).splitlines()[0][:120])
    after = snapshot(conn, db, schema)
    check(label, "after the round trip the same data comes back",
          after[("data", "I944_Q")] == before[("data", "I944_Q")],
          str(after[("data", "I944_Q")]))
    bad = [k for k in before if before[k] != after[k]]
    check(label, "round trip: %d catalog row sets are equal" % len(before),
          not bad, "; ".join("%s %s: before %s after %s" % (
              k[0], k[1], before[k], after[k]) for k in bad)[:600])


def run(label, host, db):
    conn = smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=db, user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"])
    conn.autocommit = True
    cur = conn.cursor()
    version = catalog.server_version(conn)
    label = "%s %s" % (label, ".".join(map(str, version[:2])))

    def drop_all():
        for sql in DROPS:
            try:
                cur.execute(sql)
            except smartwire.Error:
                pass  # the object is not there: nothing to drop
    try:
        drop_all()
        for sql in SETUP:
            cur.execute(sql)
        cur.execute("SELECT current_schema")
        schema = cur.fetchall()[0][0]
        read_checks(label, conn, db, schema)
        error_checks(label, conn, db, schema)
        round_trip(label, conn, db, schema)
    finally:
        drop_all()
        left = catalog.tables(conn, "I944%") + catalog.views(conn, "I944%") \
            + catalog.sequences(conn, "I944%") \
            + catalog.synonyms(conn, "I944%") \
            + catalog.procedures(conn, "I944%")
        check(label, "every test object dropped", left == [],
              "%d left" % len(left))
        conn.close()


def main():
    hosts = [h.strip() for h in
             os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h.strip()]
    db = os.environ.get("SMARTWIRE_TEST_DB")
    if not hosts or not db:
        print("SKIP: set SMARTWIRE_TEST_HOSTS and SMARTWIRE_TEST_DB")
        return 2
    for i, host in enumerate(hosts):
        try:
            run("host%d" % (i + 1), host, db)
        except Exception as exc:
            check("host%d" % (i + 1), "run", False,
                  "%s: %s" % (type(exc).__name__, exc))
    print("%d checks failed" % len(FAILS) if FAILS else "all checks passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
