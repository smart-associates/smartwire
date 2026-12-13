# Test for the names rule of the catalog functions (CATALOG-AND-LOAD.md 5.1,
# batch B1). One fold function, Catalog.fold_name, reads a name the way an SQL
# statement reads it. The load of batch B2 uses the same function.
#  - A plain name and a plain LIKE pattern fold to the identifier_case of the
#    server (read once for each connection with the identifier_case query).
#  - A name in double quotes keeps its case ("" is one quote).
#  - A LOWERCASE server folds to lower case; an unknown case is an error.
#  - The fold works on each character: icx_straße becomes ICX_STRAßE.
#  - The generic Catalog.fetch does not fold. A fully quoted call sends no
#    identifier_case query. keys() of a missing table is a not-found error.
# Run: julia --project=. test/catalog_names_b1_test.jl
include("../src/SmartWire.jl")
using .SmartWire
include("fake_nps_816.jl")
@async (sleep(240); println(stderr, "FAILED: watchdog"); exit(1))
const SW = SmartWire
const Cat = SmartWire.Catalog
threw(f) = try f(); nothing catch e; e end
errs(f, parts...) = (e = threw(f); e isa SW.SmartWireError && all(p -> occursin(p, e.msg), parts))
doc = Cat.DOC
fold(case, text) = Cat.fold_name(doc, case, text)

# ---- fold_name ------------------------------------------------------------------------------
check(fold("UPPERCASE", "admin") == "ADMIN" && fold("UPPERCASE", "Mixed_Case1") == "MIXED_CASE1", "a plain name folds to upper case")
check(fold("LOWERCASE", "ADMIN") == "admin", "a LOWERCASE server folds to lower case")
check(errs(() -> fold("MIXEDCASE", "admin"), "no active identifier_folds row", "MIXEDCASE"), "an unknown identifier_case is an error")
check(errs(() -> fold(nothing, "admin"), "no active identifier_folds row"), "no identifier_case is an error")
check(fold("UPPERCASE", "\"admin\"") == "admin" && fold("LOWERCASE", "\"ADMIN\"") == "ADMIN", "a quoted name keeps its case")
check(fold("MIXEDCASE", "\"admin\"") == "admin", "a quoted name needs no identifier_case")
check(fold("UPPERCASE", "\"O'Brien\"") == "O'Brien", "a single quote inside a quoted name is normal")
check(fold("UPPERCASE", "\"a\"\"b\"") == "a\"b", "a doubled quote inside a quoted name is one quote")
check(fold("UPPERCASE", "\"\"") == "", "\"\" is the empty name (the caller refuses it later)")
for bad in ("\"abc", "\"", "\"a\"b\"", "\"abc\"\"")
    check(errs(() -> fold("UPPERCASE", bad), "is not complete"), "an incomplete quoted name is an error ($(repr(bad)))")
end
check(errs(() -> fold("UPPERCASE", 5), "must be text"), "a name that is not text is an error")
# A character with no single-character upper form stays as it is.
check(fold("UPPERCASE", "icx_straße") == "ICX_STRAßE", "ß stays ß (NPS stores icx_straße as ICX_STRAßE)")
check(fold("UPPERCASE", "café ǆ ı") == "CAFÉ Ǆ I", "other characters fold one by one")
check(fold("LOWERCASE", "İX") == "İx", "the capital dotted I has a two-character lower form and stays")
check(fold("UPPERCASE", "ﬁ") == "ﬁ" && fold("UPPERCASE", "ᾀ") == "ᾀ", "ligatures and Greek forms with a longer upper form stay")

# ---- through a connection ------------------------------------------------------------------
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
const CASE = Ref("UPPERCASE")
const ROWS = Dict{String,Vector{Vector{Any}}}()
select_list(sql) = first(split(sql, " FROM "))
query_row_for_sql(sql) = first(sort([r for r in Cat.DOC["queries"] if r["is_active"] === true && Cat.in_range(r, [11, 2, 1, 10]) &&
                                     select_list(r["sql"]) == select_list(sql)]; by=r -> r["rule_order"]))
view_of(sql) = (m = match(r"FROM (?:\"[^\"]*\"\.\.)?(_v_\w+)", sql); m === nothing ? nothing : m.captures[1])
f = fake_nps() do f, s, sql
    out = if occursin("version()", sql)
        vcat(tdesc(("VERSION", 25)), trow_msg("Release 11.2.1.10 [Build 300]"), tagmsg("SELECT 1"), ready())
    elseif sql == "SELECT identifier_case"
        vcat(tdesc(("IDENTIFIER_CASE", 25)), trow_msg(CASE[]), tagmsg("SELECT 1"), ready())
    else
        v = view_of(sql)
        qrow = query_row_for_sql(sql)
        rows = get(ROWS, v, Vector{Any}[])
        vcat(tdesc(((uppercase(n), 25) for n in qrow["columns"])...), (trow_msg(r...) for r in rows)..., tagmsg("SELECT $(length(rows))"), ready())
    end
    write(s, out); flush(s)
end
cases_asked(f) = count(==("SELECT identifier_case"), f.seen)
last_sql(f) = f.seen[end]
c = fake_conn(f)

Cat.tables(c; schema="admin", pattern="sales%")
check(occursin("schema LIKE 'ADMIN' AND tablename LIKE 'SALES%'", last_sql(f)), "tables: a plain schema and a plain pattern fold ($(last_sql(f)))")
Cat.tables(c; schema="\"admin\"", pattern="\"Sales%\"")
check(occursin("schema LIKE 'admin' AND tablename LIKE 'Sales%'", last_sql(f)), "tables: quoted values keep their case ($(last_sql(f)))")
Cat.tables(c; schema="admin", objtype="external table")
check(occursin("objtype LIKE 'external table'", last_sql(f)), "an object type is not a name: it does not fold ($(last_sql(f)))")
threw(() -> Cat.columns(c, "admin", "icx_straße"))  # no row: the SQL is the proof
check(occursin("schema = 'ADMIN'", last_sql(f)) && occursin("'ICX_STRAßE'", last_sql(f)), "columns: a plain relation with ß finds ICX_STRAßE ($(last_sql(f)))")
check(cases_asked(f) == 1, "identifier_case is read once for the connection ($(cases_asked(f)) reads)")
Cat.databases(c; pattern="sw%"); Cat.schemas(c; database="swtest"); Cat.views(c; pattern="v%"); Cat.procedures(c; pattern="p%")
Cat.synonyms(c; pattern="s%"); Cat.sequences(c; pattern="q%"); Cat.plain_views(c; pattern="v%"); Cat.objects(c; pattern="o%")
Cat.users(c; pattern="adm%"); Cat.groups(c; pattern="g%"); Cat.group_members(c; group="g%", user="u%")
Cat.functions(c; pattern="f%"); Cat.aggregates(c; pattern="a%"); Cat.table_sizes(c; pattern="t%"); Cat.sessions(c; user="adm%", database="sw%")
Cat.query_history(c; user="adm%")
check(occursin("qh_user, '') LIKE 'ADM%'", last_sql(f)), "query_history: a plain user pattern folds ($(last_sql(f)))")
check(occursin("'SW%'", f.seen[end-1]), "sessions: a plain database pattern folds ($(f.seen[end-1]))")
check(cases_asked(f) == 1, "every named function reads identifier_case once for the connection")

# ddl: the names fold, the arguments of a procedure do not.
ROWS["_v_procedure"] = Vector{Any}[]
r = threw(() -> Cat.ddl(c, "procedure", "admin", "myproc"; arguments="(integer)"))
asked = [q for q in f.seen if occursin("procedure", q) && occursin("MYPROC", q)]
check(r isa SW.SmartWireError && !isempty(asked) && occursin("'ADMIN'", asked[1]) && occursin("'(integer)'", asked[1]),
      "ddl: schema and name fold, the arguments of a procedure stay ($(isempty(asked) ? r : asked[1]))")
# A fully quoted call needs no identifier_case.
empty!(f.seen)
c_case = c.catalog_case
c.catalog_case = nothing
Cat.tables(c; schema="\"admin\"", pattern="\"x%\"")
check(cases_asked(f) == 0 && occursin("'admin'", last_sql(f)), "a fully quoted call sends no identifier_case query")
Cat.tables(c)
check(cases_asked(f) == 0, "a call with no name sends no identifier_case query")
Cat.tables(c; schema="admin")
check(cases_asked(f) == 1 && c.catalog_case == "UPPERCASE", "a plain name reads identifier_case, and the connection keeps it")
c.catalog_case = c_case

# The generic fetch does not fold.
threw(() -> Cat.fetch(c, "columns"; schema="admin", relation="lower_t"))
check(occursin("schema = 'admin'", last_sql(f)) && occursin("'lower_t'", last_sql(f)), "the generic fetch does not fold ($(last_sql(f)))")

# export_ddl
ROWS["_v_schema"] = Vector{Any}[Any["SWDB", "ADMIN", "ADMIN", 3]]
n0 = length(f.seen)
check(Cat.export_ddl(c, "admin") == String[], "export_ddl(conn, \"admin\") exports ADMIN")
check(any(q -> occursin("_v_schema", q) && occursin("schema LIKE 'ADMIN'", q), f.seen[n0+1:end]), "export_ddl: the schema check asks for ADMIN")
check(errs(() -> Cat.export_ddl(c, "\"admin\""), "no such schema", "\"admin\""), "export_ddl(conn, '\"admin\"') finds no schema on an UPPERCASE system")
check(errs(() -> Cat.export_ddl(c, "\"adm"), "is not complete"), "export_ddl: an incomplete quoted schema is an error")
check(errs(() -> Cat.export_ddl(c, ""), "needs a schema name"), "export_ddl: an empty schema is an error")

# keys: a table that does not exist is a not-found error, and the table query comes first.
n0 = length(f.seen)
e = threw(() -> Cat.keys(c, "admin", "nope"))
check(e isa SW.SmartWireError && occursin("no such object", e.msg), "keys of a missing table is a not-found error ($(e isa Exception ? e.msg : e))")
check(length(f.seen) - n0 == 1 && occursin("_v_table", f.seen[end]) && occursin("'NOPE'", f.seen[end]), "keys reads the table query first and sends no key query ($(f.seen[n0+1:end]))")

# A LOWERCASE server folds to lower case, and an unknown case is an error before any statement of the call.
SW.close(c)
CASE[] = "LOWERCASE"
c = fake_conn(f)
Cat.tables(c; schema="ADMIN", pattern="Sales%")
check(occursin("schema LIKE 'admin' AND tablename LIKE 'sales%'", last_sql(f)), "a LOWERCASE server folds a plain name to lower case ($(last_sql(f)))")
SW.close(c)
CASE[] = "MIXEDCASE"
c = fake_conn(f)
n0 = length(f.seen)
check(errs(() -> Cat.tables(c; schema="admin"), "no active identifier_folds row", "MIXEDCASE"), "an unknown identifier_case is an error")
check(all(!occursin("_v_table", q) for q in f.seen[n0+1:end]), "no catalog statement runs after an unknown identifier_case")
check(c.catalog_case === nothing, "an unknown identifier_case is not kept")
check(Cat.tables(c; schema="\"admin\"") isa Vector, "a quoted name still works on such a server")
SW.close(c); close(f.srv)

if failures > 0
    println(stderr, "$failures failure(s)")
    exit(1)
end
println("all ok")
