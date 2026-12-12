"""Live: the dialect reads the catalog through smartwire.catalog (#1019).

On each host, with objects I1019_* (tables with keys, quoted names, a
view, a sequence, a synonym and a procedure):

1. The Inspector methods give the right answers: tables, views,
   sequences, procedures, columns, keys, options, comments, the view
   definition, has_table and has_sequence.
2. A table reflected with autoload_with has its keys.
3. An object that is not there raises NoSuchTableError.
4. get_ddl_statements: drop the objects, run the DDL, and reflect the
   same columns and keys again.
5. Every test object is dropped.

Small catalog reads only; no cancel and no timeout is used.

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (required),
SMARTWIRE_TEST_PORT (default 5480).
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python", "driver-src"))
warnings.simplefilter("ignore")

import sqlalchemy as sa  # noqa: E402
from sqlalchemy import exc  # noqa: E402
from sqlalchemy.dialects import registry  # noqa: E402
from sqlalchemy.engine import URL  # noqa: E402

registry.register("smartwire", "smartwire_sqlalchemy.smartwire",
                  "NetezzaDialect_smartwire")
FAILS = []
ARGS = "(INTEGER)"
SETUP = [
    "CREATE TABLE I1019_P (ID INTEGER NOT NULL, CODE VARCHAR(10) NOT NULL,"
    " CONSTRAINT I1019_P_PK PRIMARY KEY (ID),"
    " CONSTRAINT I1019_P_UQ UNIQUE (CODE)) DISTRIBUTE ON (ID)",
    "CREATE TABLE I1019_T (ID INTEGER NOT NULL, CUST VARCHAR(20) NOT NULL"
    " DEFAULT 'x', AMT NUMERIC(12,3) DEFAULT 0, PID INTEGER,"
    " CONSTRAINT I1019_T_PK PRIMARY KEY (ID, CUST),"
    " CONSTRAINT I1019_T_FK FOREIGN KEY (PID) REFERENCES I1019_P (ID))"
    " DISTRIBUTE ON (CUST, ID) ORGANIZE ON (AMT)",
    'CREATE TABLE "I1019_Mixed" ("select" INTEGER, "Col Q" VARCHAR(5))'
    " DISTRIBUTE ON RANDOM",
    "COMMENT ON TABLE I1019_T IS 'issue 1019 table'",
    "COMMENT ON COLUMN I1019_T.CUST IS 'customer'",
    "CREATE VIEW I1019_V AS SELECT ID, CUST FROM I1019_T WHERE AMT > 0",
    "CREATE SEQUENCE I1019_SEQ AS INTEGER START WITH 7 INCREMENT BY 2",
    "CREATE SYNONYM I1019_S FOR I1019_T",
    "CREATE OR REPLACE PROCEDURE I1019_PR(INTEGER) RETURNS INTEGER"
    " LANGUAGE NZPLSQL AS\nBEGIN_PROC\nBEGIN\n  RETURN $1 + 1;\nEND;\nEND_PROC",
]
DROPS = ["DROP SYNONYM I1019_S", "DROP VIEW I1019_V",
         "DROP PROCEDURE I1019_PR(INTEGER)", "DROP SEQUENCE I1019_SEQ",
         'DROP TABLE "I1019_Mixed"', "DROP TABLE I1019_T",
         "DROP TABLE I1019_P"]


def check(label, what, ok, detail=""):
    print("%s %s %-56s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


def raises(label, what, call):
    try:
        got = call()
    except exc.NoSuchTableError:
        check(label, what, True, "NoSuchTableError")
    except Exception as e:
        check(label, what, False, "%s: %s" % (type(e).__name__, e))
    else:
        check(label, what, False, "no error; result %r" % (got,))


def drop_all(engine):
    for sql in DROPS:
        try:
            with engine.begin() as c:
                c.exec_driver_sql(sql)
        except exc.DBAPIError:
            pass  # the object is not there: nothing to drop


def reflect(engine):
    """What reflection sees of the test tables (a new Inspector: no cache)."""
    i = sa.inspect(engine)
    out = {}
    for name in ("i1019_p", "i1019_t", "I1019_Mixed"):
        out[name] = (
            [(c["name"], str(c["type"]), c["nullable"], c["default"],
              c["comment"]) for c in i.get_columns(name)],
            i.get_pk_constraint(name), i.get_foreign_keys(name),
            i.get_unique_constraints(name), i.get_table_options(name),
            i.get_table_comment(name))
    out["view"] = (i.get_view_definition("i1019_v"),
                   [c["name"] for c in i.get_columns("i1019_v")])
    return out


def run(label, host):
    engine = sa.create_engine(URL.create(
        "smartwire", username=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], host=host,
        port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ["SMARTWIRE_TEST_DB"]))
    label = "%s %s" % (label, ".".join(
        map(str, engine.connect().dialect.server_version_info[:2])))
    try:
        drop_all(engine)
        with engine.begin() as c:
            for sql in SETUP:
                c.exec_driver_sql(sql)
        i = sa.inspect(engine)
        names = i.get_table_names()
        check(label, "get_table_names",
              {"i1019_p", "i1019_t", "I1019_Mixed"} <= set(names))
        check(label, "get_view_names", "i1019_v" in i.get_view_names())
        check(label, "get_sequence_names",
              "i1019_seq" in i.get_sequence_names())
        check(label, "get_procedure_names",
              "i1019_pr" in i.get_procedure_names())
        procs = [p for p in i.get_procedures() if p["name"] == "i1019_pr"]
        check(label, "get_procedures", [p["arguments"] for p in procs]
              == [ARGS], str(procs))
        check(label, "get_schema_names", len(i.get_schema_names()) >= 1)
        check(label, "get_temp_table_names is a list",
              isinstance(i.get_temp_table_names(), list))
        check(label, "get_foreign_table_names is a list",
              isinstance(i.get_foreign_table_names(), list))
        cols = i.get_columns("i1019_t")
        check(label, "get_columns",
              [(c["name"], c["nullable"]) for c in cols]
              == [("id", False), ("cust", False), ("amt", True),
                  ("pid", True)]
              and cols[2]["default"] == "0" and cols[1]["comment"] == "customer"
              and str(cols[2]["type"]) == "NUMERIC(12, 3)", str(cols)[:200])
        check(label, "get_columns of a quoted mixed-case table",
              [c["name"] for c in i.get_columns("I1019_Mixed")]
              == ["select", "Col Q"])
        check(label, "get_pk_constraint", i.get_pk_constraint("i1019_t") == {
            "constrained_columns": ["id", "cust"], "name": "i1019_t_pk"})
        fks = i.get_foreign_keys("i1019_t")
        check(label, "get_foreign_keys", len(fks) == 1
              and fks[0]["referred_table"] == "i1019_p"
              and fks[0]["constrained_columns"] == ["pid"], str(fks))
        check(label, "get_unique_constraints",
              i.get_unique_constraints("i1019_p")
              == [{"name": "i1019_p_uq", "column_names": ["code"]}])
        check(label, "get_table_options", i.get_table_options("i1019_t") == {
            "nzdbapi_distribute_on": ["cust", "id"],
            "nzdbapi_organize_on": ["amt"]})
        check(label, "get_table_comment",
              i.get_table_comment("i1019_t") == {"text": "issue 1019 table"})
        check(label, "get_view_definition",
              "I1019_T" in i.get_view_definition("i1019_v"))
        check(label, "has_table: table, view, missing",
              (i.has_table("i1019_t"), i.has_table("i1019_v"),
               i.has_table("i1019_none")) == (True, True, False))
        check(label, "has_sequence",
              (i.has_sequence("i1019_seq"), i.has_sequence("i1019_none"))
              == (True, False))
        t = sa.Table("i1019_t", sa.MetaData(), autoload_with=engine)
        check(label, "autoload_with: keys",
              [c.name for c in t.primary_key.columns] == ["id", "cust"]
              and len(t.foreign_key_constraints) == 1)
        for method in ("get_columns", "get_pk_constraint", "get_foreign_keys",
                       "get_unique_constraints", "get_table_options",
                       "get_table_comment", "get_view_definition"):
            raises(label, "%s of a missing object" % method,
                   lambda: getattr(sa.inspect(engine), method)("i1019_none"))
        raises(label, "get_ddl of a missing table",
               lambda: i.get_ddl("table", "i1019_none"))
        # DDL round trip.
        before = reflect(engine)
        plan = [("table", "i1019_p", {}), ("table", "i1019_t", {}),
                ("table", "I1019_Mixed", {}), ("view", "i1019_v", {}),
                ("sequence", "i1019_seq", {}), ("synonym", "i1019_s", {}),
                ("procedure", "i1019_pr", {"arguments": ARGS})]
        scripts = [(kind, name, i.get_ddl_statements(kind, name, **more))
                   for kind, name, more in plan]
        check(label, "get_ddl is the joined statements",
              i.get_ddl("table", "i1019_t") == "\n".join(scripts[1][2]))
        with engine.begin() as c:
            for sql in DROPS:
                c.exec_driver_sql(sql)
        for kind, name, statements in scripts:
            try:
                with engine.begin() as c:
                    for statement in statements:
                        c.exec_driver_sql(statement)
                check(label, "DDL of %s %s runs" % (kind, name), True)
            except exc.DBAPIError as e:
                check(label, "DDL of %s %s runs" % (kind, name), False,
                      str(e).splitlines()[0][:120])
        after = reflect(engine)
        check(label, "round trip: reflection is equal", before == after,
              "" if before == after else "before %s after %s"
              % (before, after))
        i2 = sa.inspect(engine)
        check(label, "sequence and procedure are back",
              "i1019_seq" in i2.get_sequence_names()
              and "i1019_pr" in i2.get_procedure_names())
    finally:
        drop_all(engine)
        left = [n for n in sa.inspect(engine).get_table_names()
                if n.lower().startswith("i1019")]
        check(label, "every test table dropped", left == [], str(left))
        engine.dispose()


def main():
    hosts = [h.strip() for h in
             os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h.strip()]
    if not hosts or not os.environ.get("SMARTWIRE_TEST_DB"):
        print("SKIP: set SMARTWIRE_TEST_HOSTS and SMARTWIRE_TEST_DB")
        return 2
    for n, host in enumerate(hosts):
        try:
            run("host%d" % (n + 1), host)
        except Exception as e:
            check("host%d" % (n + 1), "run", False,
                  "%s: %s" % (type(e).__name__, e))
    print("%d checks failed" % len(FAILS) if FAILS else "all checks passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
