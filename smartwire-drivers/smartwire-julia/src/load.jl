# (CATALOG-AND-LOAD.md section 7) Bulk load: load_rows and load_csv.
# This file is included inside `module SmartWire`, after catalog.jl.
#
# Both functions load through ONE external-table statement
#     INSERT INTO t (...) SELECT * FROM EXTERNAL '<file>' (...) USING (...)
# from a private temporary client file, with the driver's own client-file
# exchange ('l', REMOTESOURCE 'odbc'), so the load works on NPS 7.2 and 11.2.
#
# Every rule is DATA: src/bulk-load.json, a byte-equal copy of
# smartwire-drivers/bulk-load.json (the gate packaging/bulk_load.py compares
# the copies). The SQL text, the USING options, the type of a new column, the
# CSV reading of a value, the encoding of a column and the escaping of a value
# come from the file. The only list in this code is the map from a Julia value
# to a kind (`value_kind`). The Python driver (smartwire/load.py) is the
# reference; this port follows it and the later review rules of the contract.

const LOAD_FILE = joinpath(@__DIR__, "bulk-load.json")
include_dependency(LOAD_FILE)
# The `version` of the file layout that this reader knows.
const LOAD_FILE_VERSION = 1

load_rules_error(msg::AbstractString) = SmartWireError("bulk-load.json: " * msg)

# ---- the file ------------------------------------------------------------------------

# Full match: '$' must not match before a final newline, '.' matches every
# character (text_rules_about). Only the start is anchored for a type pattern.
full_regex(pat::AbstractString, icase::Bool=false) = Regex("^(?:" * pat * ")\\z", icase ? "si" : "s")
start_regex(pat::AbstractString) = Regex("^(?:" * pat * ")", "s")

str_of(d, k) = (v = get(d, k, nothing); v isa AbstractString ? String(v) : nothing)
one_ascii(x) = x isa AbstractString && length(x) == 1 && isascii(x)

"""
    SmartWire.parse_load_document(json_text) -> Dict

(Contract 7.3) The rules of the bulk load, checked. RULE KEYS (review of jdbc
#1117): every key and value of csv_rules and escape_rules, every encoding,
float form and text kind is one that this reader implements; any other is an
error here, never a silent hard-coded behaviour. Each pattern is compiled
once (the keys `_re`, `_text_re`, `_type_re` that this reader adds).
"""
function parse_load_document(src::AbstractString)
    b = Vector{UInt8}(src)
    doc, i = json_value(b, 1)
    json_ws(b, i) > length(b) || throw(load_rules_error("text after the JSON value"))
    doc isa AbstractDict || throw(load_rules_error("the file is not a JSON object"))
    get(doc, "version", nothing) == LOAD_FILE_VERSION ||
        throw(load_rules_error("file version $(repr(get(doc, "version", nothing))) is not supported " *
                               "(this driver reads version $LOAD_FILE_VERSION)"))
    for k in ("statements", "using_options", "value_kinds", "kind_merge", "type_rules", "text_rules",
              "column_encodings", "float_text_rules", "value_refusals", "target_relation_types")
        get(doc, k, nothing) isa Vector || throw(load_rules_error("'$k' must be a list"))
    end
    for k in ("escape_rules", "csv_rules")
        get(doc, k, nothing) isa AbstractDict || throw(load_rules_error("'$k' must be an object"))
    end
    get(doc, "null_kind", nothing) isa AbstractString || throw(load_rules_error("'null_kind' must be a kind"))
    bad(what) = load_rules_error("$what; this driver does not implement it")
    # RULE KEYS AND is_active (review of node #1114): the strict check reads
    # only the active rows. A switched-off row may name a value that this
    # driver does not implement yet; the load never reads such a row.
    inactive(r) = r isa AbstractDict && get(r, "is_active", true) === false
    kinds = Set(str_of(r, "kind") for r in doc["value_kinds"])
    doc["null_kind"] in kinds || throw(bad("null_kind is $(repr(doc["null_kind"])), not a value kind"))

    csv = doc["csv_rules"]
    for k in keys(csv)
        k in ("encoding", "strip_bom", "unquoted_empty", "quoted_empty", "record_ends",
              "skip_empty_lines", "conflict_kind", "about") || throw(bad("csv_rules has the key '$k'"))
    end
    str_of(csv, "encoding") == "utf-8" || throw(bad("csv_rules.encoding is $(repr(get(csv, "encoding", nothing))) (only utf-8 is known)"))
    str_of(csv, "unquoted_empty") == "null" || throw(bad("csv_rules.unquoted_empty is not null"))
    str_of(csv, "quoted_empty") == "empty_string" || throw(bad("csv_rules.quoted_empty is not empty_string"))
    get(csv, "strip_bom", nothing) isa Bool || throw(bad("csv_rules.strip_bom is not true or false"))
    get(csv, "skip_empty_lines", nothing) isa Bool || throw(bad("csv_rules.skip_empty_lines is not true or false"))
    ends = get(csv, "record_ends", nothing)
    (ends isa Vector && Set(ends) == Set(["\r\n", "\n", "\r"]) && length(ends) == 3) ||
        throw(bad("csv_rules.record_ends is not [CR LF, LF, CR] (the only record ends that the reader knows)"))
    str_of(csv, "conflict_kind") in kinds || throw(bad("csv_rules.conflict_kind is not a value kind"))

    esc = doc["escape_rules"]
    for k in keys(esc)
        k in ("delimiter", "escape", "null_marker", "record_end", "escaped_characters",
              "refused_characters", "about", "proof") || throw(bad("escape_rules has the key '$k'"))
    end
    for k in ("delimiter", "escape", "null_marker", "record_end")
        t = str_of(esc, k)
        (t !== nothing && !isempty(t) && isascii(t)) || throw(bad("escape_rules.$k is not an ASCII text"))
    end
    length(esc["escape"]) == 1 || throw(bad("escape_rules.escape is not one character"))
    # The writer escapes the encoded bytes: an escaped or refused character
    # must be one ASCII character, the same byte in LATIN9, UTF-8 and ASCII.
    for k in ("escaped_characters", "refused_characters")
        v = get(esc, k, nothing)
        (v isa Vector && all(one_ascii, v)) || throw(bad("escape_rules.$k is not a list of single ASCII characters"))
    end

    for r in doc["column_encodings"]
        inactive(r) && continue
        str_of(r, "encoding") in ("latin9", "utf-8", "ascii", "binary") ||
            throw(bad("column_encodings has the encoding $(repr(get(r, "encoding", nothing))) (known: latin9, utf-8, ascii, binary)"))
        r["_type_re"] = start_regex(r["format_type_pattern"])
    end
    for r in doc["float_text_rules"]
        inactive(r) && continue
        str_of(r, "form") in ("positional", "shortest") ||
            throw(bad("float_text_rules has the form $(repr(get(r, "form", nothing))) (known: positional, shortest)"))
        r["_type_re"] = start_regex(r["format_type_pattern"])
    end
    for r in doc["text_rules"]
        inactive(r) && continue
        haskey(TEXT_CHECKS, something(str_of(r, "kind"), "")) ||
            throw(bad("text_rules has the kind $(repr(get(r, "kind", nothing))), which cannot come from CSV text"))
        r["_re"] = full_regex(r["pattern"])
    end
    for r in doc["value_refusals"]
        inactive(r) && continue
        get(r, "ignore_case", nothing) isa Bool || throw(bad("value_refusals.ignore_case is not true or false"))
        r["_type_re"] = start_regex(r["format_type_pattern"])
        r["_text_re"] = full_regex(r["text_pattern"], r["ignore_case"])
    end
    for r in doc["type_rules"]
        inactive(r) && continue
        str_of(r, "kind") in kinds || throw(bad("type_rules has the kind $(repr(get(r, "kind", nothing)))"))
        for lim in r["limits"]
            (lim isa AbstractDict && str_of(lim, "stat") in STAT_NAMES &&
             all(k -> k in ("stat", "min", "max"), keys(lim))) ||
                throw(bad("type_rules has the limit $(repr(lim))"))
        end
        for m in eachmatch(r"\{([a-z_]+)\}", r["template"])
            m.captures[1] in ("precision", "scale", "max_chars", "max_bytes") ||
                throw(bad("type_rules has the template placeholder {$(m.captures[1])}"))
        end
    end
    for r in doc["kind_merge"]
        inactive(r) && continue
        (r["kinds"] isa Vector && length(r["kinds"]) == 2 && all(in(kinds), r["kinds"]) && r["result"] in kinds) ||
            throw(bad("kind_merge has the row $(repr(get(r, "kinds", nothing)))"))
    end
    for r in doc["using_options"]
        inactive(r) && continue
        for m in eachmatch(r"\{([a-z_]+)\}", String(r["value"]))
            m.captures[1] in ("maxerrors", "logdir") || throw(bad("using_options has the placeholder {$(m.captures[1])}"))
        end
    end
    doc
end

const STAT_NAMES = ("min_value", "max_value", "precision", "scale", "max_chars", "max_bytes")

# CSV: after a text_rules pattern matches, the value must also convert to its
# kind; otherwise the next rule is tried ("2024-13-45" is text).
valid_ymd(y, m, d) = y >= 1 && 1 <= m <= 12 && 1 <= d <= Dates.daysinmonth(y, m)
function valid_hms(t::AbstractString)
    m = match(r"^([0-9]{2}):([0-9]{2}):([0-9]{2})(?:\.([0-9]+))?$", t)
    m === nothing && return false
    parse(Int, m[1]) <= 23 && parse(Int, m[2]) <= 59 && parse(Int, m[3]) <= 59 &&
        (m[4] === nothing || length(m[4]) <= 6)
end
function valid_date(t::AbstractString)
    m = match(r"^([0-9]{4})-([0-9]{2})-([0-9]{2})$", t)
    m !== nothing && valid_ymd(parse(Int, m[1]), parse(Int, m[2]), parse(Int, m[3]))
end
const TEXT_CHECKS = Dict{String,Function}(
    "integer" => t -> tryparse(BigInt, t) !== nothing,
    "decimal" => t -> occursin(r"^[+-]?[0-9]+(\.[0-9]+)?$", t),
    "float" => t -> tryparse(Float64, t) !== nothing,
    "boolean" => t -> t == "1" || t == "0",
    "date" => valid_date,
    "timestamp" => t -> (p = split(t, ' '); length(p) == 2 && valid_date(p[1]) && valid_hms(p[2])),
    "time" => valid_hms,
    "text" => t -> true)

"The parsed shipped bulk-load.json. A test may put another document in (`LOAD_DOC[] = ...`)."
const LOAD_DOC = Ref{Dict{String,Any}}(parse_load_document(read(LOAD_FILE, String)))

# The active rows in the version range, in rule_order.
load_active(rows, version) =
    [r for r in sort(collect(rows); by=r -> r["rule_order"]) if r["is_active"] === true && Catalog.in_range(r, version)]

function load_statement(doc, key, version, values::AbstractDict)
    for row in load_active(doc["statements"], version)
        row["key"] == key || continue
        return replace(String(row["sql"]), r"\{([a-z_]+)\}" => function (m)
            k = m[2:end-1]
            haskey(values, k) || throw(load_rules_error("statement '$key': unknown placeholder {$k}"))
            values[k]
        end)
    end
    throw(load_rules_error("no active statement '$key' for NPS $(join(version, '.'))"))
end

function first_type_match(rows, version, t::AbstractString, what)
    for r in load_active(rows, version)
        occursin(r["_type_re"], t) && return r
    end
    throw(load_rules_error("no active $what row for the column type $t"))
end

# ---- results and errors ------------------------------------------------------------------

"""
    SmartWire.LoadResult

The result of `load_rows` and `load_csv`: `table` is "SCHEMA"."TABLE", `sent`
the rows written to the load file, `inserted` the count of the INSERT command
tag (never the rows sent), `rejected = sent - inserted`, `created` is true
when the load created the table, `bad_rows` the rows that the server logged
as bad (`SmartWire.BadRow`).
"""
struct LoadResult
    table::String
    sent::Int
    inserted::Int
    rejected::Int
    created::Bool
    bad_rows::Vector{BadRow}
end
Base.show(io::IO, r::LoadResult) = print(io, "LoadResult(", r.table, ", sent=", r.sent, ", inserted=",
                                         r.inserted, ", rejected=", r.rejected, ", created=", r.created, ")")

# A value that cannot load (the Python ValueError): the load names the row and
# the column. The text never holds the value (EXCEPTION PRIVACY).
struct LoadValueError <: Exception
    msg::String
end

# The SQLSTATE of a data error of the load: the bad-rows error and a value
# that the client refuses before the send.
const LOAD_DATA_STATE = "22000"

row_error(label, where_, col, msg) =
    SmartWireError("$label: $where_, column $col: $msg", Result[], LOAD_DATA_STATE, nothing)

# The first 10 bad rows as text. LOG PRIVACY and EXCEPTION PRIVACY (SERVER
# REASON CLASS v2, security review of the B2 port): a WARNING, an INFO line
# and an error message carry NO part of the server's reject reason, because
# the reason can hold the field value, quoted or not, letters only or not.
# They name the row, the CSV line, the column of the driver's own column list
# and the fixed text "refused by the server". The full reason and the
# server's column declaration stay in BadRow and go only to DEBUG
# (reasons=true).
const REFUSED_TEXT = "refused by the server"
function describe_bad(bad::Vector{BadRow}; reasons::Bool=false)
    parts = String[]
    for b in bad[1:min(end, 10)]
        push!(parts, "row $(b.row)" * (b.line === nothing ? "" : " line $(b.line)") * " (column $(b.column)): " *
                     (reasons ? "[$(b.type)] $(b.reason)" : REFUSED_TEXT))
    end
    join(parts, "; ") * (length(bad) > 10 ? "; and $(length(bad) - 10) more" : "")
end

# ---- names ---------------------------------------------------------------------------------

# (Contract 7.2 rule 5) The load refuses, BEFORE the fold and before any
# statement, as a programming error: an empty quoted name (""), a plain name
# with a double quote inside (a"b, abc"), a quoted name that is not complete
# (a lone quote), and (DOTTED NAME, review of rust #1118) a plain name with
# '.': SQL reads sales.orders as two names, but the load quotes it as ONE
# name. The catalog fold (Catalog.fold_name) is the only name parser; this
# check only refuses. Blanks around a name are not part of it (NAME TRIM).
function check_load_name(label, what, name; pos::Union{Int,Nothing}=nothing)
    name isa Symbol && (name = String(name))
    # A CSV header name is file content: a message names its position only.
    shown = pos === nothing ? "$what $(repr(name))" : "$what in column $pos"
    (name isa AbstractString && !isempty(name) && !occursin('\0', name)) ||
        throw(ArgumentError("$label: $what must be a non-empty name with no NUL character" *
                            (pos === nothing ? " (got $(repr(name)))" : " (column $pos)")))
    t = Catalog.trim_name(name)
    isempty(t) && throw(ArgumentError("$label: $shown must be a name, not only blanks"))
    if startswith(t, '"')
        inner = length(t) >= 2 && endswith(t, '"') ? chop(t; head=1, tail=1) : nothing
        (inner === nothing || occursin('"', replace(inner, "\"\"" => ""))) &&
            throw(ArgumentError("$label: $shown: a quoted name must start and end with a " *
                                "double quote, with \"\" for a double quote inside"))
        isempty(inner) && throw(ArgumentError("$label: $shown: a quoted name must not be empty"))
    elseif occursin('"', t)
        throw(ArgumentError("$label: $shown: a plain name must not hold a double quote; write " *
                            "the name in double quotes, with \"\" for a double quote inside"))
    elseif occursin('.', t)
        throw(ArgumentError("$label: $shown: a plain name must not hold '.'; write the name " *
                            "in double quotes if '.' is part of it" *
                            (what == "table" ? ", or pass the schema in schema=" : "")))
    end
    String(name)
end

# A column type that a caller gives goes into the SQL text: words, and an
# optional (n) or (n,m). Nothing else.
const SQL_TYPE_RE = r"^[A-Za-z][A-Za-z0-9_]*(?: [A-Za-z][A-Za-z0-9_]*)*(?:\(\s*[0-9]+\s*(?:,\s*[0-9]+\s*)?\))?$"

# `columns`: nothing, or [(name, TYPE or nothing)] from names, name => type
# pairs and (name, type) tuples.
function parse_columns(label, columns)
    columns === nothing && return nothing
    (columns isa AbstractString || columns isa Symbol || !applicable(iterate, columns)) &&
        throw(ArgumentError("$label: columns must be a list of names or name => type pairs"))
    out = Tuple{String,Union{String,Nothing}}[]
    for item in columns
        name, typ = if item isa Union{AbstractString,Symbol}
            (item, nothing)
        elseif item isa Pair || (item isa Tuple && length(item) == 2)
            (first(item), last(item))
        else
            throw(ArgumentError("$label: columns: $(repr(item)) is not a name or a name => type pair"))
        end
        name = check_load_name(label, "a column name", name)
        if typ !== nothing
            typ isa AbstractString || throw(ArgumentError("$label: columns: the type of $name must be text"))
            typ = join(split(typ), " ")
            occursin(SQL_TYPE_RE, typ) || throw(ArgumentError("$label: columns: $(repr(typ)) is not a column " *
                "type such as INTEGER, NUMERIC(12,2) or NVARCHAR(40)"))
            typ = uppercase(typ)
        end
        push!(out, (name, typ))
    end
    isempty(out) && throw(ArgumentError("$label: columns must not be empty"))
    out
end

# ---- value kinds (bulk-load.json value_kinds): the only list of types in this code --------

"""
    SmartWire.value_kind(v) -> String or nothing

The kind of a Julia value for the bulk load (`nothing` for `nothing` and
`missing`, which load as NULL). Any other type throws.
"""
value_kind(::Nothing) = nothing
value_kind(::Missing) = nothing
value_kind(::Bool) = "boolean"
value_kind(::Integer) = "integer"
value_kind(::Decimal) = "decimal"
value_kind(::Union{Float16,Float32,Float64}) = "float"
value_kind(::Dates.DateTime) = "timestamp"
value_kind(::Dates.Date) = "date"
value_kind(::Dates.Time) = "time"
value_kind(::AbstractString) = "text"
value_kind(::AbstractVector{UInt8}) = "bytes"
value_kind(v) = throw(LoadValueError("a $(typeof(v)) value cannot load; give an Integer, a Float64, " *
    "a SmartWire.Decimal, a Bool, a Date, a DateTime, a Time, a String, a Vector{UInt8}, or nothing"))

# The positional text of a finite Float64 from its shortest round-trip
# digits (1.0e-7 gives 0.0000001): the external-table reader refuses an
# exponent in a NUMERIC column (#842).
function positional_text(f::Float64)
    s = string(abs(f))
    mant, ex = occursin('e', s) ? (split(s, 'e')[1], parse(Int, split(s, 'e')[2])) : (s, 0)
    ip, fp = occursin('.', mant) ? split(mant, '.') : (mant, "")
    digits = ip * fp
    point = length(ip) + ex
    whole, frac = if point <= 0
        ("0", "0"^(-point) * digits)
    elseif point >= length(digits)
        (digits * "0"^(point - length(digits)), "")
    else
        (digits[1:point], digits[point+1:end])
    end
    whole = lstrip(whole, '0'); isempty(whole) && (whole = "0")
    frac = rstrip(frac, '0')
    (f < 0 ? "-" : "") * whole * (isempty(frac) ? "" : "." * frac)
end

function float_text(f::Float64, form::String)
    if form == "positional"
        isfinite(f) || throw(LoadValueError("NaN or infinity cannot load into a NUMERIC column"))
        return positional_text(f)
    end
    isnan(f) && return "nan"
    isinf(f) && return f > 0 ? "inf" : "-inf"
    string(f)                              # the shortest text that reads back as f
end

frac6(us::Integer) = us == 0 ? "" : "." * lpad(us, 6, '0')

# The text form of a value (bulk-load.json value_kinds), or the bytes for the
# kind bytes. LoadValueError says why the value cannot load.
function value_text(v, kind::String, float_form::String)
    kind == "boolean" && return v ? "1" : "0"
    kind == "integer" && return string(v)
    kind == "decimal" && return string(v)
    kind == "float" && return float_text(Float64(v), float_form)
    if kind == "timestamp"
        Dates.year(v) >= 1 || throw(LoadValueError("a DateTime before year 1 cannot load"))
        return Dates.format(v, "yyyy-mm-dd HH:MM:SS") * frac6(Dates.millisecond(v) * 1000)
    elseif kind == "date"
        Dates.year(v) >= 1 || throw(LoadValueError("a Date before year 1 cannot load"))
        return Dates.format(v, "yyyy-mm-dd")
    elseif kind == "time"
        Dates.nanosecond(v) == 0 || throw(LoadValueError("a Time with nanoseconds cannot load: NPS keeps microseconds"))
        return Dates.format(v, "HH:MM:SS") * frac6(Dates.millisecond(v) * 1000 + Dates.microsecond(v))
    elseif kind == "bytes"
        return Vector{UInt8}(v)
    end
    String(v)
end

# ---- columns -------------------------------------------------------------------------------

mutable struct LoadCol
    name::String                       # as NPS stores it
    key::String                        # the name the caller gave (a mapping key)
    sql_type::Union{String,Nothing}
    kinds::Set{String}
    min_value::Union{Integer,Nothing}
    max_value::Union{Integer,Nothing}
    int_digits::Int
    scale::Int
    max_chars::Int
    max_bytes::Int
    encoding::String
    float_form::String
    refusals::Vector{Tuple{Regex,String}}
end
LoadCol(name, sql_type) = LoadCol(name, name, sql_type, Set{String}(), nothing, nothing, 0, 0, 0, 0,
                                  "", "", Tuple{Regex,String}[])

# Collect the kind and the statistics of one value (pass 1). For load_csv,
# csv_text is the CSV text: a conflict of kinds makes the column text, so the
# length of every value counts.
function observe!(col::LoadCol, kind::String, value, csv_text=nothing)
    push!(col.kinds, kind)
    csv_text === nothing || (col.max_chars = max(col.max_chars, length(csv_text)))
    if kind == "integer"
        v = value
        if value isa AbstractString
            v = tryparse(Int, value)
            v === nothing && (v = parse(BigInt, value))
        end
        col.min_value = col.min_value === nothing ? v : min(col.min_value, v)
        col.max_value = col.max_value === nothing ? v : max(col.max_value, v)
        col.int_digits = max(col.int_digits, ndigits(v))      # the sign does not count
    elseif kind == "decimal"
        whole, frac = if value isa Decimal
            (div(abs(value.value), Int128(10)^value.scale), value.scale)
        else
            t = lstrip(value, ['+', '-'])
            p = split(t, '.')
            (lstrip(p[1], '0'), length(p) == 2 ? length(p[2]) : 0)
        end
        nd = whole isa Integer ? (whole == 0 ? 0 : ndigits(whole)) : length(whole)
        col.int_digits = max(col.int_digits, nd)
        col.scale = max(col.scale, frac)
    elseif kind == "text"
        col.max_chars = max(col.max_chars, length(value))
    elseif kind == "bytes"
        col.max_bytes = max(col.max_bytes, length(value))
    end
    nothing
end

col_stats(col::LoadCol) = Dict{String,Any}(
    "min_value" => col.min_value, "max_value" => col.max_value,
    "precision" => max(1, col.int_digits + col.scale), "scale" => col.scale,
    "max_chars" => max(1, col.max_chars), "max_bytes" => max(1, col.max_bytes))

# The write rules of the column type (column_encodings, float_text_rules,
# value_refusals).
function bind_rules!(col::LoadCol, doc, version)
    t = uppercase(col.sql_type)
    col.encoding = first_type_match(doc["column_encodings"], version, t, "column_encodings")["encoding"]
    col.float_form = first_type_match(doc["float_text_rules"], version, t, "float_text_rules")["form"]
    col.refusals = [(r["_text_re"], String(r["reason"])) for r in load_active(doc["value_refusals"], version)
                    if occursin(r["_type_re"], t)]
    nothing
end

# The kind of a new column from the kinds of its values (kind_merge). No row:
# load_rows (conflict_kind nothing) throws, load_csv takes conflict_kind.
function merge_kind(doc, version, col::LoadCol, conflict_kind, label)
    kinds = sort(collect(col.kinds))
    isempty(kinds) && return String(doc["null_kind"])
    kind = kinds[1]
    for other in kinds[2:end]
        merged = nothing
        for r in load_active(doc["kind_merge"], version)
            Set(r["kinds"]) == Set([kind, other]) && (merged = String(r["result"]); break)
        end
        if merged === nothing
            conflict_kind === nothing && throw(ArgumentError("$label: column $(col.name) holds $kind and " *
                "$other values; give its type in columns"))
            return String(conflict_kind)
        end
        kind = merged
    end
    kind
end

# The SQL type of a new column: the first active type rule of the kind whose
# limits all hold for the statistics of EVERY value.
function type_for(doc, version, col::LoadCol, kind, label)
    stats = col_stats(col)
    for r in load_active(doc["type_rules"], version)
        r["kind"] == kind || continue
        ok = all(r["limits"]) do lim
            v = stats[lim["stat"]]
            v !== nothing && (!haskey(lim, "min") || v >= lim["min"]) && (!haskey(lim, "max") || v <= lim["max"])
        end
        ok && return replace(String(r["template"]), r"\{([a-z_]+)\}" => m -> string(stats[m[2:end-1]]))
    end
    # TYPE-RULE MESSAGE (review of node #1114): min_value and max_value are
    # field values, so the message names only the size statistics.
    sizes = [k for k in ("precision", "scale", "max_chars", "max_bytes") if stats[k] !== nothing]
    throw(load_rules_error("$label: no type rule fits the $kind values of column $(col.name) (" *
        join(("$k=$(stats[k])" for k in sizes), ", ") * "); give its type in columns"))
end

# ---- the writer (escape_rules) -------------------------------------------------------------

struct LoadWriter
    null::Vector{UInt8}
    delim::Vector{UInt8}
    record_end::Vector{UInt8}
    escape::UInt8
    escaped::Vector{Bool}          # by byte value + 1
    refused::Vector{Char}
end
function LoadWriter(rules)
    escaped = fill(false, 256)
    for ch in rules["escaped_characters"]
        escaped[Int(codeunit(ch, 1)) + 1] = true
    end
    LoadWriter(Vector{UInt8}(rules["null_marker"]), Vector{UInt8}(rules["delimiter"]),
               Vector{UInt8}(rules["record_end"]), codeunit(rules["escape"], 1), escaped,
               [ch[1] for ch in rules["refused_characters"]])
end

# LATIN9 (ISO 8859-15) is Latin-1 with 8 positions changed.
const LATIN9_EXTRA = Dict{Char,UInt8}('€' => 0xa4, 'Š' => 0xa6, 'š' => 0xa8, 'Ž' => 0xb4,
                                      'ž' => 0xb8, 'Œ' => 0xbc, 'œ' => 0xbd, 'Ÿ' => 0xbe)
const LATIN9_GONE = (0xa4, 0xa6, 0xa8, 0xb4, 0xb8, 0xbc, 0xbd, 0xbe)

# EXCEPTION PRIVACY: a character is named by its code point and position.
cannot_hold(enc, ch, i) = LoadValueError("$enc cannot hold the character U+$(uppercase(string(UInt32(ch); base=16, pad=4))) " *
                                          "at character $i of the value")

# Escape `bytes` into `out`: the escape byte before each escaped byte. The
# escaped characters are ASCII (checked at parse), so the bytes of an encoded
# multi-byte character never match.
function write_escaped!(out::IO, w::LoadWriter, bytes::AbstractVector{UInt8})
    for b in bytes
        w.escaped[Int(b) + 1] && write(out, w.escape)
        write(out, b)
    end
end

# Write one field: value is nothing (NULL), a String or bytes.
function write_field!(out::IO, w::LoadWriter, col::LoadCol, value)
    value === nothing && return write(out, w.null)
    if col.encoding == "binary"
        value isa AbstractVector{UInt8} || throw(LoadValueError("the column type $(col.sql_type) takes bytes, not text"))
        for ch in w.refused
            UInt8(ch) in value && throw(LoadValueError("the byte 0x$(string(UInt8(ch); base=16, pad=2)) cannot load (the server refuses it)"))
        end
        return write_escaped!(out, w, value)
    end
    value isa AbstractVector{UInt8} && throw(LoadValueError("bytes cannot load into the column type $(col.sql_type)"))
    s = String(value)
    isvalid(s) || throw(LoadValueError("the text is not valid UTF-8"))
    for ch in w.refused
        ch in s && throw(LoadValueError("the character U+$(uppercase(string(UInt32(ch); base=16, pad=4))) cannot load (the server refuses it)"))
    end
    for (re, reason) in col.refusals
        occursin(re, s) && throw(LoadValueError("the value cannot load into $(col.sql_type): $reason"))
    end
    if col.encoding == "utf-8"
        return write_escaped!(out, w, codeunits(s))
    end
    latin9 = col.encoding == "latin9"
    i = 0
    for ch in s
        i += 1
        u = UInt32(ch)
        b = if u < 0x80
            UInt8(u)
        elseif !latin9
            throw(cannot_hold("ASCII", ch, i))
        elseif u <= 0xff && !(u in LATIN9_GONE)
            UInt8(u)
        else
            get(LATIN9_EXTRA, ch, nothing)
        end
        b === nothing && throw(cannot_hold("LATIN9", ch, i))
        w.escaped[Int(b) + 1] && write(out, w.escape)
        write(out, b)
    end
end

# ---- the CSV reader (csv_rules) --------------------------------------------------------------

# SPARSE CSV LINE MAP (review of jdbc #1117): the CSV line of each sent
# record, for the bad rows. One entry per record would cost 8 bytes a row.
# The map keeps only the records where the step from record to line changes
# (after a skipped empty line or a quoted line break); every other record is
# its last entry plus the record distance.
mutable struct CsvLineMap
    records::Vector{Int}
    lines::Vector{Int}
    count::Int
end
CsvLineMap() = CsvLineMap(Int[], Int[], 0)
function add_line!(m::CsvLineMap, line::Int)
    m.count += 1
    !isempty(m.records) && m.lines[end] + (m.count - m.records[end]) == line && return
    push!(m.records, m.count); push!(m.lines, line)
    nothing
end
function line_of(m::CsvLineMap, record::Integer)
    (1 <= record <= m.count && !isempty(m.records)) || return nothing
    k = searchsortedlast(m.records, record)
    m.lines[k] + (record - m.records[k])
end

# A byte reader over the file in blocks of 1 MiB.
mutable struct ByteIn
    io::IO
    buf::Vector{UInt8}
    pos::Int
    len::Int
end
ByteIn(io) = ByteIn(io, Vector{UInt8}(undef, 1 << 20), 1, 0)
function next_byte!(r::ByteIn)::Int
    if r.pos > r.len
        r.len = readbytes!(r.io, r.buf, length(r.buf))
        r.pos = 1
        r.len == 0 && return -1
    end
    b = r.buf[r.pos]
    r.pos += 1
    Int(b)
end
function peek_byte(r::ByteIn)::Int
    b = next_byte!(r)
    b >= 0 && (r.pos -= 1)
    b
end

"""
Calls `f(line, fields)` for each record of a CSV file (csv_rules): `line` is
the line where the record starts, a field is `nothing` for an unquoted empty
field and "" for a quoted empty field. A field that starts with the quote
character is quoted: a doubled quote in it is one quote, and it may hold the
delimiter and record ends. After the closing quote only the delimiter or a
record end may follow. CR LF, LF and CR end a record; an empty line is
skipped. The file is UTF-8 (a BOM is removed); a byte that is not UTF-8 is an
error that names the line.
"""
function csv_foreach(f, label, path::AbstractString, delim::Char, quote_ch, rules)
    io = try
        open(path, "r")
    catch e
        throw(SmartWireError("$label: cannot open the CSV file $(repr(path)): $(sprint(showerror, e))"))
    end
    try
        csv_records(f, label, ByteIn(io), delim, quote_ch, rules)
    finally
        Base.close(io)
    end
end

csv_not_utf8(label, line) =
    SmartWireError("$label: line $line of the CSV file is not UTF-8", Result[], LOAD_DATA_STATE, nothing)

# The field in buf ends: push it (an unquoted empty field is NULL).
function csv_end_field!(fields, buf::Vector{UInt8}, was_quoted::Bool, label, line)
    v = String(copy(buf))
    isvalid(v) || throw(csv_not_utf8(label, line))
    push!(fields, (isempty(buf) && !was_quoted) ? nothing : v)
    empty!(buf)
    nothing
end

function csv_records(f, label, r::ByteIn, delim::Char, quote_ch::Union{Char,Nothing}, rules)
    START, UNQUOTED, QUOTED, AFTER = 0, 1, 2, 3
    skip_empty = rules["skip_empty_lines"] === true
    strip_bom = rules["strip_bom"] === true
    fields = Union{String,Nothing}[]
    buf = UInt8[]
    chb = UInt8[]
    state = START
    was_quoted = false
    line = 1
    rec_line = 1
    first_char = true
    while true
        b = next_byte!(r)
        b < 0 && break
        # One whole character: its bytes go to chb.
        empty!(chb); push!(chb, UInt8(b))
        local ch::Char
        if b >= 0x80
            (b < 0xc0 || b > 0xf7) && throw(csv_not_utf8(label, line))
            n = b >= 0xf0 ? 3 : b >= 0xe0 ? 2 : 1
            for _ in 1:n
                cb = next_byte!(r)
                (0x80 <= cb <= 0xbf) || throw(csv_not_utf8(label, line))
                push!(chb, UInt8(cb))
            end
            t = String(copy(chb))
            isvalid(t) || throw(csv_not_utf8(label, line))
            ch = t[1]
        else
            ch = Char(b)
        end
        if first_char
            first_char = false
            strip_bom && ch == '\ufeff' && continue
        end
        if state == START && isempty(fields) && (ch == '\n' || ch == '\r')
            # An empty line: no characters before the record end.
            ch == '\r' && peek_byte(r) == 0x0a && next_byte!(r)
            if skip_empty
                line += 1
                rec_line = line
                continue
            end
        end
        if state == QUOTED
            if ch == quote_ch
                state = AFTER
            else
                append!(buf, chb)
                (ch == '\n' || (ch == '\r' && peek_byte(r) != 0x0a)) && (line += 1)
            end
            continue
        end
        if state == AFTER && ch == quote_ch
            append!(buf, chb)               # "" inside a quoted field
            state = QUOTED
            continue
        end
        if ch == delim || ch == '\n' || ch == '\r'
            csv_end_field!(fields, buf, was_quoted, label, line)
            was_quoted = false
            state = START
            if ch != delim
                ch == '\r' && peek_byte(r) == 0x0a && next_byte!(r)
                f(rec_line, fields)
                fields = Union{String,Nothing}[]
                line += 1
                rec_line = line
            end
            continue
        end
        state == AFTER && throw(ArgumentError("$label: line $line: the character " *
            "U+$(uppercase(string(UInt32(ch); base=16, pad=4))) follows a closing quote"))
        if state == START && quote_ch !== nothing && ch == quote_ch
            state = QUOTED
            was_quoted = true
            continue
        end
        state = UNQUOTED
        append!(buf, chb)
    end
    state == QUOTED && throw(ArgumentError("$label: the quoted field that starts on line $rec_line has no closing quote"))
    if !isempty(buf) || !isempty(fields) || was_quoted
        csv_end_field!(fields, buf, was_quoted, label, line)
        f(rec_line, fields)
    end
    nothing
end

# A CSV text value of a new column as a kind: the first active text rule whose
# pattern matches the whole value and whose kind converts it.
function text_kind(rules, text::String)
    for (re, kind) in rules
        occursin(re, text) && TEXT_CHECKS[kind](text) && return kind
    end
    throw(load_rules_error("text_rules: no rule reads a value of $(length(text)) characters"))
end

# ---- the load --------------------------------------------------------------------------------

const LOAD_CREATE_VALUES = ("if_missing", "never")

function check_common(label, table, schema, create, max_errors)
    check_load_name(label, "table", table)
    schema === nothing || check_load_name(label, "schema", schema)
    create isa Union{AbstractString,Symbol} && string(create) in LOAD_CREATE_VALUES ||
        throw(ArgumentError("$label: create must be one of $(join(LOAD_CREATE_VALUES, ", ")) (got $(repr(create)))"))
    (max_errors isa Integer && !(max_errors isa Bool) && max_errors >= 0) ||
        throw(ArgumentError("$label: max_errors must be an integer of 0 or more (got $(repr(max_errors)))"))
    string(create)
end

# The end of an error message that tells where the rows of a failed load
# are. Under autocommit the load's own transaction rolled back; in the
# caller's transaction the INSERT already ran there (review of PR #1110, N4).
kept(own_tx::Bool) = own_tx ? "; the load is rolled back" :
    "; the INSERT ran in your open transaction: send ROLLBACK"

# The bad rows that the server logged in the .nzlog file(s) of the load
# ("Found bad records"): row is the 1-based record of the file.
const BAD_LINE_RE = r"^\s*\d+:\s+(\d+)\(\d+\)\s+\[(\d+),\s*([^\]]*)\]\s*(.*)$"
function read_bad_rows(work::String, cols::Vector{LoadCol}, line_map)
    bad = BadRow[]
    names = try sort(readdir(work)) catch; String[] end
    for name in names
        (endswith(name, ".nzlog") || occursin(".nzlog.", name)) || continue
        text = try
            read(joinpath(work, name), String)
        catch e
            @warn "smartwire: the server's log file $name of the load could not be read: $(sprint(showerror, e))"
            continue
        end
        isvalid(text) || (text = String(map(ch -> isvalid(ch) ? ch : '\ufffd', collect(text))))
        for ln in eachsplit(text, r"\r\n|\n|\r")
            m = match(BAD_LINE_RE, ln)
            m === nothing && continue
            row = parse(Int, m[1]); colno = parse(Int, m[2])
            column = 0 < colno <= length(cols) ? cols[colno].name : string(colno)
            push!(bad, BadRow(row, line_map === nothing ? nothing : line_of(line_map, row), column,
                              String(strip(m[3])), String(strip(m[4]))))
        end
    end
    bad
end

# A table that the load created in the caller's transaction must not stay
# after a failed load.
function drop_created(c::Connection, label, sql, qualified)
    c.closed && return                 # the server rolls back the transaction of a closed session
    if c.tx_failed
        @warn "smartwire: $label: the load failed and the transaction is aborted; ROLLBACK removes the " *
              "table $qualified that the load created"
        return
    end
    c.in_tx || return
    try
        query(c, sql)
    catch e
        @warn "smartwire: $label: DROP TABLE $qualified after the failed load failed: " *
              "$(sprint(showerror, e)); ROLLBACK removes it"
    end
    nothing
end

# The common load. pass1(cols) collects the statistics of every value and
# returns the number of rows; pass2(cols, writer, out, spill) writes the
# records and returns their number.
function run_load(c::Connection, label, table, schema, create, max_errors, given, names,
                  pass1, pass2, conflict_kind, line_map; header::Bool=false)
    c.closed && throw(SmartWireError("connection is closed"))
    doc = LOAD_DOC[]
    version = Catalog.server_version(c)
    # (Contract 5.1, 7.2) Names follow the SQL identifier rules: the catalog
    # fold is the only parser. An unknown identifier_case is the catalog
    # error, before any CREATE, INSERT or BEGIN.
    case = Catalog.identifier_case(c)
    fold(n) = Catalog.fold_name(Catalog.DOC, case, n)
    table = fold(table)
    schema === nothing || (schema = fold(schema))
    # Two names that are one column never reach the server (review of PR
    # #1110, N3): the CSV header a,a and the names a and A are refused here,
    # before any temporary file, CREATE or INSERT.
    given_by = Dict{String,String}()
    pos_of = Dict{String,Int}()
    function column(n, k)
        r = fold(n)
        if haskey(given_by, r)
            # A CSV header name is file content: name the positions only.
            header && throw(ArgumentError("$label: the CSV header columns $(pos_of[r]) and $k are the same name"))
            throw(ArgumentError("$label: the column names $(repr(given_by[r])) and $(repr(n)) are the same " *
                "name \"$r\""))
        end
        given_by[r] = String(n); pos_of[r] = k
        r
    end
    if given !== nothing
        given = [(column(n, k), t) for (k, (n, t)) in enumerate(given)]
    elseif names !== nothing
        names = [column(n, k) for (k, n) in enumerate(names)]
    end
    if schema === nothing
        r = query(c, load_statement(doc, "current_schema", version, Dict{String,String}()))
        (length(r.rows) == 1 && !isempty(r.rows[1]) && r.rows[1][1] isa String && !isempty(r.rows[1][1])) ||
            throw(SmartWireError("$label: the server gave no current schema"))
        schema = r.rows[1][1]
    end
    found = Catalog.fetch_rows(c, Catalog.query_row("columns", version),
                               Dict{String,Any}("database" => nothing, "schema" => schema, "relation" => table))
    existing = nothing
    if !isempty(found)
        kind = String(found[1].relation_type)
        kind in doc["target_relation_types"] ||
            throw(ArgumentError("$label: $schema.$table is a $kind, not a table"))
        existing = [(String(r.attname), uppercase(String(r.format_type))) for r in found]
    end
    existing === nothing && create == "never" &&
        throw(SmartWireError("$label: the table $schema.$table does not exist and create=\"never\""))

    # The column list in load order.
    given !== nothing && (names = [n for (n, _) in given])
    cols = if existing !== nothing
        by_name = Dict(existing)
        names === nothing && (names = [n for (n, _) in existing])
        map(enumerate(names)) do (k, n)
            haskey(by_name, n) || throw(ArgumentError("$label: $schema.$table has no column " *
                (header ? "for the CSV header column $k" : repr(n)) * " (a plain name folds " *
                "to the case of the server; the columns are $(join(first.(existing), ", ")))"))
            LoadCol(n, by_name[n])         # the type of the table decides
        end
    else
        names === nothing && throw(ArgumentError("$label: $schema.$table does not exist, and the rows give " *
            "no column names: pass columns"))
        types = given === nothing ? Dict{String,Union{String,Nothing}}() : Dict(given)
        [LoadCol(n, get(types, n, nothing)) for n in names]
    end
    for col in cols
        col.key = get(given_by, col.name, col.name)
    end
    qualified = Catalog.quote_ident(schema) * "." * Catalog.quote_ident(table)
    create_sql = nothing
    if existing === nothing
        if any(col -> col.sql_type === nothing, cols)
            # Every value of the rows or the file, never a sample.
            seen = pass1(cols)
            for col in cols
                col.sql_type === nothing && seen == 0 && throw(ArgumentError("$label: the load has no row, so " *
                    "column $(col.name) has no value to take its type from; give its type in columns, " *
                    "for example $(repr(col.key)) => \"INTEGER\""))
            end
            for col in cols
                col.sql_type === nothing || continue
                col.sql_type = type_for(doc, version, col, merge_kind(doc, version, col, conflict_kind, label), label)
            end
        end
        create_sql = load_statement(doc, "create_table", version, Dict(
            "table" => qualified,
            "columns" => join((Catalog.quote_ident(col.name) * " " * col.sql_type for col in cols), ", ")))
    end
    for col in cols
        bind_rules!(col, doc, version)
    end
    writer = LoadWriter(doc["escape_rules"])

    # A private directory (mode 0700), inside local_data_dir when it is set.
    parent = try
        c.local_data_dir === nothing ? tempdir() : norm_real(c.local_data_dir)
    catch e
        throw(SmartWireError("$label: local_data_dir cannot be resolved: $(sprint(showerror, e))"))
    end
    work = try
        mktempdir(parent; prefix="smartwire-load-", cleanup=false)
    catch e
        throw(SmartWireError("$label: cannot create the temporary directory: $(sprint(showerror, e))"))
    end
    try
        # WINDOWS PATHS: the work directory goes into SQL in its normal form,
        # with no \\?\ prefix; every path is built with the platform join.
        work = norm_real(work)
        data = joinpath(work, "rows.txt")
        sent = write_load_file(label, data, cols, writer, pass2)
        return execute_load(c, doc, version, label, qualified, cols, create_sql, data, work, sent,
                            max_errors, line_map)
    finally
        # CANCEL CLEANUP RULE: the work directory goes only here, after the
        # INSERT call returned, so after any drain of a cancel ended.
        try
            rm(work; recursive=true)
        catch e
            @warn "smartwire: $label: cannot remove the temporary directory $(repr(work)): $(sprint(showerror, e))"
        end
    end
end

# The data file: a new file (exclusive create, no link follow, mode 0600)
# in the private work directory.
function write_load_file(label, data, cols, writer, pass2)
    flags = Base.Filesystem.JL_O_WRONLY | Base.Filesystem.JL_O_CREAT | Base.Filesystem.JL_O_EXCL |
            (Sys.iswindows() ? 0 : ext_nofollow_flag())
    f = try
        Base.Filesystem.open(data, flags, 0o600)
    catch e
        throw(SmartWireError("$label: cannot create the data file: $(sprint(showerror, e))"))
    end
    try
        buf = IOBuffer()
        spill() = (position(buf) >= (1 << 20) && write(f, take!(buf)); nothing)
        n = pass2(cols, writer, buf, spill)
        write(f, take!(buf))
        return n
    finally
        Base.close(f)
    end
end

function execute_load(c::Connection, doc, version, label, qualified, cols, create_sql, data, work, sent,
                      max_errors, line_map)
    options = String[]
    seen = Set{String}()
    for r in load_active(doc["using_options"], version)
        r["option"] in seen && continue
        push!(seen, r["option"])
        value = replace(String(r["value"]), r"\{([a-z_]+)\}" => m -> m == "{maxerrors}" ?
            string(max_errors + 1) : Catalog.quote_literal(work))
        push!(options, "$(r["option"]) $value")
    end
    insert_sql = load_statement(doc, "insert", version, Dict(
        "table" => qualified,
        "target_columns" => join((Catalog.quote_ident(col.name) for col in cols), ", "),
        "file" => Catalog.quote_literal(data),
        "external_columns" => join((Catalog.quote_ident(col.name) * " " * col.sql_type for col in cols), ", "),
        "options" => join(options, " ")))
    # Under autocommit (no transaction open) the load owns ONE transaction
    # for CREATE TABLE and the INSERT, so a failure leaves neither a table
    # nor rows. In the caller's transaction it never commits.
    own_tx = !c.in_tx
    created = false
    bad = BadRow[]
    insert_sent = Ref(false)
    function body()
        if create_sql !== nothing
            query(c, create_sql)
            created = true
        end
        sent == 0 && return 0              # a load of no rows sends no INSERT
        c.load_file = data; c.load_dir = work; c.load_served = false
        served = false
        insert_sent[] = true
        res = try
            query(c, insert_sql)
        catch e
            e isa SmartWireError || rethrow()
            bad = read_bad_rows(work, cols, line_map)
            # ERROR CODE (review of rust #1118): the server fails the INSERT
            # for the bad rows only when they reach MAXERRORS (max_errors + 1).
            # With fewer logged bad rows the statement failed for another
            # reason (a cancel, a timeout, a full disk): that error keeps its
            # own SQLSTATE, with the bad rows attached.
            if length(bad) > max_errors
                throw(SmartWireError("$label: the server refused $(length(bad)) of $sent rows, and max_errors " *
                    "is $max_errors, so nothing is loaded: $(describe_bad(bad))$(kept(own_tx))",
                    Result[], LOAD_DATA_STATE, nothing, bad, sent))
            end
            msg = e.msg * (isempty(bad) ? "" : " (the server also logged bad rows: $(describe_bad(bad)))") * kept(own_tx)
            throw(SmartWireError(msg, e.results, e.sqlstate, e.sqlstate_rule, bad, sent))
        finally
            served = c.load_served
            c.load_file = nothing; c.load_dir = nothing; c.load_served = false
        end
        # A count from a file that the driver did not send is no proof of a load.
        served || throw(SmartWireError("$label: the server did not read the client file of the load" *
            kept(own_tx), Result[], nothing, nothing, BadRow[], sent))
        # The count of THIS statement, from the Result that query() gave
        # (c.status_tag could belong to another task's call after the lock).
        res.update_count >= 0 || throw(SmartWireError("$label: the INSERT gave no row count (the server's " *
            "command tag is not 'INSERT 0 <rows>')" * kept(own_tx), Result[], nothing, nothing, BadRow[], sent))
        inserted = res.update_count
        inserted > sent && throw(SmartWireError("$label: the server inserted $inserted rows, but $sent were " *
            "sent" * kept(own_tx), Result[], nothing, nothing, BadRow[], sent))
        bad = read_bad_rows(work, cols, line_map)
        # MAXERRORS should have failed the statement; a load never drops a
        # row in silence.
        sent - inserted > max_errors && throw(SmartWireError("$label: the server inserted $inserted of $sent " *
            "rows, and max_errors is $max_errors: " * (isempty(bad) ? "no bad row is logged" : describe_bad(bad)) *
            kept(own_tx), Result[], LOAD_DATA_STATE, nothing, bad, sent))
        inserted
    end
    inserted = try
        own_tx ? transaction(body, c) : body()
    catch
        # FAILED LOAD IN CALLER TX (coordinator rule): once the INSERT went
        # out, the server may have loaded rows in the caller's transaction,
        # whatever check failed after it. That transaction must not commit:
        # mark it failed, so only ROLLBACK runs and COMMIT throws.
        !own_tx && insert_sent[] && c.in_tx && (c.tx_failed = true)
        created && !own_tx && drop_created(c, label, load_statement(doc, "drop_table", version,
                                                                    Dict("table" => qualified)), qualified)
        rethrow()
    end
    result = LoadResult(qualified, sent, inserted, sent - inserted, created, bad)
    @info "smartwire: $label: $qualified: $sent rows sent, $inserted inserted, $(result.rejected) rejected"
    if result.rejected > 0
        # LOG PRIVACY: row, line, column, type and error class only; the
        # server reasons (they can quote the field) go to DEBUG.
        @warn "smartwire: $label: $qualified: $(result.rejected) rows rejected (max_errors $max_errors): " *
              (isempty(bad) ? "no bad row is logged" : describe_bad(bad))
        isempty(bad) || @debug "smartwire: $label: $qualified: the server reasons: $(describe_bad(bad; reasons=true))"
    end
    result
end

is_mapping(r) = r isa NamedTuple || r isa AbstractDict
row_keys(r) = [string(k) for k in keys(r)]
row_get(r::NamedTuple, k::String) = getfield(r, Symbol(k))
row_get(r::AbstractDict, k::String) = haskey(r, k) ? r[k] : r[Symbol(k)]

"""
    SmartWire.load_rows(conn, table, rows; columns=nothing, schema=nothing,
                        create="if_missing", max_errors=0) -> LoadResult

(Contract 7) Load rows from memory into a table with ONE external-table
INSERT from a private temporary file.

- `rows`: a vector of rows. A row is a vector or a tuple (in column order),
  or a NamedTuple or a Dict (by column name; every row must have exactly the
  same keys). A Tables.jl table goes in as `Tables.rowtable(t)`.
- `columns`: names, or `name => type` pairs. For a new table a pair gives the
  type; a bare name takes its type from the type rules of bulk-load.json,
  which read EVERY value. For an existing table the table's types decide.
- Names follow SQL: a plain name folds to the server's identifier case
  ("orders" loads ORDERS); a name in double quotes keeps its case. A plain
  name with '.' is refused: pass `schema`, or quote the name.
- `schema=nothing` is the current schema. `create`: "if_missing" or "never".
- `max_errors=0`: one bad row fails the load and nothing is inserted;
  `max_errors=n` leaves out up to n bad rows, and the result counts them.
- With no transaction open the load runs in its own transaction (CREATE and
  INSERT). In an open transaction it never commits.
"""
function load_rows(c::Connection, table, rows; columns=nothing, schema=nothing,
                   create="if_missing", max_errors::Any=0)
    label = "load_rows"
    create = check_common(label, table, schema, create, max_errors)
    given = parse_columns(label, columns)
    (rows === nothing || rows isa AbstractString || is_mapping(rows) || !applicable(iterate, rows)) &&
        throw(ArgumentError("load_rows: rows must be a list of rows"))
    rows isa AbstractVector || (rows = collect(rows))
    mapping = !isempty(rows) && is_mapping(rows[1])
    names = nothing
    if mapping && given === nothing
        names = row_keys(rows[1])
        foreach(n -> check_load_name(label, "a column name", n), names)
    end

    function values_of(k, row, cols)
        if mapping
            is_mapping(row) || throw(ArgumentError("load_rows: row $k is not a NamedTuple or a Dict like row 1"))
            ks = row_keys(row)
            (length(ks) == length(cols) && Set(ks) == Set(col.key for col in cols)) ||
                throw(ArgumentError("load_rows: row $k has the keys $(sort(ks)), and the loaded columns are " *
                                    "$([col.key for col in cols])"))
            return (row_get(row, col.key) for col in cols)
        end
        (row isa AbstractVector || row isa Tuple) ||
            throw(ArgumentError("load_rows: row $k is not a vector, a tuple, a NamedTuple or a Dict"))
        length(row) == length(cols) ||
            throw(ArgumentError("load_rows: row $k has $(length(row)) values, and $(length(cols)) columns are loaded"))
        row
    end
    function kind_of(k, col, v)
        try
            value_kind(v)
        catch e
            e isa LoadValueError || rethrow()
            throw(row_error(label, "row $k", col.name, e.msg))
        end
    end
    function pass1(cols)
        k = 0
        for row in rows
            k += 1
            for (col, v) in zip(cols, values_of(k, row, cols))
                kind = kind_of(k, col, v)
                kind === nothing || observe!(col, kind, v)
            end
        end
        k
    end
    function pass2(cols, writer, out, spill)
        k = 0
        for row in rows
            k += 1
            first = true
            for (col, v) in zip(cols, values_of(k, row, cols))
                kind = kind_of(k, col, v)
                first || write(out, writer.delim)
                first = false
                try
                    write_field!(out, writer, col, kind === nothing ? nothing : value_text(v, kind, col.float_form))
                catch e
                    e isa LoadValueError || rethrow()
                    throw(row_error(label, "row $k", col.name, e.msg))
                end
            end
            write(out, writer.record_end)
            spill()
        end
        k
    end
    run_load(c, label, table, schema, create, max_errors, given, names, pass1, pass2, nothing, nothing)
end

one_char(label, what, v, may_be_nothing) = begin
    v === nothing && may_be_nothing && return nothing
    ch = v isa Char ? v : (v isa AbstractString && length(v) == 1) ? v[1] : nothing
    (ch === nothing || ch == '\r' || ch == '\n') &&
        throw(ArgumentError("$label: $what must be one character, not CR or LF (got $(repr(v)))"))
    ch
end

"""
    SmartWire.load_csv(conn, table, path; header=true, delimiter=',', quotechar='"',
                       columns=nothing, schema=nothing, create="if_missing",
                       max_errors=0) -> LoadResult

(Contract 7) Load a CSV file into a table (`quotechar` is the contract's
`quote`, a reserved word in Julia; `nothing` turns quoting off). The file is
UTF-8. `header=true`: the first record names the columns; `columns` (names
or `name => type` pairs) replaces those names. An unquoted empty field is
NULL and a quoted empty field ("") is the empty string. For a new table the
type of each column comes from the text rules and the type rules of
bulk-load.json, after the load read EVERY row. The values go to the server as
their CSV text. A bad row names its CSV line. The other rules are those of
`load_rows`.
"""
function load_csv(c::Connection, table, path; header::Bool=true, delimiter=',', quotechar='"',
                  columns=nothing, schema=nothing, create="if_missing", max_errors::Any=0)
    label = "load_csv"
    create = check_common(label, table, schema, create, max_errors)
    given = parse_columns(label, columns)
    path isa AbstractString || throw(ArgumentError("load_csv: path must be a file name"))
    delim = one_char(label, "delimiter", delimiter, false)
    qch = one_char(label, "quotechar", quotechar, true)
    qch == delim && throw(ArgumentError("load_csv: the quote and the delimiter must differ"))
    doc = LOAD_DOC[]
    rules = doc["csv_rules"]
    # Read records; the header record (when there is one) goes to on_header.
    function records(f; on_header=nothing)
        first = header
        csv_foreach(label, path, delim, qch, rules) do line, fields
            if first
                first = false
                on_header === nothing || on_header(line, fields)
                return
            end
            f(line, fields)
        end
        header && first && throw(ArgumentError("load_csv: $(repr(path)) has no header line"))
    end
    names = nothing
    if header
        hdr = Ref{Any}(nothing)
        try
            records((l, f) -> throw(StopCsv()); on_header=(l, f) -> (hdr[] = (l, f); throw(StopCsv())))
        catch e
            e isa StopCsv || rethrow()
        end
        hdr[] === nothing && throw(ArgumentError("load_csv: $(repr(path)) has no header line"))
        if given === nothing
            line, fields = hdr[]
            names = String[]
            for n in fields
                (n === nothing || n == "") && throw(ArgumentError("load_csv: the header on line $line has an empty " *
                    "name in column $(length(names) + 1)"))
                push!(names, check_load_name(label, "the CSV header name", n; pos=length(names) + 1))
            end
        end
    end
    line_map = CsvLineMap()
    checked(line, fields, cols) = length(fields) == length(cols) ? fields :
        throw(ArgumentError("load_csv: line $line has $(length(fields)) fields, and $(length(cols)) columns are loaded"))
    function pass1(cols)
        version = Catalog.server_version(c)
        trules = [(r["_re"], String(r["kind"])) for r in load_active(doc["text_rules"], version)]
        n = 0
        records() do line, fields
            n += 1
            for (col, text) in zip(cols, checked(line, fields, cols))
                text === nothing && continue
                observe!(col, text_kind(trules, text), text, text)
            end
        end
        n
    end
    function pass2(cols, writer, out, spill)
        n = 0
        line_map.records = Int[]; line_map.lines = Int[]; line_map.count = 0
        records() do line, fields
            first = true
            for (col, text) in zip(cols, checked(line, fields, cols))
                first || write(out, writer.delim)
                first = false
                try
                    write_field!(out, writer, col, text)
                catch e
                    e isa LoadValueError || rethrow()
                    throw(row_error(label, "row $(n + 1) (line $line)", col.name, e.msg))
                end
            end
            write(out, writer.record_end)
            add_line!(line_map, line)
            n += 1
            spill()
        end
        n
    end
    run_load(c, label, table, schema, create, max_errors, given, names, pass1, pass2,
             rules["conflict_kind"], line_map; header=(header && given === nothing))
end

# Ends the read of the CSV file after the header record.
struct StopCsv <: Exception end
