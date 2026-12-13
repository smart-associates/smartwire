"""Live proof of the catalog extension (smartwire-drivers-program/CATALOG-AND-LOAD.md sections 3 to 5).

Runs against real NPS appliances with the smartwire-python driver of this repository:

1. Make the test objects (names ICX_CAT_*) in the current schema: a table with
   rows, three external tables with many options, two tables with a foreign
   key, two views (one reads the other), a sequence, a procedure, a synonym.
2. Run every query of section 3 with the reference reader
   packaging/catalog_queries.py; check the result columns against the file and
   the values against the objects and the login user. Run each {FROM} query
   with a database parameter also as "<database>"..view and check the same
   rows. Run each query also through the named function of the Python reader
   smartwire.catalog and check the same rows.
3. External tables (section 4): render the DDL of each ICX_CAT_EXT* table,
   drop it, run the DDL, and compare the external_table row and the columns
   before and after. Check that the guards refuse a fixed-length and a
   compressed external table.
4. DDL export (section 5): export the test objects of the schema with the
   reference algorithm, drop them, run the statements in order, and export
   again: the two exports must be equal. The lab user may not create a
   schema, and the shared schema holds the objects of other tests, so the
   list queries of this export keep only the ICX_CAT_* names. Then the full
   export of the schema is rendered once, read-only, as information.
5. Drop every ICX_CAT_* object.

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_DB
(required), SMARTWIRE_TEST_PORT (default 5480), SMARTWIRE_TEST_USER and
SMARTWIRE_TEST_PASSWORD. Exit codes: 0 = pass on every host; 1 = a check
failed; 2 = no host or no database is set.

NPS 7.2 restarts when a client closes its socket during a running query: this
script runs only short catalog statements and never cancels one.
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, os.pardir, os.pardir)
sys.path.insert(0, os.path.join(ROOT, "packaging"))
sys.path.insert(0, os.path.join(ROOT, "smartwire-drivers", "smartwire-python", "driver-src"))
import catalog_queries as cq  # noqa: E402
import smartwire  # noqa: E402
from smartwire import catalog  # noqa: E402

FAILS = []
PREFIX = "ICX_CAT_"

# The keys of section 3 that this file proves. catalog_queries_943_live.py
# proves the other keys and reads this list.
KEYS = ("table_sizes", "sessions", "running_queries", "query_history", "users", "groups", "group_members",
        "functions", "aggregates", "objects", "external_table", "plain_views")

TAB = "\t"
EXT_TABLES = {
    # Many options, a NOT NULL column, a comment on the table and on a column.
    "ICX_CAT_EXT1": "CREATE EXTERNAL TABLE ICX_CAT_EXT1 (ID INTEGER NOT NULL, NAME VARCHAR(20), NOTE NVARCHAR(10),"
                    " D DATE, T TIMESTAMP, B BOOLEAN, N NUMERIC(10,2)) USING (DATAOBJECT ('/tmp/icx_cat_ext1.dat')"
                    " DELIMITER ';' ESCAPECHAR '\\' NULLVALUE 'N/A' QUOTEDVALUE 'DOUBLE' REQUIREQUOTES TRUE"
                    " MAXERRORS 7 MAXROWS 1000 SKIPROWS 1 FILLRECORD TRUE TRUNCSTRING TRUE CRINSTRING TRUE"
                    " CTRLCHARS TRUE LFINSTRING TRUE IGNOREZERO TRUE DATESTYLE 'DMY' DATEDELIM '/'"
                    " TIMESTYLE '12HOUR' TIMEDELIM '.' BOOLSTYLE 'Y_N' Y2BASE 1950 LOGDIR '/tmp'"
                    " REMOTESOURCE 'ODBC' SOCKETBUFSIZE 65536 INCLUDEZEROSECONDS TRUE TIMEEXTRAZEROS TRUE"
                    " DECIMALDELIM ',' DATETIMEDELIM 'T' MERIDIANDELIM '_' DISABLENFC TRUE INCLUDEHEADER TRUE)",
    # The empty values that NPS stores as NULL (the four delimiters) or as ''
    # (NULLVALUE, RECORDDELIM is in EXT3), a TAB delimiter, MAXERRORS 0 (7.2
    # reads it back as NULL), UTF8 with NVARCHAR only.
    "ICX_CAT_EXT2": "CREATE EXTERNAL TABLE ICX_CAT_EXT2 (X INTEGER, NOTE NVARCHAR(10), T TIMESTAMP) USING"
                    " (DATAOBJECT ('/tmp/icx_cat_ext2.dat') DELIMITER '\\t' NULLVALUE '' DATEDELIM ''"
                    " TIMEDELIM '' DATETIMEDELIM '' MERIDIANDELIM '' ENCODING 'UTF8' QUOTEDVALUE 'SINGLE'"
                    " RECORDDELIM '\\r\\n' MAXERRORS 0)",
    "ICX_CAT_EXT3": "CREATE EXTERNAL TABLE ICX_CAT_EXT3 (X INTEGER) USING (DATAOBJECT ('/tmp/icx_cat_ext3.dat')"
                    " RECORDDELIM '' ADJUSTDISTZEROINT TRUE DELIMITER 9 ENCODING 'LATIN9')",
}
# The guards of the external_table rule must refuse these (and they are dropped at the end).
GUARDED = {
    "ICX_CAT_FIX": ("CREATE EXTERNAL TABLE ICX_CAT_FIX (X INTEGER, C CHAR(5)) USING (DATAOBJECT"
                    " ('/tmp/icx_cat_fix.dat') FORMAT 'FIXED' LAYOUT (X INT BYTES 10, C CHAR(5) BYTES 5))", "format"),
    "ICX_CAT_CMP": ("CREATE EXTERNAL TABLE ICX_CAT_CMP (X INTEGER) USING (DATAOBJECT ('/tmp/icx_cat_cmp.dat')"
                    " FORMAT 'INTERNAL' COMPRESS TRUE)", "format"),
    # NPS stores a path with a quote one character short: the catalog does not hold the path.
    "ICX_CAT_QT": ("CREATE EXTERNAL TABLE ICX_CAT_QT (X INTEGER) USING (DATAOBJECT ('/tmp/icx_cat_o''brien.dat'))",
                   "dataobject_quote"),
}
SETUP = [
    "CREATE TABLE ICX_CAT_T (ID INTEGER, NAME VARCHAR(20)) DISTRIBUTE ON (ID)",
    "INSERT INTO ICX_CAT_T VALUES (1, 'a')",
    "INSERT INTO ICX_CAT_T VALUES (2, 'b')",
    # Created parent first; the child sorts first by name. The export must keep the creation order.
    "CREATE TABLE ICX_CAT_Z_PARENT (ID INTEGER NOT NULL, CONSTRAINT ICX_CAT_Z_PARENT_PK PRIMARY KEY (ID))"
    " DISTRIBUTE ON (ID)",
    "CREATE TABLE ICX_CAT_A_CHILD (ID INTEGER NOT NULL, PID INTEGER, CONSTRAINT ICX_CAT_A_CHILD_FK FOREIGN KEY"
    " (PID) REFERENCES ICX_CAT_Z_PARENT (ID)) DISTRIBUTE ON RANDOM",
    # The base view first; the view that reads it sorts first by name.
    "CREATE VIEW ICX_CAT_VB AS SELECT ID FROM ICX_CAT_Z_PARENT",
    "CREATE VIEW ICX_CAT_VA AS SELECT ID FROM ICX_CAT_VB",
    "CREATE SEQUENCE ICX_CAT_SEQ AS INTEGER START WITH 10 INCREMENT BY 5",
    "CREATE OR REPLACE PROCEDURE ICX_CAT_P(INTEGER) RETURNS INTEGER EXECUTE AS CALLER LANGUAGE NZPLSQL AS\n"
    "BEGIN_PROC\nBEGIN\n  RETURN $1 * 2;\nEND;\nEND_PROC",
    "CREATE SYNONYM ICX_CAT_SYN FOR ICX_CAT_T",
] + list(EXT_TABLES.values()) + [sql for sql, _ in GUARDED.values()] + [
    "COMMENT ON TABLE ICX_CAT_EXT1 IS 'icx external table'",
    "COMMENT ON COLUMN ICX_CAT_EXT1.NAME IS 'the name''s text'",
]
# Dependants first.
DROPS = ["DROP SYNONYM ICX_CAT_SYN", "DROP VIEW ICX_CAT_VA", "DROP VIEW ICX_CAT_VB", "DROP PROCEDURE ICX_CAT_P(INTEGER)",
         "DROP TABLE ICX_CAT_A_CHILD", "DROP TABLE ICX_CAT_Z_PARENT", "DROP TABLE ICX_CAT_T",
         "DROP SEQUENCE ICX_CAT_SEQ"] + ["DROP TABLE %s" % n for n in list(EXT_TABLES) + list(GUARDED)]
# The objects of the export round trip, and their drops (dependants first).
EXPORT_DROPS = ["DROP SYNONYM ICX_CAT_SYN", "DROP VIEW ICX_CAT_VA", "DROP VIEW ICX_CAT_VB",
                "DROP PROCEDURE ICX_CAT_P(INTEGER)", "DROP TABLE ICX_CAT_A_CHILD", "DROP TABLE ICX_CAT_Z_PARENT",
                "DROP TABLE ICX_CAT_T", "DROP SEQUENCE ICX_CAT_SEQ"] + ["DROP TABLE %s" % n for n in EXT_TABLES]


def check(label, what, ok, detail=""):
    print("%s %s %-48s %s" % ("ok  " if ok else "FAIL", label, what, detail))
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
        row = cq.query(self.doc, key, self.version)
        sql, values = cq.build(row, params)
        return cq.check_rows(row, self.run_sql(sql, values)[1])


def connect(host, db):
    conn = smartwire.connect(host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")), database=db,
                             user=os.environ["SMARTWIRE_TEST_USER"], password=os.environ["SMARTWIRE_TEST_PASSWORD"],
                             logLevel=40)
    conn.autocommit = True
    return conn


def drop_all(cur):
    for q in DROPS:
        try:
            cur.execute(q)
        except smartwire.Error:
            pass  # the object is not there: nothing to drop


def run(label, host, db):
    conn = connect(host, db)
    cur = conn.cursor()
    doc = cq.load()
    cur.execute("SELECT version()")
    version = cq.parse_version(cur.fetchall()[0][0])
    label = "%s %s" % (label, ".".join(map(str, version[:2])))
    r = Runner(cur, doc, version)
    try:
        drop_all(cur)
        for q in SETUP:
            cur.execute(q)
        cur.execute("SELECT current_schema, current_user, current_sid")
        schema, user, sid = cur.fetchall()[0]
        query_checks(label, r, conn, db, schema, user, sid)
        fold_each_character(label, r, conn, schema)
        external_round_trip(label, r, conn, db, schema)
        export_round_trip(label, r, conn, db, schema)
        full_export_info(label, r, conn, db, schema)
    finally:
        drop_all(cur)
        cur.execute("SELECT count(*) FROM _v_objects WHERE objname LIKE 'ICX\\_CAT\\_%' OR objname LIKE 'ICX\\_R2\\_%'")
        left = cur.fetchall()[0][0]
        check(label, "every ICX_CAT_* object dropped", left == 0, "%s left" % left)
        conn.close()


def query_checks(label, r, conn, db, schema, user, sid):
    pat = cq.escape_like(r.doc, PREFIX) + "%"
    ext = {"schema": schema, "relation": "ICX_CAT_EXT1"}
    calls = {
        "table_sizes": {"schema_pattern": schema, "table_pattern": pat},
        "sessions": {"user_pattern": user},
        "running_queries": {},
        "query_history": {"user_pattern": user, "database_pattern": db},
        "users": {"user_pattern": user},
        "groups": {},
        "group_members": {"user_pattern": user},
        "functions": {"function_pattern": "AGE", "min_objid": 0},
        "aggregates": {"aggregate_pattern": "AVG", "min_objid": 0},
        "objects": {"schema_pattern": schema, "object_pattern": pat},
        "external_table": ext,
        "plain_views": {"schema_pattern": schema, "view_pattern": pat},
    }
    # The named function of the Python reader for each key, with the same filter.
    py = {
        "table_sizes": lambda: catalog.table_sizes(conn, pat, schema_pattern=schema),
        "sessions": lambda: catalog.sessions(conn, user_pattern=user),
        "running_queries": lambda: catalog.running_queries(conn),
        "query_history": lambda: catalog.query_history(conn, user_pattern=user, database_pattern=db),
        "users": lambda: catalog.users(conn, user),
        "groups": lambda: catalog.groups(conn),
        "group_members": lambda: catalog.group_members(conn, user_pattern=user),
        "functions": lambda: catalog.functions(conn, "AGE", include_system=True),
        "aggregates": lambda: catalog.aggregates(conn, "AVG", include_system=True),
        "objects": lambda: catalog.objects(conn, pat, schema_pattern=schema),
        "external_table": lambda: catalog.external_table(conn, "ICX_CAT_EXT1", schema),
        "plain_views": lambda: catalog.plain_views(conn, pat, schema_pattern=schema),
    }
    col = lambda rows, f: [x[f] for x in rows]  # noqa: E731
    # _v_objects lists no synonym and no procedure (live 7.2 and 11.2; see the notes of the row).
    test_objects = sorted(["ICX_CAT_T", "ICX_CAT_Z_PARENT", "ICX_CAT_A_CHILD", "ICX_CAT_VB", "ICX_CAT_VA",
                           "ICX_CAT_SEQ"] + list(EXT_TABLES) + list(GUARDED))
    expect = {
        "table_sizes": lambda rows: sorted(col(rows, "tablename")) == sorted(
            ["ICX_CAT_T", "ICX_CAT_Z_PARENT", "ICX_CAT_A_CHILD"] + list(EXT_TABLES) + list(GUARDED))
        and {x["objtype"] for x in rows if x["tablename"] == "ICX_CAT_T"} == {"TABLE"}
        and {x["objtype"] for x in rows if x["tablename"] == "ICX_CAT_EXT1"} == {"EXTERNAL TABLE"},
        "sessions": lambda rows: sid in col(rows, "id") and set(col(rows, "username")) == {user},
        "running_queries": lambda rows: isinstance(rows, list),
        "query_history": lambda rows: len(rows) > 0 and set(col(rows, "qh_user")) == {user}
        and col(rows, "qh_tsubmit") == sorted(col(rows, "qh_tsubmit"), reverse=True),
        "users": lambda rows: col(rows, "username") == [user],
        "groups": lambda rows: len(set(col(rows, "groupname"))) == len(rows),
        "group_members": lambda rows: ("PUBLIC", user) in [(x["groupname"], x["username"]) for x in rows],
        "functions": lambda rows: len(rows) > 0 and set(col(rows, "function")) == {"AGE"},
        "aggregates": lambda rows: len(rows) > 0 and set(col(rows, "aggregate")) == {"AVG"},
        "objects": lambda rows: sorted(col(rows, "objname")) == test_objects
        and {x["objtype"] for x in rows if x["objname"] == "ICX_CAT_EXT1"} == {"EXTERNAL TABLE"},
        "external_table": lambda rows: len(rows) == 1 and all(rows[0][k] == v for k, v in {
            "dataobject": "/tmp/icx_cat_ext1.dat", "delim": ";", "escape": "\\", "nullvalue": "N/A",
            "maxerrors": 7, "remotesource": "ODBC", "y2base": 1950, "description": "icx external table",
            "recorddelim": None, "format": "TEXT", "compress": "FALSE", "other_options": "NONE",
            "datetimedelim": "T", "meridiandelim": "_"}.items())
        and cq.is_true(rows[0]["nullvalue_given"]) and not cq.is_true(rows[0]["recorddelim_given"])
        and cq.is_true(rows[0]["requirequotes"]),
        "plain_views": lambda rows: sorted(col(rows, "viewname")) == ["ICX_CAT_VA", "ICX_CAT_VB"]
        and set(col(rows, "objtype")) == {"VIEW"},
    }
    check(label, "every new key has a live check", set(KEYS) == set(calls) == set(expect) == set(py))
    for key in KEYS:
        row = cq.query(r.doc, key, r.version)
        try:
            sql, values = cq.build(row, calls[key])
            names, rows = r.run_sql(sql, values)
            ok_cols = names == row["columns"]
            ok_vals = expect[key](rows)
            detail = "%d rows" % len(rows)
            if not ok_cols:
                detail += "; columns %s" % names
            if not ok_vals:
                detail += "; rows %s" % rows[:3]
                if key == "objects":
                    detail += "; names %s" % sorted(col(rows, "objname"))
            if "database" in {p["name"] for p in row["params"]}:
                same = r.run_sql(*cq.build(row, dict(calls[key], database=db)))[1] == rows
                detail += "; \"db\"..view %s" % ("same rows" if same else "OTHER ROWS")
                ok_vals = ok_vals and same
            check(label, key, ok_cols and ok_vals, detail)
        except Exception as exc:  # a failed query is a failed check, never an empty result
            check(label, key, False, "%s: %s" % (type(exc).__name__, str(exc).splitlines()[0][:120]))
            continue
        # The sessions, the running queries and the history change between two reads.
        if key in ("sessions", "running_queries", "query_history"):
            try:
                got = py[key]()
                ok = isinstance(got, list) and (not got or list(got[0]) == row["columns"])
                check(label, "python catalog.%s" % key, ok, "%d rows" % len(got))
            except Exception as exc:
                check(label, "python catalog.%s" % key, False, "%s: %s" % (type(exc).__name__, exc))
            continue
        try:
            got = py[key]()
            check(label, "python catalog.%s" % key, got == rows, "" if got == rows else "rows %s" % got[:2])
        except Exception as exc:
            check(label, "python catalog.%s" % key, False, "%s: %s" % (type(exc).__name__, exc))
    # The default patterns keep the history rows that NPS masks for a user
    # without ADMIN (QH_USER NULL): the default gives at least the rows of the user.
    mine = r.fetch("query_history", {"user_pattern": user})
    every = r.fetch("query_history", {})
    masked = sum(1 for x in every if x["qh_user"] is None)
    check(label, "query_history default keeps masked rows", len(every) >= len(mine),
          "%d rows, %d with QH_USER NULL, %d of the user" % (len(every), masked, len(mine)))
    print("info %s lab user visibility: sessions %d, users %d, groups %d, group_members %d, running_queries %d"
          % (label, len(r.fetch("sessions", {})), len(r.fetch("users", {})), len(r.fetch("groups", {})),
             len(r.fetch("group_members", {})), len(r.fetch("running_queries", {}))))
    # No such external table: not_found, never an empty answer.
    try:
        r.fetch("external_table", {"schema": schema, "relation": "ICX_CAT_NONE"})
        check(label, "external_table of a missing table is an error", False, "no error")
    except cq.CatalogError as exc:
        check(label, "external_table of a missing table is an error", True, str(exc)[:60])
    # A plain table is not an external table.
    try:
        r.fetch("external_table", {"schema": schema, "relation": "ICX_CAT_T"})
        check(label, "external_table of a plain table is an error", False, "no error")
    except cq.CatalogError as exc:
        check(label, "external_table of a plain table is an error", True, str(exc)[:60])


def ext_snapshot(r, db, schema, name):
    return (r.fetch("external_table", {"database": db, "schema": schema, "relation": name}),
            r.fetch("columns", {"database": db, "schema": schema, "relation": name}))


def fold_each_character(label, r, conn, schema):
    """NPS folds each character of an unquoted name on its own: icx_r2_straße is stored as ICX_R2_STRAßE (the
    sharp s has no single-character upper case). A fold of the whole text (ICX_R2_STRASSE) finds nothing."""
    stored = "ICX_R2_STRA\u00dfE"
    r.cur.execute("CREATE TABLE icx_r2_stra\u00dfe (id INTEGER)")
    try:
        _, rows = r.run_sql("SELECT tablename FROM _v_table WHERE schema = ? AND tablename LIKE 'ICX\\_R2\\_%'",
                            (schema,))
        check(label, "NPS stores the unquoted name with the sharp s kept", [x["tablename"] for x in rows] == [stored],
              str([x["tablename"] for x in rows]))
        got = catalog.columns(conn, "icx_r2_stra\u00dfe", schema)
        check(label, "columns() finds the table by the plain lower-case name",
              [x["attname"] for x in got] == ["ID"], str(got)[:90])
        tables = catalog.tables(conn, "icx_r2\\_stra\u00dfe", schema_pattern=schema)
        check(label, "tables() finds the table by a plain lower-case pattern",
              [x["tablename"] for x in tables] == [stored], str(tables)[:90])
    finally:
        r.cur.execute("DROP TABLE icx_r2_stra\u00dfe")


def external_round_trip(label, r, conn, db, schema):
    for name in EXT_TABLES:
        params = {"database": db, "schema": schema, "relation": name}
        before = ext_snapshot(r, db, schema, name)
        stmts = cq.render_ddl(r.doc, "external_table", r.version, params, r.fetch)
        py = catalog.ddl_statements(conn, "external_table", name, schema, database=db)
        check(label, "python ddl %s equals the reference" % name, py == stmts)
        print("---- %s rendered DDL of %s\n%s\n----" % (label, name, "\n".join(stmts)))
        r.cur.execute("DROP TABLE %s" % name)
        try:
            for st in stmts:
                r.cur.execute(st)
            check(label, "DDL external_table %s runs" % name, True, "%d statements" % len(stmts))
        except smartwire.Error as exc:
            check(label, "DDL external_table %s runs" % name, False, str(exc).splitlines()[0][:120])
            r.cur.execute(EXT_TABLES[name])  # put the table back for the next checks
            continue
        after = ext_snapshot(r, db, schema, name)
        check(label, "round trip external_table %s" % name, before == after,
              "" if before == after else "before %s after %s" % (before, after))
    for name, (_, field) in GUARDED.items():
        params = {"database": db, "schema": schema, "relation": name}
        try:
            cq.render_ddl(r.doc, "external_table", r.version, params, r.fetch)
            check(label, "guard refuses %s" % name, False, "rendered")
        except cq.CatalogError as exc:
            check(label, "guard refuses %s" % name, "%s is" % field in str(exc), str(exc)[:110])
        try:
            catalog.ddl_statements(conn, "external_table", name, schema, database=db)
            check(label, "python guard refuses %s" % name, False, "rendered")
        except catalog.CatalogError as exc:
            check(label, "python guard refuses %s" % name, "%s is" % field in str(exc), str(exc)[:110])


def only_test_objects(fetch, doc):
    """fetch for the export: the list queries keep only the ICX_CAT_* names. Test-only: the shared schema holds
    the objects of other tests, which this test must not drop."""
    names = {r["list_query"]: next(f for p, f in r["ddl_params"].items() if p not in ("database", "schema", "arguments"))
             for r in doc["ddl"]["export"]["order"]}

    def wrapped(key, params):
        rows = fetch(key, params)
        if key in names and any(p.endswith("_pattern") for p in params):
            rows = [x for x in rows if str(x[names[key]]).startswith(PREFIX)]
        return rows
    return wrapped


def export_round_trip(label, r, conn, db, schema):
    # The guarded external tables would stop the export: their checks are done.
    for name in GUARDED:
        r.cur.execute("DROP TABLE %s" % name)
    fetch = only_test_objects(r.fetch, r.doc)
    first = cq.export_ddl(r.doc, r.version, schema, fetch, database=db)
    pyfetch = only_test_objects(lambda k, p: catalog._fetch(conn, catalog.document(), k, r.version, p), r.doc)
    py = catalog._export(catalog.document(), r.version, schema, db, None, pyfetch)
    check(label, "python export equals the reference", py == first, "%d statements" % len(first))
    print("---- %s exported DDL (ICX_CAT_* objects)\n%s\n----" % (label, "\n".join(first)))
    text = "\n".join(first)
    order = [text.find(n) for n in ('"ICX_CAT_SEQ"', 'TABLE "%s"."ICX_CAT_Z_PARENT"' % schema,
                                    'TABLE "%s"."ICX_CAT_A_CHILD"' % schema, '"ICX_CAT_EXT1"',
                                    'VIEW "%s"."ICX_CAT_VB"' % schema, 'VIEW "%s"."ICX_CAT_VA"' % schema,
                                    '"ICX_CAT_P"', '"ICX_CAT_SYN"')]
    check(label, "export order: sequence, tables by objid, external, views by objid, procedure, synonym",
          -1 not in order and order == sorted(order), str(order))
    for q in EXPORT_DROPS:
        r.cur.execute(q)
    try:
        for st in first:
            r.cur.execute(st)
        check(label, "exported DDL runs in order", True, "%d statements" % len(first))
    except smartwire.Error as exc:
        check(label, "exported DDL runs in order", False, str(exc).splitlines()[0][:120])
        return
    again = cq.export_ddl(r.doc, r.version, schema, fetch, database=db)
    check(label, "export after the re-run equals the first", again == first,
          "" if again == first else "first %s again %s" % (first, again))
    # The objects filter: only the views.
    views = cq.export_ddl(r.doc, r.version, schema, fetch, database=db, objects=["view"])
    check(label, "export objects=['view']", len(views) == 2 and all("VIEW" in s for s in views), str(len(views)))
    # A schema that does not exist is an error, never an empty export. The reference reader takes a name as
    # NPS stores it, so a lower-case name is an error there.
    for bad in ("ICX_CAT_NO_SCHEMA", schema.lower()):
        try:
            got = cq.export_ddl(r.doc, r.version, bad, fetch, database=db)
            check(label, "export of schema %r is an error" % bad, False, "%d statements" % len(got))
        except cq.CatalogError as exc:
            check(label, "export of schema %r is an error" % bad, "no such schema" in str(exc), str(exc)[:90])
    # The Python API folds a plain name like SQL does, and a quoted name keeps its case.
    case = catalog.identifier_case(conn)
    check(label, "identifier_case of the server is UPPERCASE or LOWERCASE", case in ("UPPERCASE", "LOWERCASE"), case)
    folded_in = schema.lower() if case == "UPPERCASE" else schema.upper()
    # The shared schema holds the objects of other tests: keep the ICX_CAT_* list rows only (test-only).
    real_fetch = catalog._fetch
    catalog._fetch = lambda c, d, k, v, p: only_test_objects(lambda k2, p2: real_fetch(c, d, k2, v, p2), d)(k, p)
    try:
        got = catalog.export_ddl(conn, folded_in, database=db)
        check(label, "python export of the plain name %r equals the export of %r" % (folded_in, schema),
              got == first, "%d statements" % len(got))
    except catalog.CatalogError as exc:
        check(label, "python export of the plain name %r equals the export of %r" % (folded_in, schema),
              False, str(exc)[:90])
    finally:
        catalog._fetch = real_fetch
    # The reference reader folds as well when it gets the identifier_case.
    got = cq.export_ddl(r.doc, r.version, folded_in, fetch, database=db, identifier_case=case)
    check(label, "reference export with identifier_case folds the plain name", got == first, "%d statements" % len(got))
    for bad in ("ICX_CAT_NO_SCHEMA", '"%s"' % folded_in):
        try:
            got = catalog.export_ddl(conn, bad, database=db)
            check(label, "python export of schema %r raises ObjectNotFoundError" % bad, False,
                  "%d statements" % len(got))
        except catalog.ObjectNotFoundError as exc:
            check(label, "python export of schema %r raises ObjectNotFoundError" % bad, True, str(exc)[:90])
    # An empty objects filter is a caller error.
    try:
        cq.export_ddl(r.doc, r.version, schema, fetch, database=db, objects=[])
        check(label, "export objects=[] is an error", False, "no error")
    except cq.CatalogError as exc:
        check(label, "export objects=[] is an error", "objects is empty" in str(exc), str(exc)[:90])
    # A guard stops the export and names the object (ICX_CAT_FIX is a fixed-length external table).
    r.cur.execute(GUARDED["ICX_CAT_FIX"][0].replace("ICX_CAT_FIX", "ICX_CAT_FIX2"))
    try:
        cq.export_ddl(r.doc, r.version, schema, fetch, database=db, objects=["external_table"])
        check(label, "export stops at a refused object", False, "no error")
    except cq.CatalogError as exc:
        check(label, "export stops at a refused object", "ICX_CAT_FIX" in str(exc), str(exc)[:90])
    finally:
        r.cur.execute("DROP TABLE ICX_CAT_FIX2")


def full_export_info(label, r, conn, db, schema):
    """Information only: the full export of the shared schema, read-only. Other tests change the schema at the
    same time, so a result here is not a check."""
    try:
        stmts = catalog.export_ddl(conn, schema, database=db)
        print("info %s full export of schema %s: %d statements" % (label, schema, len(stmts)))
    except catalog.CatalogError as exc:
        print("info %s full export of schema %s refused: %s" % (label, schema, str(exc)[:160]))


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
