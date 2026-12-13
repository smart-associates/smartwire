# Live check for the catalog extension (CATALOG-AND-LOAD.md sections 3 to 5) on a real appliance.
#  1. Make the test objects ICX_JULIA_* in a test schema (or, when the user may not create a
#     schema, in its own schema).
#  2. Call each new list function once and check the answer.
#  3. Render the DDL of the test external table; drop it; run the DDL; compare the catalog row.
#  4. export_ddl of the schema; drop the objects; run the export; compare the DDL again.
#  5. Drop every test object.
# Hosts: SMARTWIRE_TEST_HOSTS (comma list), user SMARTWIRE_TEST_USER, password
# SMARTWIRE_TEST_PASSWORD, database SMARTWIRE_TEST_DB. Tiny queries only.
# Not run by CI. Run: julia --project=. test/catalog_1111_live.jl
include("../src/SmartWire.jl")
using .SmartWire
const Cat = SmartWire.Catalog
hosts = filter(!isempty, split(get(ENV, "SMARTWIRE_TEST_HOSTS", ""), ","))
isempty(hosts) && (println("set SMARTWIRE_TEST_HOSTS"); exit(2))
const DB = get(ENV, "SMARTWIRE_TEST_DB", "")
isempty(DB) && (println("set SMARTWIRE_TEST_DB"); exit(2))
fails = 0
function check(ok, what)
    global fails += ok ? 0 : 1
    println(ok ? "ok   " : "FAIL ", what); flush(stdout)
end
threw(f) = try f(); nothing catch e; e end
conn(h) = SmartWire.connect(host=String(h), database=DB, user=ENV["SMARTWIRE_TEST_USER"],
                            password=ENV["SMARTWIRE_TEST_PASSWORD"])
qry(c, sql) = SmartWire.query(c, sql)
const EXT_FILE = "/tmp/icx_julia_ext.txt"

for h in hosts
    c = conn(h)
    println("--- appliance ", findfirst(==(h), hosts))
    cur = SmartWire.query(c, "SELECT CURRENT_SCHEMA").rows[1][1]
    schema = "ICX_JULIA_S"
    own = false
    e = threw(() -> qry(c, "CREATE SCHEMA $schema"))
    if e === nothing
        own = true
    else
        schema = String(cur)
        println("note: no CREATE SCHEMA ($(first(string(e.msg), 60))); using the schema ", schema)
    end
    q = schema * "."
    objs = ["ICX_JULIA_EXT", "ICX_JULIA_T", "ICX_JULIA_V", "ICX_JULIA_SY", "ICX_JULIA_SQ"]
    drop_all() = for d in ["DROP SYNONYM $(q)ICX_JULIA_SY", "DROP VIEW $(q)ICX_JULIA_V", "DROP SEQUENCE $(q)ICX_JULIA_SQ",
                           "DROP TABLE $(q)ICX_JULIA_EXT", "DROP TABLE $(q)ICX_JULIA_T"]
        try qry(c, d) catch end
    end
    drop_all()
    try
        qry(c, "CREATE TABLE $(q)ICX_JULIA_T (ID INTEGER NOT NULL, NAME VARCHAR(20)) DISTRIBUTE ON (ID)")
        qry(c, "INSERT INTO $(q)ICX_JULIA_T VALUES (1, 'a')")
        qry(c, "CREATE EXTERNAL TABLE $(q)ICX_JULIA_EXT (ID INTEGER, NAME VARCHAR(20)) USING (DATAOBJECT('$EXT_FILE') DELIMITER ',' " *
               "NULLVALUE 'N/A' SKIPROWS 1 MAXERRORS 7 REQUIREQUOTES TRUE QUOTEDVALUE DOUBLE DATESTYLE 'DMY')")
        qry(c, "COMMENT ON TABLE $(q)ICX_JULIA_EXT IS 'icx julia external'")
        qry(c, "CREATE VIEW $(q)ICX_JULIA_V AS SELECT ID FROM $(q)ICX_JULIA_T")
        qry(c, "CREATE SEQUENCE $(q)ICX_JULIA_SQ AS BIGINT START WITH 5 INCREMENT BY 2")
        qry(c, "CREATE SYNONYM $(q)ICX_JULIA_SY FOR $(q)ICX_JULIA_T")

        # ---- the list functions: each is called once ----
        ts = Cat.table_sizes(c; schema=schema, pattern="ICX_JULIA%")
        check(any(r -> r.tablename == "ICX_JULIA_T", ts), "table_sizes lists the test table ($(length(ts)) rows)")
        s = Cat.sessions(c)
        check(!isempty(s), "sessions lists at least the own session ($(length(s)))")
        rq = Cat.running_queries(c)
        check(rq isa Vector, "running_queries answers ($(length(rq)) rows)")
        qh = Cat.query_history(c)
        check(qh isa Vector, "query_history answers ($(length(qh)) rows)")
        u = Cat.users(c)
        check(!isempty(u), "users lists at least the own user ($(length(u)))")
        g = Cat.groups(c)
        check(g isa Vector, "groups answers ($(length(g)) rows)")
        gm = Cat.group_members(c)
        check(gm isa Vector, "group_members answers ($(length(gm)) rows)")
        fn = Cat.functions(c; system=true, pattern="UPPER")
        check(!isempty(fn), "functions(system=true) lists a built-in function ($(length(fn)))")
        ag = Cat.aggregates(c; system=true, pattern="SUM")
        check(!isempty(ag), "aggregates(system=true) lists a built-in aggregate ($(length(ag)))")
        ob = Cat.objects(c; schema=schema, pattern="ICX_JULIA%")
        check(sort([r.objname for r in ob if r.objname != "ICX_JULIA_SY"]) == sort(setdiff(objs, ["ICX_JULIA_SY"])),
              "objects finds the test table, external table, view and sequence ($(sort([(r.objname, r.objtype) for r in ob])))")
        pv = Cat.plain_views(c; schema=schema, pattern="ICX_JULIA%")
        check(length(pv) == 1 && pv[1].viewname == "ICX_JULIA_V" && pv[1].objtype == "VIEW", "plain_views lists only the plain view")
        et = Cat.external_table(c, schema, "ICX_JULIA_EXT")
        check(length(et) == 1 && et[1].dataobject == EXT_FILE && et[1].delim == "," && et[1].skiprows == 1 &&
              et[1].maxerrors == 7 && et[1].nullvalue == "N/A" && et[1].datestyle == "DMY", "external_table gives the options ($(et))")
        check(threw(() -> Cat.external_table(c, schema, "ICX_JULIA_NOPE")) isa SmartWire.SmartWireError,
              "external_table of a missing table is an error")

        # ---- the external table DDL: render, drop, run, compare ----
        d1 = Cat.ddl(c, "external_table", schema, "ICX_JULIA_EXT")
        println(join(d1, "\n"))
        qry(c, "DROP TABLE $(q)ICX_JULIA_EXT")
        for st in d1; qry(c, String(rstrip(st, ';'))); end
        et2 = Cat.external_table(c, schema, "ICX_JULIA_EXT")
        strip_id(r) = NamedTuple(k => v for (k, v) in pairs(r))
        check(isequal(strip_id.(et2), strip_id.(et)), "the external table runs again with the same _v_external row")
        check(Cat.ddl(c, "external_table", schema, "ICX_JULIA_EXT") == d1, "the DDL of the re-made external table is the same text")

        # ---- export_ddl ----
        ex = Cat.export_ddl(c, schema; objects=["TABLE", "external_table", "view", "sequence", "synonym"])
        mine = filter(s -> occursin("ICX_JULIA_", s), ex)
        order = [findfirst(s -> occursin(k, s), mine) for k in (r"^CREATE SEQUENCE", r"^CREATE TABLE", r"^CREATE EXTERNAL TABLE", r"^CREATE (OR REPLACE )?VIEW", r"^CREATE (OR REPLACE )?SYNONYM")]
        check(all(!isnothing, order) && issorted(order), "export_ddl gives sequence, table, external table, view, synonym in run order ($(length(ex)) statements)")
        e2 = threw(() -> Cat.export_ddl(c, lowercase(schema)))
        check(e2 isa SmartWire.SmartWireError && occursin("no such schema", e2.msg), "export_ddl of a schema in the wrong case is not found")
        e3 = threw(() -> Cat.export_ddl(c, schema; objects=String[]))
        check(e3 isa SmartWire.SmartWireError && occursin("objects is empty", e3.msg), "export_ddl with an empty filter is an error")
        e4 = threw(() -> Cat.export_ddl(c, schema; objects="view"))
        check(e4 isa SmartWire.SmartWireError, "export_ddl with a plain string is an error")
        drop_all()
        for st in mine; qry(c, String(rstrip(st, ';'))); end
        ex2 = Cat.export_ddl(c, schema; objects=["TABLE", "external_table", "view", "sequence", "synonym"])
        check(isequal(filter(s -> occursin("ICX_JULIA_", s), ex2), mine), "the export runs again and gives the same DDL ($(length(mine)) statements)")
    finally
        drop_all()
        own && try qry(c, "DROP SCHEMA $schema") catch end
        SmartWire.close(c)
    end
end
println(fails == 0 ? "all ok" : "$fails failure(s)")
exit(fails == 0 ? 0 : 1)
