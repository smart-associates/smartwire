# Test for #1041: the catalog API and the DDL reconstruction.
#  - src/catalog-queries.json equals the shared file (every query and DDL
#    rule is data; the driver holds no catalog SQL).
#  - The SQL builder and the DDL renderer give what the reference reader
#    packaging/catalog_queries.py gives for the same recorded rows
#    (test/catalog_fixture_1041.json).
#  - Values go through the literal API, identifiers are quoted, a NUL byte is
#    refused, and a failed or empty read of an object is an error.
# Run: julia --project=. test/catalog_1041_test.jl
include("../src/SmartWire.jl")
using .SmartWire
include("fake_nps_816.jl")
@async (sleep(240); println(stderr, "FAILED: watchdog"); exit(1))
const SW = SmartWire
const Cat = SmartWire.Catalog
threw(f) = try f(); nothing catch e; e end
errs(f, parts...) = (e = threw(f); e isa SW.SmartWireError && all(p -> occursin(p, e.msg), parts))

# ---- the copy equals the shared file ------------------------------------------------
shared = joinpath(@__DIR__, "..", "..", "catalog-queries.json")
check(isfile(shared) && read(shared) == read(Cat.FILE), "src/catalog-queries.json equals the shared catalog file")
# No catalog SQL in the code: the reader names no catalog view and no SELECT.
code = read(joinpath(@__DIR__, "..", "src", "catalog.jl"), String)
code = replace(code, r"^\s*#.*$"m => "")                       # comments may explain
code = replace(code, r"\"\"\".*?\"\"\""s => "")                # docstrings too
check(!occursin(r"_v_[a-z]"i, replace(code, "_v_[a-z0-9_]+" => "")) && !occursin(r"\bSELECT\b|\bFROM\s+\w"i, code),
      "catalog.jl holds no catalog SQL")

fixture, _ = SW.json_value(read(joinpath(@__DIR__, "catalog_fixture_1041.json")), 1)

# ---- versions and the choice of a row --------------------------------------------------
for v in fixture["versions"]
    check(Cat.parse_version(v["text"]) == v["version"], "parse_version($(repr(v["text"])))")
end
check(threw(() -> Cat.parse_version("no digits")) isa SW.SmartWireError, "a text with no version is an error")
doc2 = Dict{String,Any}("queries" => Any[
    Dict{String,Any}("key" => "k", "rule_order" => 20, "is_active" => true, "min_nps" => "7.2", "max_nps" => nothing, "sql" => "new"),
    Dict{String,Any}("key" => "k", "rule_order" => 10, "is_active" => true, "min_nps" => "7.2", "max_nps" => "7.2", "sql" => "old"),
    Dict{String,Any}("key" => "k", "rule_order" => 5, "is_active" => false, "min_nps" => nothing, "max_nps" => nothing, "sql" => "off")])
check(Cat.query_row("k", [7, 2, 1, 11]; doc=doc2)["sql"] == "old" && Cat.query_row("k", [11, 2]; doc=doc2)["sql"] == "new",
      "the first active row in rule_order whose range holds the version (max_nps 7.2 holds 7.2.1.11)")
check(errs(() -> Cat.query_row("k", [6, 0]; doc=doc2), "no active row"), "no row for the version is an error")
check(errs(() -> Cat.query_row("nope", [11, 2]), "no active row for query 'nope'"), "an unknown key is an error")

# ---- the SQL builder against the reference ---------------------------------------------
for b in fixture["builds"]
    row = Cat.query_row(b["key"], Cat.parse_version(b["version"]))
    sql, vals = Cat.build(row, b["params"])
    check(sql == b["sql"] && vals == b["values"], "build $(b["key"]) $(b["params"]) equals the reference")
end
trow = Cat.query_row("table", [11, 2])
check(errs(() -> Cat.build(trow, Dict("schema" => "S")), "needs the parameter 'relation'"), "a missing required parameter is an error")
check(errs(() -> Cat.build(trow, Dict("schema" => "S", "relation" => "T", "bogus" => 1)), "has no parameter bogus"), "an unknown parameter is an error")
check(errs(() -> Cat.build(trow, Dict("schema" => "S", "relation" => "T", "database" => "")), "identifier 'database' is empty"), "an empty identifier is an error")
check(errs(() -> Cat.build(trow, Dict("schema" => "S", "relation" => "T", "min_objid" => "1; DROP")), "must be an integer"), "an int parameter takes only an integer")
check(errs(() -> Cat.build(trow, Dict("schema" => "S", "relation" => "T", "database" => "a\0b")), "NUL byte"), "a NUL byte in an identifier is refused")
# A value becomes one literal; an identifier one quoted name.
sql, vals = Cat.build(trow, Dict("schema" => "x' OR '1'='1", "relation" => "T", "database" => "a\"b; DROP TABLE t --"))
text = SW.render_params(sql, vals)
check(occursin("FROM \"a\"\"b; DROP TABLE t --\".._v_table", text) && occursin("schema = 'x'' OR ''1''=''1'", text),
      "a value is one literal and a database name is one quoted identifier ($text)")
check(threw(() -> SW.render_params(sql, Any["a\0b", "T", 1])) isa SW.SmartWireError, "a NUL byte in a value is refused by the literal API")
check(Cat.like_escape("I1041_T%\\") == "I1041\\_T\\%\\\\", "like_escape puts a backslash before _, % and backslash")

# ---- the DDL renderer against the reference ----------------------------------------------
for d in fixture["ddl"]
    rows = d["rows"]
    got = try
        Cat.render_ddl(d["kind"], Cat.parse_version(d["version"]), d["params"], (k, p) -> rows[k])
    catch e
        e isa SW.SmartWireError || rethrow()
        e
    end
    if d["error"] === nothing
        check(got == d["statements"], "DDL '$(d["title"])' equals the reference" * (got == d["statements"] ? "" : ": $(repr(got))"))
    else
        # The reference names the reason after the parameters: compare that part.
        reason = split(d["error"], "}: "; limit=2)[end]
        reason = replace(reason, "None" => "nothing", r"query '(\w+)'" => s"query '\1'")
        check(got isa SW.SmartWireError && occursin(split(reason, ": ")[end], got.msg),
              "DDL '$(d["title"])' is refused as in the reference ($(got isa Exception ? got.msg : got))")
    end
end

# ---- through a connection (fake appliance) -------------------------------------------------
tdesc(cols...) = msg('T', vcat(UInt8[0, length(cols)],
    reduce(vcat, [vcat(cstr(n), i32(o), UInt8[0, 0], i32(-1), [0x00]) for (n, o) in cols])))
function trow_msg(vals...)
    n = length(vals)
    bm = zeros(UInt8, cld(n, 8))
    body = UInt8[]
    for (i, v) in enumerate(vals)
        v === nothing && continue
        bm[(i-1)÷8+1] |= 0x80 >> ((i-1) % 8)
        append!(body, i32(ncodeunits(string(v)) + 4)); append!(body, codeunits(string(v)))
    end
    msg('D', vcat(bm, body))
end
const VERSION_ASKED = Ref(0)
const FAIL = Ref(false)
f = fake_nps() do f, s, sql
    out = if FAIL[]
        vcat(errmsg("ERROR:  Permission denied on \"_V_TABLE\"."), ready())
    elseif occursin("version()", sql)
        VERSION_ASKED[] += 1
        vcat(tdesc(("VERSION", 25)), trow_msg("Release 11.2.1.10 [Build 300]"), tagmsg("SELECT 1"), ready())
    elseif occursin("_v_schema", sql)
        vcat(tdesc(("DATABASE", 19), ("SCHEMA", 19), ("OWNER", 19), ("SCHEMAID", 23)),
             trow_msg("SWDB", "ADMIN", "ADMIN", 3), tagmsg("SELECT 1"), ready())
    elseif occursin("_v_table ", sql) && occursin("LIKE", sql)
        vcat(tdesc(("DATABASE", 19), ("SCHEMA", 19), ("TABLENAME", 19), ("OBJTYPE", 19), ("OWNER", 19), ("DESCRIPTION", 25), ("OBJID", 23)),
             trow_msg("SWDB", "ADMIN", "T1", "TABLE", "ADMIN", nothing, 300001),
             trow_msg("SWDB", "ADMIN", "T2", "TABLE", "ADMIN", "second", 300002), tagmsg("SELECT 2"), ready())
    elseif occursin("_v_table ", sql) && occursin("'NONE'", sql)
        vcat(tdesc(("DATABASE", 19), ("SCHEMA", 19), ("TABLENAME", 19), ("OBJTYPE", 19), ("OWNER", 19), ("DESCRIPTION", 25), ("OBJID", 23)),
             tagmsg("SELECT 0"), ready())
    elseif occursin("_v_view", sql)
        # one column too few: the driver must refuse the answer
        vcat(tdesc(("DATABASE", 19)), trow_msg("SWDB"), tagmsg("SELECT 1"), ready())
    elseif occursin("FROM \"SWDB\".\"ADMIN\".\"SQ\"", sql)
        vcat(tdesc(("SEQUENCE_NAME", 19), ("DATA_TYPE", 25), ("DATATYPE", 26), ("LAST_VALUE", 20), ("INCREMENT_BY", 20), ("MIN_VALUE", 20),
                   ("MAX_VALUE", 20), ("IS_CYCLED", 16), ("IS_CALLED", 16), ("CACHE_VALUE", 20), ("START_WITH", 20)),
             trow_msg("SQ", "BIGINT", 20, 100, 5, 1, 9223372036854775807, "f", "t", 100000, 105), tagmsg("SELECT 1"), ready())
    else
        vcat(tdesc(("X", 23)), tagmsg("SELECT 0"), ready())
    end
    write(s, out); flush(s)
end
c = fake_conn(f)
check(Cat.server_version(c) == [11, 2, 1, 10] && Cat.server_version(c) == [11, 2, 1, 10] && VERSION_ASKED[] == 1,
      "the server version is read once for a connection")
t = Cat.tables(c; schema="ADMIN", pattern="T%")
check(length(t) == 2 && t[1].tablename == "T1" && t[1].description === missing && t[2].objid === Int32(300002) &&
      propertynames(t[1]) == (:database, :schema, :tablename, :objtype, :owner, :description, :objid),
      "tables gives typed rows with the column names of the file ($(t))")
check(occursin("schema LIKE 'ADMIN' AND tablename LIKE 'T%' AND objtype LIKE '%' AND objid >  200000", f.seen[end]),
      "the values go through the literal API, with the defaults of the file ($(f.seen[end]))")
Cat.tables(c; database="Other", system=true)
check(occursin("FROM \"Other\".._v_table", f.seen[end]) && occursin("objid >  0", f.seen[end]), "database is a quoted identifier; system=true lists all")
check(errs(() -> Cat.keys(c, "ADMIN", "NONE"), "found no row: no such object"), "keys of a table that does not exist is an error, never 'no keys'")
check(errs(() -> Cat.ddl(c, "table", "ADMIN", "NONE"), "no table", "no such object"), "the DDL of a table that does not exist is an error")
check(errs(() -> Cat.views(c), "gave 1 columns, and the catalog file lists 6"), "an answer with other columns is refused")
check(errs(() -> Cat.ddl(c, "index", "ADMIN", "T1"), "no active row for DDL object 'index'"), "an object kind that the file does not have is an error")
check(errs(() -> Cat.ddl(c, "procedure", "ADMIN", "P"), "needs `arguments`"), "a procedure needs its arguments")
check(errs(() -> Cat.ddl(c, "table", "ADMIN", "T1"; arguments="()"), "takes no `arguments`"), "arguments for another kind is an error")
# A sequence rule needs the database as an identifier: the stored name of the current one.
d = Cat.ddl(c, "sequence", "ADMIN", "SQ")
check(d == ["CREATE SEQUENCE \"ADMIN\".\"SQ\" AS BIGINT START WITH 105 INCREMENT BY 5 MINVALUE 1 MAXVALUE 9223372036854775807 NO CYCLE;"],
      "the DDL of a sequence through the connection ($d)")
check("sequence" in Cat.ddl_kinds(c) && "table" in Cat.ddl_kinds(c), "ddl_kinds lists the objects of the file")
# A failed catalog read is an error, never an empty list.
FAIL[] = true
e = threw(() -> Cat.tables(c))
check(e isa SW.SmartWireError && occursin("Permission denied", e.msg), "a failed catalog read throws ($(repr(e)))")
FAIL[] = false
check(length(Cat.tables(c)) == 2, "the connection stays usable")
SW.close(c); close(f.srv)

if failures > 0
    println(stderr, "$failures failure(s)")
    exit(1)
end
println("all ok")
