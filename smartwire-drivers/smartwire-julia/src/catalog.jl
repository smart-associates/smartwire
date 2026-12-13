# (#1041) The catalog API and the DDL reconstruction.
# Every catalog query and every DDL rule is DATA: this file reads them from
# src/catalog-queries.json, a byte-equal copy of the shared file
# smartwire-drivers/catalog-queries.json (#943). A query or DDL change is a
# change of that file, never of this code. packaging/catalog_queries.py is the
# reference reader; this reader follows its rules.
# This file is included inside `module SmartWire`.

"""
    SmartWire.Catalog

(#1041) Catalog functions on an open connection, and the CREATE text of an
object:

```julia
using .SmartWire: Catalog
Catalog.databases(conn)
Catalog.schemas(conn)
Catalog.tables(conn; schema="ADMIN", pattern="SALES%")
Catalog.views(conn); Catalog.procedures(conn); Catalog.synonyms(conn); Catalog.sequences(conn)
Catalog.columns(conn, "ADMIN", "ORDERS")
Catalog.keys(conn, "ADMIN", "ORDERS")       # primary, unique, foreign, referencing
Catalog.ddl(conn, "table", "ADMIN", "ORDERS")   # Vector{String}: the statements
Catalog.table_sizes(conn); Catalog.sessions(conn); Catalog.running_queries(conn); Catalog.query_history(conn)
Catalog.users(conn); Catalog.groups(conn); Catalog.group_members(conn)
Catalog.functions(conn); Catalog.aggregates(conn); Catalog.objects(conn); Catalog.plain_views(conn)
Catalog.external_table(conn, "ADMIN", "EXT")    # the options of one external table
Catalog.export_ddl(conn, "ADMIN")               # the DDL of a whole schema, in run order
```

- Each list is a `Vector` of `NamedTuple` rows (a Tables.jl table); the
  column names come from the catalog file.
- A name is the name as NPS stores it: an unquoted name is upper case. The
  functions never fold the case.
- A pattern is a LIKE pattern (`%`, `_`; backslash is the escape character).
  `Catalog.like_escape(name)` makes a pattern that matches one name.
- A failed read throws. An object that does not exist throws: it is never an
  empty answer.
"""
module Catalog

import ..SmartWire
using ..SmartWire: Connection, SmartWireError, Result

const FILE = joinpath(@__DIR__, "catalog-queries.json")
include_dependency(FILE)

catalog_error(msg::AbstractString) = SmartWireError("catalog: " * msg)

function parse_document(src::AbstractString)
    b = Vector{UInt8}(src)
    doc, i = SmartWire.json_value(b, 1)
    SmartWire.json_ws(b, i) > length(b) || error("catalog-queries.json: text after the JSON value")
    (doc isa AbstractDict && get(doc, "queries", nothing) isa Vector &&
     get(doc, "ddl", nothing) isa AbstractDict && get(doc["ddl"], "objects", nothing) isa Vector) ||
        error("catalog-queries.json: no 'queries' list or no 'ddl' objects")
    doc
end

"The parsed catalog file, read once per process. A broken file fails the load of the driver."
const DOC = parse_document(read(FILE, String))

# ---- versions and row choice ---------------------------------------------------------

"""
    Catalog.parse_version(text) -> Vector{Int}

"Release 7.2.1.11-P2 [Build 7]" or "11.2.1.10" gives [7, 2, 1, 11] or [11, 2, 1, 10].
"""
function parse_version(text::AbstractString)
    tail = occursin("Release", text) ? split(text, "Release"; limit=2)[2] : text
    m = match(r"(\d+(?:\.\d+)*)", tail)
    m === nothing && throw(catalog_error("no NPS version in $(repr(first(text, 80)))"))
    v = [tryparse(Int, x) for x in split(m.captures[1], '.')]
    any(isnothing, v) && throw(catalog_error("no NPS version in $(repr(first(text, 80)))"))
    Int[v...]
end

# A bound compares on as many numbers as it has: max_nps "7.2" holds 7.2.1.11.
function in_range(row, version::Vector{Int})
    lo = get(row, "min_nps", nothing); hi = get(row, "max_nps", nothing)
    if lo !== nothing
        b = parse_version(lo)
        version[1:min(end, length(b))] < b && return false
    end
    if hi !== nothing
        b = parse_version(hi)
        version[1:min(end, length(b))] > b && return false
    end
    true
end

# The first active row, in rule_order, whose version range holds the version.
function pick(rows, version::Vector{Int}, what::AbstractString)
    for row in sort(collect(rows); by=r -> r["rule_order"])
        row["is_active"] === true && in_range(row, version) && return row
    end
    throw(catalog_error("no active row for $what on NPS $(join(version, '.'))"))
end

query_row(key::AbstractString, version::Vector{Int}; doc=DOC) =
    pick((r for r in doc["queries"] if r["key"] == key), version, "query '$key'")
ddl_object(name::AbstractString, version::Vector{Int}; doc=DOC) =
    pick((o for o in doc["ddl"]["objects"] if o["object"] == name), version, "DDL object '$name'")

# ---- SQL building ----------------------------------------------------------------------

# A name that becomes an identifier: quoted, with each double quote doubled.
# A NUL byte would end the SQL text on the wire at that byte, so it is refused.
function quote_ident(name)::String
    s = String(string(name))
    occursin('\0', s) && throw(catalog_error("an identifier contains a NUL byte; nothing was sent"))
    "\"" * replace(s, "\"" => "\"\"") * "\""
end

function quote_literal(text)::String
    s = String(string(text))
    occursin('\0', s) && throw(catalog_error("a text value contains a NUL byte; nothing was sent"))
    "'" * replace(s, "'" => "''") * "'"
end

"""
    Catalog.like_escape(name) -> String

A LIKE pattern that matches exactly `name`: a backslash before each `_`, `%`
and backslash (NPS takes backslash as the LIKE escape character).
"""
like_escape(name::AbstractString) = replace(String(name), r"[\\_%]" => s"\\\0")

# (start, stop, name) of each :name outside literals, quoted names and :: casts.
function named_params(sql::String)
    out = Tuple{Int,Int,String}[]
    b = codeunits(sql)
    n = length(b)
    i = 1
    while i <= n
        ch = b[i]
        if ch == UInt8('\'') || ch == UInt8('"')
            j = i + 1
            while j <= n
                if b[j] == ch
                    (j < n && b[j+1] == ch) || break
                    j += 2
                    continue
                end
                j += 1
            end
            i = j + 1
        elseif ch == UInt8(':')
            if i < n && b[i+1] == UInt8(':')        # a cast such as '0'::NUMERIC
                i += 2
                continue
            end
            m = match(r"^[A-Za-z_][A-Za-z0-9_]*", SubString(sql, i + 1))
            if m === nothing
                i += 1
            else
                push!(out, (i, i + ncodeunits(m.match), String(m.match)))
                i += 1 + ncodeunits(m.match)
            end
        else
            i += 1
        end
    end
    out
end

const SQL_PLACEHOLDER = r"\{FROM(?::(_v_[a-z0-9_]+))?\}|\{IDENT:([a-z_][a-z0-9_]*)\}"

"""
    Catalog.build(row, params) -> (sql, values)

The SQL of a query row with `{FROM}` and `{IDENT:x}` filled, each `:name`
replaced by `?`, and the values in order. A missing required parameter, an
unknown parameter and an empty identifier are errors, never a NULL bind.
"""
function build(row, params::AbstractDict)
    key = row["key"]
    defs = Dict{String,Any}(p["name"] => p for p in row["params"])
    unknown = sort([String(k) for k in Base.keys(params) if !haskey(defs, String(k))])
    isempty(unknown) || throw(catalog_error("query '$key' has no parameter $(join(unknown, ", "))"))
    values = Dict{String,Any}()
    for (name, p) in defs
        # `nothing` means "not given": the default applies. A NULL bind would
        # give "schema LIKE NULL", no row, read as "no tables".
        v = get(params, name, nothing)
        v === missing && (v = nothing)
        v === nothing && (v = get(p, "default", nothing))
        v === nothing && get(p, "required", false) === true &&
            throw(catalog_error("query '$key' needs the parameter '$name'"))
        kind = p["kind"]
        if v !== nothing
            if kind == "int"
                v isa Integer && !(v isa Bool) ||
                    throw(catalog_error("query '$key': the parameter '$name' must be an integer"))
                v = Int(v)
            else
                v isa Union{AbstractString,Symbol} ||
                    throw(catalog_error("query '$key': the parameter '$name' must be text"))
                v = String(string(v))
                # An empty database name must not mean "the current database".
                kind == "identifier" && isempty(v) &&
                    throw(catalog_error("query '$key': the identifier '$name' is empty"))
            end
        end
        values[name] = v
    end
    # {FROM}, {FROM:_v_x} and {IDENT:name} in ONE pass (a function, so the
    # text put in is never scanned again and never read as a pattern).
    sql = replace(String(row["sql"]), SQL_PLACEHOLDER => function (text)
        m = match(SQL_PLACEHOLDER, text)
        if m.captures[2] === nothing
            db = get(values, "database", nothing)
            view = m.captures[1] === nothing ? row["view"] : m.captures[1]
            view isa AbstractString || throw(catalog_error("query '$key' uses {FROM} but has no view"))
            return (db === nothing ? "" : quote_ident(db) * "..") * view
        end
        v = get(values, m.captures[2], nothing)
        v === nothing && throw(catalog_error("query '$key' needs the identifier '$(m.captures[2])'"))
        quote_ident(v)
    end)
    out = IOBuffer()
    ordered = Any[]
    last = 1
    for (start, stop, name) in named_params(sql)
        haskey(defs, name) || throw(catalog_error("query '$key' uses :$name, which is not in its params"))
        write(out, SubString(sql, last, prevind(sql, start)))
        write(out, "?")
        push!(ordered, values[name])
        last = stop + 1
    end
    write(out, SubString(sql, last))
    (String(take!(out)), ordered)
end

# ---- running a catalog query ------------------------------------------------------------

"""
    Catalog.server_version(c) -> Vector{Int}

The NPS version of the connection ([11, 2, 1, 10]), read once with the
`nps_version` query of the catalog file.
"""
function server_version(c::Connection)::Vector{Int}
    c.nps_version === nothing || return c.nps_version
    # The version is not known yet, so the version query is the first active
    # row of its key, in rule_order, with no range check.
    cand = sort([r for r in DOC["queries"] if r["key"] == "nps_version" && r["is_active"] === true];
                by=r -> r["rule_order"])
    isempty(cand) && throw(catalog_error("no active row for query 'nps_version'"))
    row = cand[1]
    sql, vals = build(row, Dict{String,Any}())
    r = SmartWire.query(c, SmartWire.render_params(sql, vals))
    (length(r.rows) == 1 && length(r.rows[1]) == 1 && r.rows[1][1] isa String) ||
        throw(catalog_error("the version query gave no version"))
    c.nps_version = parse_version(r.rows[1][1])
end

"""
    Catalog.fetch(c, key; params...) -> Vector{NamedTuple}

Run the catalog query `key` of the file for the version of the server. The
values go through the driver's literal API (`render_params`); an identifier
is quoted. The rows have the column names of the file, with typed values. No
row for a query whose `empty_means` is "not_found" throws.
"""
function fetch(c::Connection, key::AbstractString; params...)
    fetch(c, key, Dict{String,Any}(String(k) => v for (k, v) in params))
end
function fetch(c::Connection, key::AbstractString, params::AbstractDict)
    row = query_row(key, server_version(c))
    sql, vals = build(row, params)
    r = SmartWire.query(c, SmartWire.render_params(sql, vals))
    rows = named_rows(row, r)
    isempty(rows) && get(row, "empty_means", nothing) == "not_found" &&
        throw(catalog_error("query '$key' found no row: no such object"))
    rows
end

# The rows of a result as NamedTuples with the column names of the file. A
# result with another column count is an error: a value must never land
# under the wrong name.
function named_rows(row, r::Result)
    names = Tuple(Symbol(n) for n in row["columns"])
    length(r.columns) == length(names) || throw(catalog_error("query '$(row["key"])' gave " *
        "$(length(r.columns)) columns, and the catalog file lists $(length(names))"))
    oids = [o for (_, o) in r.columns]
    [NamedTuple{names}(Tuple(SmartWire.typed_value(oids[j], x[j]) for j in eachindex(oids))) for x in r.rows]
end

# ---- the catalog API ---------------------------------------------------------------------

_min(system::Bool) = system ? 0 : nothing     # nothing = the default of the file

"The databases whose name matches `pattern` (a LIKE pattern)."
databases(c::Connection; pattern=nothing) = fetch(c, "databases"; database_pattern=pattern)

"The schemas of `database` (default: the current one). `system=true` lists the system schemas too."
schemas(c::Connection; database=nothing, pattern=nothing, system::Bool=false) =
    fetch(c, "schemas"; database=database, schema_pattern=pattern, min_schemaid=_min(system))

"The tables. `objtype` is a LIKE pattern for TABLE, EXTERNAL TABLE and TEMP TABLE."
tables(c::Connection; database=nothing, schema=nothing, pattern=nothing, objtype=nothing, system::Bool=false) =
    fetch(c, "tables"; database=database, schema_pattern=schema, table_pattern=pattern,
          objtype_pattern=objtype, min_objid=_min(system))

"The views. `system=true` lists the built-in system views too."
views(c::Connection; database=nothing, schema=nothing, pattern=nothing, system::Bool=false) =
    fetch(c, "views"; database=database, schema_pattern=schema, view_pattern=pattern, min_objid=_min(system))

"The columns of one table, view or sequence, by the names as NPS stores them. No such relation throws."
columns(c::Connection, schema::AbstractString, relation::AbstractString; database=nothing) =
    fetch(c, "columns"; database=database, schema=schema, relation=relation)

"The stored procedures (one row for each overload)."
procedures(c::Connection; database=nothing, schema=nothing, pattern=nothing) =
    fetch(c, "procedures"; database=database, schema_pattern=schema, procedure_pattern=pattern)

"The synonyms."
synonyms(c::Connection; database=nothing, schema=nothing, pattern=nothing) =
    fetch(c, "synonyms"; database=database, schema_pattern=schema, synonym_pattern=pattern)

"The sequences."
sequences(c::Connection; database=nothing, schema=nothing, pattern=nothing, system::Bool=false) =
    fetch(c, "sequences"; database=database, schema_pattern=schema, sequence_pattern=pattern,
          min_objid=_min(system))

"The plain views only (OBJTYPE VIEW): never a materialized, system or management view. The DDL export lists views with it."
plain_views(c::Connection; database=nothing, schema=nothing, pattern=nothing) =
    fetch(c, "plain_views"; database=database, schema_pattern=schema, view_pattern=pattern)

"""
The storage of each table and external table: `allocated_bytes`, `used_bytes` and `skew`.
They are `missing` for a table with no data on disk: `missing` means "no storage", never 0.
"""
table_sizes(c::Connection; database=nothing, schema=nothing, pattern=nothing, system::Bool=false) =
    fetch(c, "table_sizes"; database=database, schema_pattern=schema, table_pattern=pattern,
          min_objid=_min(system))

"The sessions. A user without the ADMIN privilege sees only its own sessions: a short list is a valid answer, not an error."
sessions(c::Connection; user=nothing, database=nothing) =
    fetch(c, "sessions"; user_pattern=user, database_pattern=database)

"The queries that run now. An empty list is a valid answer."
running_queries(c::Connection) = fetch(c, "running_queries")

"""
The recent queries, newest first. NPS keeps only the recent ones. For a user without the ADMIN
privilege, NPS gives the rows of other users with `qh_user`, `qh_database` and `qh_sql` missing;
a pattern skips them.
"""
query_history(c::Connection; user=nothing, database=nothing) =
    fetch(c, "query_history"; user_pattern=user, database_pattern=database)

"The users. Without the ADMIN privilege: only the own user."
users(c::Connection; pattern=nothing) = fetch(c, "users"; user_pattern=pattern)

"The groups that the user may see."
groups(c::Connection; pattern=nothing) = fetch(c, "groups"; group_pattern=pattern)

"The (`groupname`, `username`) pairs of the groups."
group_members(c::Connection; group=nothing, user=nothing) =
    fetch(c, "group_members"; group_pattern=group, user_pattern=user)

"The user-defined functions, one row for each signature. `system=true` also lists the built-in functions."
functions(c::Connection; database=nothing, schema=nothing, pattern=nothing, system::Bool=false) =
    fetch(c, "functions"; database=database, schema_pattern=schema, function_pattern=pattern,
          min_objid=_min(system))

"The user-defined aggregates, one row for each signature. `system=true` also lists the built-in aggregates."
aggregates(c::Connection; database=nothing, schema=nothing, pattern=nothing, system::Bool=false) =
    fetch(c, "aggregates"; database=database, schema_pattern=schema, aggregate_pattern=pattern,
          min_objid=_min(system))

"A search across the object types of a database: tables, views, sequences, synonyms, procedures and more (`objtype`)."
objects(c::Connection; database=nothing, schema=nothing, pattern=nothing, objtype=nothing, system::Bool=false) =
    fetch(c, "objects"; database=database, schema_pattern=schema, object_pattern=pattern,
          objtype_pattern=objtype, min_objid=_min(system))

"""
The options of one external table: a list with one row (`dataobject` and each option of the
USING clause). No such external table throws.
"""
external_table(c::Connection, schema::AbstractString, relation::AbstractString; database=nothing) =
    fetch(c, "external_table"; database=database, schema=schema, relation=relation)

"""
    Catalog.keys(c, schema, relation; database=nothing) -> NamedTuple

The keys of one table: `primary_key`, `unique_keys`, `foreign_keys` (to
other tables) and `referencing_keys` (of other tables to this one), one row
for each key column. The table must exist: a table that does not exist
throws, and is never "no keys".
"""
function keys(c::Connection, schema::AbstractString, relation::AbstractString; database=nothing)
    fetch(c, "table"; database=database, schema=schema, relation=relation)     # throws when there is none
    one(key) = fetch(c, key; database=database, schema=schema, relation=relation)
    (primary_key=one("primary_key"), unique_keys=one("unique_keys"),
     foreign_keys=one("foreign_keys"), referencing_keys=one("referencing_keys"))
end

# The stored name of the current database: the DATABASE column of a catalog
# row of this database (connect takes the name in any case).
function current_database(c::Connection)::String
    c.catalog_db === nothing || return c.catalog_db
    rows = fetch(c, "schemas"; min_schemaid=0)
    (isempty(rows) || !(rows[1].database isa String)) &&
        throw(catalog_error("cannot find the name of the current database"))
    c.catalog_db = rows[1].database
end

# ---- DDL rendering -------------------------------------------------------------------------

const FALSE_TEXTS = ("", "f", "false", "0", "no")
is_true(::Union{Nothing,Missing}) = false
is_true(v::Bool) = v
is_true(v::Number) = v != 0
is_true(v) = !(lowercase(strip(string(v))) in FALSE_TEXTS)
# 'if_set': a value is there. DEFAULT 0 is set although '0' is not true.
is_set(v) = !(v === nothing || v === missing) && string(v) != ""

# The test of a clause or a part: 'if' is a BOOLEAN test, 'if_set' a presence test.
function passes(spec, get_field)
    f = get(spec, "if", nothing)
    f isa String && !isempty(f) && !is_true(get_field(f)) && return false
    f = get(spec, "if_set", nothing)
    f isa String && !isempty(f) && !is_set(get_field(f)) && return false
    true
end

const DDL_PLACEHOLDER = r"\{([a-z_][a-z0-9_]*)(?::(ident|literal))?\}"

function fmt(template::AbstractString, lookup)
    replace(String(template), DDL_PLACEHOLDER => function (text)
        m = match(DDL_PLACEHOLDER, text)
        v = lookup(m.captures[1])
        m.captures[2] == "ident" && return quote_ident(_text(v))
        m.captures[2] == "literal" && return quote_literal(_text(v))
        _text(v)
    end)
end
_text(v) = (v === nothing || v === missing) ? "" : String(string(v))

_field(row::NamedTuple, name) = haskey(row, Symbol(name)) ? Some(row[Symbol(name)]) : nothing
_field(row::AbstractDict, name) = haskey(row, name) ? Some(row[name]) : nothing
_field(::Nothing, name) = nothing

# A field comes from the lists of the group, then the parts of the clause,
# then the current row, the object row and the parameters.
function lookup_for(clause, row, obj_row, params, extra)
    parts = get(clause, "parts", nothing)
    parts isa AbstractDict || (parts = Dict{String,Any}())
    function get_field(name)
        haskey(extra, name) && return extra[name]
        if haskey(parts, name)
            p = parts[name]
            return fmt(passes(p, get_field) ? p["then"] : get(p, "else", ""), get_field)
        end
        for src in (row, obj_row, params)
            v = _field(src, name)
            v === nothing || return something(v)
        end
        throw(catalog_error("DDL field '$name' is not in the row, the object row or the parameters"))
    end
    get_field
end

# A field of a source row for a clause test: a field that the row does not
# have is NULL (the reference uses dict.get).
row_get(r) = name -> (v = _field(r, name); v === nothing ? nothing : something(v))

"""
    Catalog.render_ddl(name, version, params, fetch_rows) -> Vector{String}

The DDL statements of one object from the rules of the catalog file.
`fetch_rows(key, params)` runs a catalog query and gives its rows. Each
statement ends with the statement terminator of the file.
"""
function render_ddl(name::AbstractString, version::Vector{Int}, params::AbstractDict, fetch_rows; doc=DOC)
    obj = ddl_object(name, version; doc=doc)
    term = doc["ddl"]["statement_terminator"]
    shown = join(("$k=$(repr(v))" for (k, v) in sort(collect(params); by=first)), ", ")
    rows = Dict{String,Any}()
    # The object source first, then the others by name: when the object does
    # not exist, the error is always "no such object", in every run.
    order = sort(collect(obj["sources"]); by=p -> (p.first != obj["object_source"], p.first))
    for (src, key) in order
        qrow = query_row(key, version; doc=doc)
        names = Set(p["name"] for p in qrow["params"])
        got = try
            fetch_rows(key, Dict{String,Any}(k => v for (k, v) in params if k in names))
        catch e
            e isa SmartWireError && startswith(e.msg, "catalog: ") && e.sqlstate === nothing || rethrow()
            throw(catalog_error("no $name ($shown): $(e.msg[10:end])"))
        end
        isempty(got) && get(qrow, "empty_means", nothing) == "not_found" &&
            throw(catalog_error("no $name ($shown): query '$key' found no row: no such object"))
        rows[src] = got
    end
    found = rows[obj["object_source"]]
    # Two object rows must not give the DDL of one of them.
    length(found) == 1 || throw(catalog_error("$name ($shown): $(length(found)) object rows, not 1"))
    obj_row = found[1]
    for g in something(get(obj, "guards", nothing), Any[])
        v = row_get(obj_row)(g["field"])
        bad = (haskey(g, "in") && !(v in g["in"])) || (get(g, "set", false) === true && !is_set(v))
        bad && throw(catalog_error("$name ($shown): $(g["field"]) is $(repr(v)): $(g["reason"])"))
    end
    statements = String[]
    current = 0
    for cname in obj["clause_order"]
        clause = obj["clauses"][cname]
        source = get(clause, "source", nothing)
        has_source = source isa String && !isempty(source)
        src_rows = [r for r in (has_source ? rows[source] : [obj_row]) if passes(clause, row_get(r))]
        items = String[]
        gb = get(clause, "group_by", nothing)
        if gb isa String && !isempty(gb)
            groups = Pair{Any,Vector{Any}}[]        # in the order of the first row
            for r in src_rows
                k = gb == "*" ? "*" : row_get(r)(gb)
                j = findfirst(g -> isequal(g.first, k), groups)
                j === nothing ? push!(groups, k => Any[r]) : push!(groups[j].second, r)
            end
            lists = something(get(clause, "lists", nothing), Dict{String,Any}())
            for (_, grp) in groups
                extra = Dict{String,Any}(ln => join((quote_ident(_text(row_get(r)(f))) for r in grp), ", ")
                                         for (ln, f) in lists)
                push!(items, fmt(clause["template"], lookup_for(clause, grp[1], obj_row, params, extra)))
            end
        else
            for r in src_rows
                push!(items, fmt(clause["template"], lookup_for(clause, r, obj_row, params, Dict{String,Any}())))
            end
        end
        prefix = something(get(clause, "prefix", nothing), "")
        suffix = something(get(clause, "suffix", nothing), "")
        new_statement = get(clause, "new_statement", false) === true
        local text
        if !isempty(items)
            if has_source && new_statement
                append!(statements, [prefix * t * suffix for t in items])
                current = 0
                continue
            end
            text = prefix * join(items, something(get(clause, "separator", nothing), "")) * suffix
        elseif has_source && haskey(clause, "if_empty")
            text = clause["if_empty"]
        else
            continue
        end
        if new_statement || current == 0
            push!(statements, text)
            current = length(statements)
        else
            statements[current] *= text
        end
    end
    [endswith(rstrip(s), term) ? s : rstrip(s, '\n') * term for s in statements]
end

"""
    Catalog.ddl(c, kind, schema, name; database=nothing, arguments=nothing) -> Vector{String}

The CREATE text of an object as a list of statements, each with its `;`:
`kind` is "table", "view", "procedure", "synonym" or "sequence" (the DDL
objects of the catalog file). `schema` and `name` are the names as NPS
stores them. A procedure needs `arguments` as NPS stores them, for example
"(INTEGER, CHARACTER VARYING(20))" (see `Catalog.procedures`). An object that
does not exist throws.

A table gives CREATE TABLE with the columns, types, NOT NULL, DEFAULT, the
constraints, DISTRIBUTE ON and ORGANIZE ON, then the COMMENT statements.
"""
function ddl(c::Connection, kind::AbstractString, schema::AbstractString, name::AbstractString;
             database=nothing, arguments=nothing)
    version = server_version(c)
    obj = ddl_object(kind, version)
    params = Dict{String,Any}()
    named = false
    for p in obj["params"]
        pn = p["name"]
        if pn == "database"
            # A rule that needs the database as an identifier gets the stored
            # name of the current database when the caller gives none.
            db = database
            db === nothing && get(p, "required", false) === true && (db = current_database(c))
            db === nothing || (params[pn] = db)
        elseif pn == "schema"
            params[pn] = schema
        elseif pn == "arguments"
            arguments === nothing && throw(catalog_error("the DDL of a $kind needs `arguments`, for " *
                "example \"(INTEGER, CHARACTER VARYING(20))\"; nothing was sent"))
            params[pn] = arguments
        elseif !named
            params[pn] = name          # the one parameter that names the object
            named = true
        else
            throw(catalog_error("the DDL rule of '$kind' has the parameter '$pn', which this driver does not know"))
        end
    end
    arguments !== nothing && !haskey(params, "arguments") &&
        throw(catalog_error("the DDL of a $kind takes no `arguments`; nothing was sent"))
    render_ddl(kind, version, params, (key, ps) -> fetch(c, key, ps))
end

"The object kinds that `Catalog.ddl` can render for the server of `c`."
function ddl_kinds(c::Connection)
    version = server_version(c)
    sort(unique(String[o["object"] for o in DOC["ddl"]["objects"]
                       if o["is_active"] === true && in_range(o, version)]))
end

# ---- DDL export (ddl.export of the catalog file) ------------------------------------------

# The value of a column of a listed row. The rows are NamedTuples from `fetch`;
# a dictionary works too (the tests replay recorded rows).
function row_value(r, name::AbstractString)
    v = _field(r, name)
    v === nothing && throw(catalog_error("a listed row has no column '$name'"))
    something(v)
end

# The rows of ddl.export.order for the server version, in rule_order. A kind
# in `kinds` with no row is an error: the export must not leave a kind out.
function export_rows(version::Vector{Int}, kinds; doc=DOC)
    export_ = get(doc["ddl"], "export", nothing)
    (export_ isa AbstractDict && get(export_, "order", nothing) isa Vector) ||
        throw(catalog_error("the catalog file has no ddl.export order"))
    rows = [r for r in sort(collect(export_["order"]); by=r -> r["rule_order"])
            if r["is_active"] === true && in_range(r, version)]
    kinds === nothing && return rows
    # A String is iterable in Julia too: "view" must not mean v, i, e, w.
    (kinds isa Union{AbstractVector,Tuple} && all(k -> k isa AbstractString, kinds)) ||
        throw(catalog_error("objects must be a list of DDL kinds, for example [\"table\", \"view\"]"))
    wanted = [lowercase(String(k)) for k in kinds]
    # An empty filter exports nothing: a caller error, not an empty schema.
    isempty(wanted) &&
        throw(catalog_error("objects is empty: give at least one DDL kind, or nothing for every kind"))
    missing_ = sort(collect(setdiff(Set(wanted), Set(r["object"] for r in rows))))
    isempty(missing_) ||
        throw(catalog_error("the DDL export has no active row for $(join(missing_, ", ")) on NPS $(join(version, '.'))"))
    [r for r in rows if r["object"] in wanted]
end

# The parameters of the list query of an export row or of the schema_check.
function export_list_params(version::Vector{Int}, row, args; doc=DOC)
    kinds = Dict(p["name"] => p["kind"] for p in query_row(row["list_query"], version; doc=doc)["params"])
    params = Dict{String,Any}(String(k) => v for (k, v) in something(get(row, "list_values", nothing), Dict{String,Any}()))
    for (pname, arg) in something(get(row, "list_args", nothing), Dict{String,Any}())
        v = args[arg]
        v === nothing && continue
        # The schema goes to a LIKE parameter: escape it, so that the schema
        # MY_S does not also list the objects of MYXS.
        params[pname] = kinds[pname] == "like" ? like_escape(v) : v
    end
    params
end

"""
The export algorithm of ddl.export on the rows that `fetch_rows(key, params)` gives. The same
algorithm as packaging/catalog_queries.py. Tests call it with recorded rows.
"""
function export_statements(version::Vector{Int}, schema, database, kinds, fetch_rows; doc=DOC)
    (schema isa AbstractString && !isempty(schema)) ||
        throw(catalog_error("the DDL export needs a schema name"))
    args = Dict{String,Any}("schema" => String(schema), "database" => database)
    rows = export_rows(version, kinds; doc=doc)
    check = get(doc["ddl"]["export"], "schema_check", nothing)
    check isa AbstractDict || throw(catalog_error("the catalog file has no ddl.export schema_check"))
    found = fetch_rows(check["list_query"], export_list_params(version, check, args; doc=doc))
    # The list query matches with LIKE; the check needs the exact name, so an
    # empty export never stands for a schema that is not there.
    any(r -> isequal(row_value(r, check["match_field"]), schema), found) ||
        throw(catalog_error("the DDL export found no schema $(repr(schema))" *
            (database === nothing ? "" : " in database $(repr(database))") *
            ": no such schema (NPS keeps names in upper case unless they were quoted)"))
    statements = String[]
    for row in rows
        listed = fetch_rows(row["list_query"], export_list_params(version, row, args; doc=doc))
        sf = get(row, "sort_field", nothing)
        # MergeSort is stable: equal values keep the order of the list.
        sf isa String && !isempty(sf) && (listed = sort(listed; by=r -> row_value(r, sf), alg=MergeSort))
        for item in listed
            ddl_params = Dict{String,Any}(p => row_value(item, f) for (p, f) in row["ddl_params"])
            try
                append!(statements, render_ddl(row["object"], version, ddl_params, fetch_rows; doc=doc))
            catch e
                # A refused or vanished object stops the export and names the
                # object: a skip would give a schema with a hole.
                e isa SmartWireError && startswith(e.msg, "catalog: ") && e.sqlstate === nothing || rethrow()
                shown = join(("$k=$(repr(v))" for (k, v) in sort(collect(ddl_params); by=first)), ", ")
                throw(catalog_error("DDL export of $(row["object"]) $shown: $(e.msg[10:end])"))
            end
        end
    end
    statements
end

"""
    Catalog.export_ddl(c, schema; database=nothing, objects=nothing) -> Vector{String}

The DDL of the objects of one schema, as statements in the order in which
they must run (the `ddl.export` order of the catalog file). The export holds
six kinds: sequence, table, external_table, view, procedure and synonym, in
that order. It does not export functions, aggregates, libraries or
materialized views, and a schema that holds them is not an error.

`schema` is the name as NPS stores it (upper case unless it was quoted). A
schema that does not exist, or a name in the wrong case, throws. `objects`
limits the kinds, for example `["table", "view"]` (case does not matter); a
plain string, an empty list or an unknown kind throws. A rule that refuses a
listed object, or a listed object that is gone, throws an error that names
the object: the call never returns a partial export. An existing schema with
no object of the six kinds gives an empty list.
"""
function export_ddl(c::Connection, schema::AbstractString; database=nothing, objects=nothing)
    version = server_version(c)
    export_statements(version, schema, database, objects, (key, ps) -> fetch(c, key, ps))
end

end # module Catalog
