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


# ---- the DDL export against the reference (#1111, ddl.export) ------------------------------------
# Each case replays recorded answers. The Julia reader must make the same list
# calls (key and parameters, in order) and give the same statements as the
# reference reader packaging/catalog_queries.py.
export_error_parts = Dict(
    "a schema in the wrong case is not found" => ["no such schema", "\"my_s\""],
    "LIKE matches another schema only" => ["no such schema", "\"MY_S\""],
    "an empty objects list is an error" => ["objects is empty"],
    "a plain string for objects is an error" => ["objects must be a list"],
    "an unknown kind is an error" => ["no active row for index"],
    "an empty schema is an error" => ["needs a schema name"],
    "a refused external table names the object" => ["DDL export of external_table", "relation=\"EXT\"", "a fixed-length or compressed"],
    "a listed table that is gone names the object" => ["DDL export of table", "relation=\"GONE\"", "no such object"])
for e in fixture["exports"]
    calls = Any[]
    fetch_rows = function (key, params)
        push!(calls, Any[key, params])
        for r in e["responses"]
            r["key"] == key && all(kv -> get(params, kv.first, nothing) == kv.second, get(r, "when", Dict{String,Any}())) &&
                return r["rows"]
        end
        Any[]
    end
    got = try
        Cat.export_statements(Cat.parse_version(e["version"]), e["schema"], get(e, "database", nothing),
                              get(e, "objects", nothing), fetch_rows)
    catch ex
        ex isa SW.SmartWireError || rethrow()
        ex
    end
    if e["error"] === nothing
        check(got == e["statements"], "export '$(e["title"])' equals the reference" * (got == e["statements"] ? "" : ": $(repr(got))"))
    else
        parts = export_error_parts[e["title"]]
        check(got isa SW.SmartWireError && all(p -> occursin(p, got.msg), parts),
              "export '$(e["title"])' is an error as in the reference ($(got isa Exception ? got.msg : got))")
    end
    # The reference reads the sources of one object in the order of its file; this reader reads
    # the object source first, then the others by name. The calls of one export must be the same
    # set, and the list queries must come in the same order.
    lists = Set(vcat([Cat.DOC["ddl"]["export"]["schema_check"]["list_query"]], [r["list_query"] for r in Cat.DOC["ddl"]["export"]["order"]]))
    same = sort(map(repr, calls)) == sort(map(repr, e["calls"])) &&
           [c for c in calls if c[1] in lists && c[1] != "table" && c[1] != "view"] == [c for c in e["calls"] if c[1] in lists && c[1] != "table" && c[1] != "view"]
    check(same, "export '$(e["title"])' makes the same calls as the reference ($(length(calls)) of $(length(e["calls"])))")
end
# The order comes from the rows of the file, never from the code: a file with
# the synonym rule first and the sequence rule off exports in that order.
base_doc = Cat.DOC
function doc_with_order(order)
    d = Dict{String,Any}(k => v for (k, v) in base_doc)
    dd = Dict{String,Any}(k => v for (k, v) in base_doc["ddl"])
    dd["export"] = Dict{String,Any}(k => v for (k, v) in base_doc["ddl"]["export"])
    dd["export"]["order"] = order
    d["ddl"] = dd
    d
end
orders = [Dict{String,Any}(r) for r in base_doc["ddl"]["export"]["order"]]
swapped = [(r = Dict{String,Any}(o); o["object"] == "synonym" ? (r["rule_order"] = 1) : o["object"] == "sequence" ? (r["is_active"] = false) : nothing; r) for o in orders]
check([r["object"] for r in Cat.export_rows([11, 2], nothing; doc=doc_with_order(swapped))] == ["synonym", "table", "external_table", "view", "procedure"],
      "the export order is read from the rows (rule_order, is_active)")
oldonly = [(r = Dict{String,Any}(o); o["object"] == "view" && (r["max_nps"] = "7.2"); r) for o in orders]
check(!("view" in [r["object"] for r in Cat.export_rows([11, 2, 1, 10], nothing; doc=doc_with_order(oldonly))]) &&
      "view" in [r["object"] for r in Cat.export_rows([7, 2, 1, 11], nothing; doc=doc_with_order(oldonly))],
      "a row holds only the versions of min_nps and max_nps")
# A guard that fires stops the export: the error names the object, and no list query of a later kind runs.
refused = first(e for e in fixture["exports"] if e["title"] == "a refused external table names the object")
seen_keys = String[]
r = threw(() -> Cat.export_statements([11, 2, 1, 10], "MY_S", "DB", nothing, (key, p) -> begin
    push!(seen_keys, key)
    for x in refused["responses"]
        x["key"] == key && all(kv -> get(p, kv.first, nothing) == kv.second, get(x, "when", Dict{String,Any}())) && return x["rows"]
    end
    Any[]
end))
check(r isa SW.SmartWireError && occursin("DDL export of external_table", r.msg) && occursin("format is \"FIXED\"", r.msg) &&
      !("plain_views" in seen_keys) && !("procedures" in seen_keys) && !("synonyms" in seen_keys),
      "a refused object stops the export, is named, and no later kind is listed ($(r isa Exception ? r.msg : r), $seen_keys)")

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
const CASE = Ref("UPPERCASE")
f = fake_nps() do f, s, sql
    out = if FAIL[]
        vcat(errmsg("ERROR:  Permission denied on \"_V_TABLE\"."), ready())
    elseif sql == "SELECT identifier_case"
        vcat(tdesc(("IDENTIFIER_CASE", 25)), trow_msg(CASE[]), tagmsg("SELECT 1"), ready())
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
Cat.tables(c; database="\"Other\"", system=true)
check(occursin("FROM \"Other\".._v_table", f.seen[end]) && occursin("objid >  0", f.seen[end]), "database in double quotes keeps its case and is a quoted identifier; system=true lists all")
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


# ---- the new catalog functions through a connection (#1111) --------------------------------------
# The fake answers each catalog view with the columns of the file and no row,
# except for the rows that a test puts in `ROWS`.
const ROWS = Dict{String,Vector{Vector{Any}}}()
# The active query row of NPS 11 whose SELECT list is the one of the SQL that arrived.
select_list(sql) = first(split(sql, " FROM "))
query_row_for_sql(sql) = first(sort([r for r in Cat.DOC["queries"] if r["is_active"] === true && Cat.in_range(r, [11, 2, 1, 10]) &&
                                     select_list(r["sql"]) == select_list(sql)]; by=r -> r["rule_order"]))
function view_of(sql)
    m = match(r"FROM (?:\"[^\"]*\"\.\.)?(_v_\w+)", sql)
    m === nothing ? nothing : m.captures[1]
end
f2 = fake_nps() do f, s, sql
    out = if occursin("version()", sql)
        vcat(tdesc(("VERSION", 25)), trow_msg("Release 11.2.1.10 [Build 300]"), tagmsg("SELECT 1"), ready())
    elseif sql == "SELECT identifier_case"
        vcat(tdesc(("IDENTIFIER_CASE", 25)), trow_msg("UPPERCASE"), tagmsg("SELECT 1"), ready())
    else
        v = view_of(sql)
        qrow = query_row_for_sql(sql)
        oid(n) = n in ("allocated_bytes", "used_bytes") ? 20 : 25
        vcat(tdesc(((uppercase(n), oid(n)) for n in qrow["columns"])...),
             (trow_msg(r...) for r in get(ROWS, v, Vector{Any}[]))..., tagmsg("SELECT $(length(get(ROWS, v, [])))"), ready())
    end
    write(s, out); flush(s)
end
c2 = fake_conn(f2)
seen() = f2.seen[end]
wrappers = [
    ("table_sizes", () -> Cat.table_sizes(c2; database="DB 1", schema="S%", pattern="T%", system=true),
     ["\"DB 1\"..", "_v_table_storage_stat", "schema LIKE 'S%'", "tablename LIKE 'T%'", "objid >  0"]),
    ("table_sizes default", () -> Cat.table_sizes(c2), ["_v_table_storage_stat", "objid >  200000"]),
    ("sessions", () -> Cat.sessions(c2; user="AD%", database="SW%"), ["_v_session", "'AD%'", "'SW%'"]),
    ("running_queries", () -> Cat.running_queries(c2), ["_v_qrystat"]),
    ("query_history", () -> Cat.query_history(c2; user="\"x' OR '1'='1\""), ["_v_qryhist", "'x'' OR ''1''=''1'", "ORDER BY qh_tsubmit DESC"]),
    ("users", () -> Cat.users(c2; pattern="A%"), ["_v_user", "'A%'"]),
    ("groups", () -> Cat.groups(c2; pattern="G%"), ["_v_group", "'G%'"]),
    ("group_members", () -> Cat.group_members(c2; group="G%", user="U%"), ["_v_groupusers", "'G%'", "'U%'"]),
    ("functions", () -> Cat.functions(c2; database="DB", schema="S%", pattern="F%", system=true), ["\"DB\"..", "_v_function", "'S%'", "'F%'", "objid >  0"]),
    ("aggregates", () -> Cat.aggregates(c2; pattern="A%"), ["_v_aggregate", "'A%'", "objid >  200000"]),
    ("objects", () -> Cat.objects(c2; schema="S", pattern="O%", objtype="VIEW"), ["_v_objects", "'S'", "'O%'", "'VIEW'"]),
    ("plain_views", () -> Cat.plain_views(c2; database="DB", schema="S%", pattern="V%"), ["\"DB\"..", "_v_view", "'S%'", "'V%'", "'VIEW'"]),
]
for (name, call, parts) in wrappers
    res = call()
    check(res isa Vector && isempty(res) && all(p -> occursin(p, seen()), parts), "$name builds its SQL from the file ($(seen()))")
end
# An empty list is empty; a missing external table is an error.
check(isempty(Cat.running_queries(c2)), "running_queries: no row is an empty list")
check(errs(() -> Cat.external_table(c2, "ADMIN", "NOPE"; database="DB"), "found no row: no such object") &&
      occursin("_v_external", seen()) && occursin("'NOPE'", seen()) && occursin("\"DB\"..", seen()),
      "external_table: no row is an error, never an empty list ($(seen()))")
# NULL storage is `missing`, never 0.
ROWS["_v_table_storage_stat"] = [Any["ADMIN", "EMPTY_T", "TABLE", "ADMIN", "HASH", nothing, nothing, nothing, 300001]]
ts = Cat.table_sizes(c2)
check(length(ts) == 1 && ts[1].allocated_bytes === missing && ts[1].used_bytes === missing && ts[1].tablename == "EMPTY_T",
      "table_sizes: NULL storage is missing, not 0 ($(ts))")
# The export through a connection: a schema that is not there is an error; one that is there and empty gives [].
ROWS["_v_schema"] = [Any["SWDB", "MY_S", "ADMIN", 3]]
n0 = length(f2.seen)
check(Cat.export_ddl(c2, "MY_S"; database="SWDB") == String[], "export_ddl of a schema with no object of the six kinds is an empty list")
check(any(q -> occursin("_v_schema", q) && occursin("schema LIKE 'MY\\_S'", q), f2.seen[n0+1:end]) &&
      any(q -> occursin("_v_sequence", q), f2.seen[n0+1:end]), "export_ddl runs the schema check with the escaped schema, then every list query")
check(errs(() -> Cat.export_ddl(c2, "\"my_s\""), "no such schema"), "export_ddl: a quoted schema in the wrong case is not found")
n1 = length(f2.seen)
check(errs(() -> Cat.export_ddl(c2, "MY_S"; objects="view"), "objects must be a list") &&
      errs(() -> Cat.export_ddl(c2, "MY_S"; objects=String[]), "objects is empty") &&
      errs(() -> Cat.export_ddl(c2, "MY_S"; objects=[1]), "objects must be a list") &&
      errs(() -> Cat.export_ddl(c2, "MY_S"; objects=["index"]), "no active row for index") &&
      errs(() -> Cat.export_ddl(c2, ""), "needs a schema name") &&
      !any(q -> occursin("_v_schema", q) || occursin("_v_sequence", q), f2.seen[n1+1:end]),
      "export_ddl refuses a bad objects filter and an empty schema before it sends a list query")
SW.close(c2); close(f2.srv)

if failures > 0
    println(stderr, "$failures failure(s)")
    exit(1)
end
println("all ok")
