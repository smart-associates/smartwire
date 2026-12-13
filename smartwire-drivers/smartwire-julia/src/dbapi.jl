# (#986) The parts of the standard Julia database interfaces that need only
# the standard library: typed values, cursors, prepared statements,
# transactions and notices. DBInterface.jl and Tables.jl methods for these
# types are in interfaces.jl, which loads only when those packages are
# present (package extension, or src/SmartWireInterfaces.jl in include mode).
# This file is included inside `module SmartWire`.

# ---- typed values --------------------------------------------------------------

"""
    SmartWire.Decimal(value::Int128, scale::Int)

(#986) An exact NUMERIC value: `value / 10^scale`. The standard library of
Julia has no decimal type, and a Float64 cannot hold NUMERIC(38) or 0.1
exactly. Convert with `Float64(d)`, `BigFloat(d)` or `Rational(d)`;
`string(d)` gives the server text.
"""
struct Decimal
    value::Int128
    scale::Int
end
Base.string(d::Decimal) = fmt_decimal(d.value, d.scale)
Base.show(io::IO, d::Decimal) = print(io, string(d))
Base.Rational(d::Decimal) = Rational{BigInt}(BigInt(d.value), BigInt(10)^d.scale)
Base.Float64(d::Decimal) = Float64(Rational(d))
Base.BigFloat(d::Decimal) = BigFloat(Rational(d))
Base.:(==)(a::Decimal, b::Decimal) = Rational(a) == Rational(b)
Base.isless(a::Decimal, b::Decimal) = isless(Rational(a), Rational(b))
Base.hash(d::Decimal, h::UInt) = hash(Rational(d), h)

"""
    SmartWire.parse_decimal(s) -> Decimal

The NUMERIC text of the server ("-12.340") as a Decimal. Any other text throws.
"""
function parse_decimal(s::AbstractString)
    m = match(r"^(-?)(\d+)(?:\.(\d+))?$", s)
    m === nothing && throw(SmartWireError("NUMERIC text is not a decimal number: $(repr(first(s, 60)))"))
    frac = something(m.captures[3], "")
    digits = m.captures[2] * frac
    v = tryparse(Int128, digits)
    v === nothing && throw(SmartWireError("NUMERIC value has more than 38 digits: $(repr(first(s, 60)))"))
    Decimal(m.captures[1] == "-" ? -v : v, length(frac))
end

const _DATE_RE = r"^(\d{4,})-(\d\d)-(\d\d)( BC)?$"
const _TIME_RE = r"^(\d\d):(\d\d):(\d\d)(?:\.(\d{1,9}))?$"
const _TS_RE = r"^(\d{4,})-(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d)(?:\.(\d{1,9}))?( BC)?$"

# The year of an ISO text with " BC": year 1 BC is the astronomical year 0.
_year(y, bc) = bc === nothing ? parse(Int, y) : 1 - parse(Int, y)

function parse_date(s::AbstractString)
    m = match(_DATE_RE, s)
    m === nothing && throw(SmartWireError("DATE text is not an ISO date: $(repr(first(s, 60)))"))
    Dates.Date(_year(m.captures[1], m.captures[4]), parse(Int, m.captures[2]), parse(Int, m.captures[3]))
end

_nanos(frac) = frac === nothing ? 0 : parse(Int, rpad(frac, 9, '0'))

function parse_time(s::AbstractString)
    m = match(_TIME_RE, s)
    m === nothing && throw(SmartWireError("TIME text is not an ISO time: $(repr(first(s, 60)))"))
    Dates.Time(parse(Int, m.captures[1]), parse(Int, m.captures[2]), parse(Int, m.captures[3])) +
        Dates.Nanosecond(_nanos(m.captures[4]))
end

# A DateTime holds milliseconds. A TIMESTAMP holds microseconds. A value
# with digits below the millisecond throws: the driver never drops data in
# silence. Read such a column with typed=false.
function parse_timestamp(s::AbstractString)
    m = match(_TS_RE, s)
    m === nothing && throw(SmartWireError("TIMESTAMP text is not an ISO timestamp: $(repr(first(s, 60)))"))
    ns = _nanos(m.captures[7])
    ns % 1_000_000 == 0 || throw(SmartWireError("TIMESTAMP $(repr(s)) has digits below the " *
        "millisecond, and a Julia DateTime holds milliseconds only; read the value as text " *
        "(typed=false) so that no digit is lost"))
    Dates.DateTime(_year(m.captures[1], m.captures[8]), parse(Int, m.captures[2]),
                   parse(Int, m.captures[3]), parse(Int, m.captures[4]), parse(Int, m.captures[5]),
                   parse(Int, m.captures[6]), ns ÷ 1_000_000)
end

function parse_bool(s::AbstractString)
    s in ("true", "t") && return true
    s in ("false", "f") && return false
    throw(SmartWireError("BOOLEAN text is not true or false: $(repr(first(s, 60)))"))
end

function parse_number(::Type{T}, s::AbstractString) where {T}
    v = tryparse(T, s)
    v === nothing && throw(SmartWireError("$(T) value expected, got $(repr(first(s, 60)))"))
    v
end

"""
    SmartWire.TYPE_OF_OID

(#986) The Julia type of each NPS type OID. An OID that is not in the table
(CHAR, VARCHAR, NCHAR, NVARCHAR, JSON, INTERVAL, TIMETZ and others) gives
`String`. INTERVAL and TIME WITH TIME ZONE stay text: the standard library
has no type that holds them without loss.
"""
const TYPE_OF_OID = Dict{Int32,Type}(
    16 => Bool, 17 => Vector{UInt8}, 20 => Int64, 21 => Int16, 23 => Int32, 2500 => Int8,
    700 => Float32, 701 => Float64, 1700 => Decimal, 1082 => Dates.Date, 1083 => Dates.Time,
    1114 => Dates.DateTime, 1184 => Dates.DateTime, 2568 => Vector{UInt8},
    2569 => Vector{UInt8}, 2552 => Vector{UInt8})

column_type(oid::Integer) = get(TYPE_OF_OID, Int32(oid), String)

"""
    SmartWire.typed_value(oid, text) -> value

(#986) The Julia value of the text that the driver decoded for a column of
type `oid` (see `TYPE_OF_OID`). `missing` stays `missing`. A text that does
not parse as its type throws: a wrong value never passes as data.
"""
typed_value(oid::Integer, ::Missing) = missing
function typed_value(oid::Integer, s::String)
    T = column_type(oid)
    T === String && return s
    T === Bool && return parse_bool(s)
    T === Decimal && return parse_decimal(s)
    T === Dates.Date && return parse_date(s)
    T === Dates.Time && return parse_time(s)
    T === Dates.DateTime && return parse_timestamp(s)
    T === Vector{UInt8} && return Vector{UInt8}(codeunits(s))
    parse_number(T, s)
end

# ---- cursors -------------------------------------------------------------------

# Column names as Symbols, unique: a second "?COLUMN?" becomes "?COLUMN?_2".
function unique_names(columns)
    seen = Dict{Symbol,Int}()
    out = Symbol[]
    for (name, _) in columns
        base = Symbol(name)
        n = get(seen, base, 0) + 1
        seen[base] = n
        nm = n == 1 ? base : Symbol(name, "_", n)
        while nm in out
            n += 1
            nm = Symbol(name, "_", n)
        end
        push!(out, nm)
    end
    out
end

"""
    SmartWire.Cursor(result::Result; typed=true)

(#986) One result set as typed columns. Iterate it for rows (each row has
property access `row.NAME` and index access `row[i]`), or call
`SmartWire.columntable(cursor)` for a NamedTuple of column vectors that
DataFrames and every Tables.jl sink read. `typed=false` keeps the text of
the driver (`String` or `missing`). `update_count` is the count of the call,
as in `query`.
"""
struct Cursor
    names::Vector{Symbol}
    oids::Vector{Int32}
    columns::Vector{AbstractVector}
    nrows::Int
    update_count::Int
end

function Cursor(r::Result; typed::Bool=true)
    names = unique_names(r.columns)
    oids = Int32[o for (_, o) in r.columns]
    n = length(r.rows)
    cols = AbstractVector[]
    for (j, oid) in enumerate(oids)
        T = typed ? column_type(oid) : String
        v = Vector{Union{T,Missing}}(undef, n)
        anymissing = false
        for i in 1:n
            x = r.rows[i][j]
            anymissing |= x === missing
            v[i] = typed ? typed_value(oid, x) : x
        end
        push!(cols, anymissing ? v : convert(Vector{T}, v))
    end
    Cursor(names, oids, cols, n, r.update_count)
end

"""
    SmartWire.columntable(x) -> NamedTuple

(#986) The columns of a `Cursor` (or of a `Result`, typed) as a NamedTuple
of vectors. This is a Tables.jl table: `DataFrame(SmartWire.columntable(r))`.
"""
columntable(c::Cursor) = NamedTuple{Tuple(c.names)}(Tuple(c.columns))
columntable(r::Result; typed::Bool=true) = columntable(Cursor(r; typed=typed))

"A row of a `Cursor`: `row.NAME`, `row[i]`, `length(row)`."
struct CursorRow
    cursor::Cursor
    row::Int
end
function Base.getproperty(r::CursorRow, nm::Symbol)
    c = getfield(r, :cursor)
    j = findfirst(==(nm), c.names)
    j === nothing && throw(ArgumentError("no column $nm; the columns are $(c.names)"))
    c.columns[j][getfield(r, :row)]
end
Base.propertynames(r::CursorRow, private::Bool=false) = Tuple(getfield(r, :cursor).names)
Base.getindex(r::CursorRow, j::Int) = getfield(r, :cursor).columns[j][getfield(r, :row)]
Base.getindex(r::CursorRow, nm::Symbol) = getproperty(r, nm)
Base.length(r::CursorRow) = length(getfield(r, :cursor).names)
Base.iterate(r::CursorRow, j::Int=1) = j > length(r) ? nothing : (r[j], j + 1)
Base.show(io::IO, r::CursorRow) =
    print(io, "CursorRow", NamedTuple{propertynames(r)}(Tuple(r[j] for j in 1:length(r))))

Base.length(c::Cursor) = c.nrows
Base.eltype(::Type{Cursor}) = CursorRow
Base.iterate(c::Cursor, i::Int=1) = i > c.nrows ? nothing : (CursorRow(c, i), i + 1)

"""
    SmartWire.StreamCursor

(#986) A row stream (see `SmartWire.stream`) with typed rows: each row is a
NamedTuple. Memory stays flat for any number of rows. End it with `close`
(the DBInterface do-block form does that); the rules of `stream` apply.
"""
struct StreamCursor
    stream::Stream
    names::Vector{Symbol}
    oids::Vector{Int32}
    typed::Bool
end
StreamCursor(s::Stream; typed::Bool=true) =
    StreamCursor(s, unique_names(s.columns), Int32[o for (_, o) in s.columns], typed)

Base.IteratorSize(::Type{StreamCursor}) = Base.SizeUnknown()
Base.eltype(::Type{StreamCursor}) = NamedTuple
function Base.iterate(sc::StreamCursor, _=nothing)
    x = iterate(sc.stream)
    x === nothing && return nothing
    row = x[1]
    vals = sc.typed ? Tuple(typed_value(sc.oids[j], row[j]) for j in eachindex(row)) : Tuple(row)
    (NamedTuple{Tuple(sc.names)}(vals), nothing)
end
Base.close(sc::StreamCursor) = Base.close(sc.stream)
close(sc::StreamCursor) = Base.close(sc.stream)

"The column element types of a cursor, with `missing` allowed."
stream_types(sc::StreamCursor) =
    [Union{(sc.typed ? column_type(o) : String),Missing} for o in sc.oids]

# ---- prepared statements -------------------------------------------------------

"""
    SmartWire.prepare(c, sql) -> Statement

(#986) A statement with `?` placeholders, checked once. NPS has no server
side prepare on the simple-query channel, so the driver binds the values on
the client with injection-safe literals (`query_params`). The check refuses
an unterminated literal, identifier or comment before anything is sent.
"""
struct Statement
    conn::Connection
    sql::String
    nparams::Int
end
function prepare(c::Connection, sql::AbstractString)
    c.closed && throw(SmartWireError("connection is closed"))
    s = String(sql)
    Statement(c, s, length(placeholder_positions(s)))
end

# DBInterface gives positional parameters as a Vector or a Tuple. NPS has
# only positional `?` placeholders, so names are refused, never guessed.
function positional(params)
    params isa Union{AbstractDict,NamedTuple} && !isempty(params) &&
        throw(SmartWireError("named parameters are not supported: NPS has positional ? " *
            "placeholders only; pass a Vector or a Tuple; nothing was sent"))
    collect(Any, params isa Union{AbstractDict,NamedTuple} ? () : params)
end

"Run a prepared statement with its values; returns the `Result`."
function query(st::Statement, params=(); timeout=nothing)
    p = positional(params)
    length(p) == st.nparams || throw(SmartWireError("$(length(p)) parameters supplied but " *
        "$(st.nparams) placeholders; nothing was sent"))
    st.nparams == 0 ? query(st.conn, st.sql; timeout=timeout) :
        query_params(st.conn, st.sql, p; timeout=timeout)
end

# Bound values of the types that typed results return, so a value read from
# the server can go back as a parameter. The text is the ISO form that
# DateStyle ISO reads. A year before 1 is refused: no silent change of era.
function literal(v::Dates.Date)
    Dates.year(v) >= 1 || throw(SmartWireError("a Date before year 1 has no literal here: $v"))
    "'" * Dates.format(v, "yyyy-mm-dd") * "'"
end
function literal(v::Dates.DateTime)
    Dates.year(v) >= 1 || throw(SmartWireError("a DateTime before year 1 has no literal here: $v"))
    "'" * Dates.format(v, "yyyy-mm-dd HH:MM:SS.sss") * "'"
end
# A TIME of NPS holds microseconds. A value with nanoseconds is refused: the
# driver never drops digits of a bound value in silence.
function literal(v::Dates.Time)
    Dates.nanosecond(v) == 0 || throw(SmartWireError("a Time with nanoseconds has no literal " *
        "here: NPS TIME holds microseconds ($v)"))
    "'" * string(v) * "'"
end
# Only digits, a sign and a point: a bare NUMERIC literal, as for an Integer.
literal(v::Decimal) = " " * string(v)

# ---- transactions --------------------------------------------------------------

"""
    SmartWire.transaction(f, c)

(#986) Run `f()` in one transaction: BEGIN, then `f()`, then COMMIT.

```julia
SmartWire.transaction(conn) do
    SmartWire.execute(conn, "INSERT INTO t VALUES (1)")
    SmartWire.execute(conn, "UPDATE u SET n = n + 1")
end
```

- An exception in `f` sends ROLLBACK and goes on to the caller. When the
  ROLLBACK fails too, the driver logs a warning and the exception of `f` goes
  on (the server rolls back the transaction of a closed session).
- A statement that failed in the transaction makes COMMIT throw ("rolled back,
  not committed"): nothing reads as committed.
- NPS has no nested transactions and no savepoints: a nested call, and a call
  while a transaction is open or failed, throw and send nothing.
- Inside `f`, a COMMIT or ROLLBACK in the SQL text throws and sends nothing:
  the block commits or rolls back at its end.
- The connection is not reserved for the task: a statement that another task
  sends on the same connection joins the transaction. Use one connection per
  task for separate transactions.
"""
function transaction(f, c::Connection)
    c.closed && throw(SmartWireError("connection is closed"))
    c.tx_block && throw(SmartWireError("nested SmartWire.transaction: NPS has no savepoints, so a " *
        "block cannot hold another block; nothing was sent"))
    c.in_tx && throw(SmartWireError("a transaction is already open on this connection (or it " *
        "failed); NPS has no nested transactions or savepoints; send COMMIT or ROLLBACK before " *
        "the block; nothing was sent"))
    query(c, "BEGIN")
    c.tx_block = true
    local r
    try
        r = f()
    catch
        # The block ends here: the ROLLBACK is the driver's own.
        c.tx_block = false
        if !c.closed && c.in_tx
            try
                query(c, "ROLLBACK")
            catch re
                # The error of the block is the one the caller needs.
                @warn "SmartWire.transaction: the ROLLBACK after an error in the block failed" exception = re
            end
        end
        rethrow()
    end
    c.tx_block = false
    c.in_tx || throw(SmartWireError("the transaction ended inside the block (COMMIT or " *
        "ROLLBACK in the block); the driver sent no COMMIT"))
    query(c, "COMMIT")
    r
end

# ---- notices -------------------------------------------------------------------

"The notices that a connection keeps; older ones are dropped."
const MAX_NOTICES = 100

"""
    SmartWire.notices(c) -> Vector{String}

(#986) The NOTICE texts that the server sent on this connection, oldest
first (at most $(MAX_NOTICES)). `clear_notices!(c)` empties the list.
"""
notices(c::Connection) = copy(c.notices)
clear_notices!(c::Connection) = (empty!(c.notices); nothing)

function note_notice!(c::Connection, text::AbstractString)
    push!(c.notices, String(text))
    length(c.notices) > MAX_NOTICES && popfirst!(c.notices)
    nothing
end
