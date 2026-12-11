# (#986) DBInterface.jl and Tables.jl methods for SmartWire. The driver core
# uses only the standard library (enterprise networks often cannot reach the
# package registry), so these methods load only when DBInterface and Tables
# are present:
#   - package mode (Pkg.develop of this folder): the package extension
#     ext/SmartWireInterfacesExt.jl loads it at `using DBInterface, Tables`;
#   - include mode: include("src/SmartWireInterfaces.jl") after SmartWire.jl.
# The includer binds the names SmartWire, DBInterface and Tables.

const SW = SmartWire

# ---- connect and close ------------------------------------------------------------

"""
    DBInterface.connect(SmartWire.Connection, host, user, password; database, kw...)
    DBInterface.connect(SmartWire.Connection; host, database, user, password, kw...)

Open a connection. The keywords are those of `SmartWire.connect`.
"""
DBInterface.connect(::Type{SW.Connection}; kw...) = SW.connect(; kw...)
DBInterface.connect(::Type{SW.Connection}, host::AbstractString, user::AbstractString,
                    password::Union{AbstractString,Nothing}=nothing; database::AbstractString, kw...) =
    SW.connect(; host=String(host), user=String(user),
               password=password === nothing ? nothing : String(password),
               database=String(database), kw...)

DBInterface.close!(c::SW.Connection) = SW.close(c)

# ---- prepare and execute ------------------------------------------------------

DBInterface.prepare(c::SW.Connection, sql::AbstractString) = SW.prepare(c, sql)
DBInterface.getconnection(st::SW.Statement) = st.conn
DBInterface.close!(::SW.Statement) = nothing

"""
    DBInterface.execute(conn, sql, params=(); typed=true, stream=false)
    DBInterface.execute(stmt, params=(); typed=true, stream=false)

Run one statement. `params` binds the `?` placeholders in order (a Vector
or a Tuple). The result is a Tables.jl table:

- `stream=false`: a `SmartWire.Cursor` with all rows in memory.
- `stream=true`: a `SmartWire.StreamCursor` that reads the rows from the
  socket as the caller takes them (flat memory). Use the do-block form, or
  call `DBInterface.close!` on it; while it is open, every other statement
  on the connection throws "busy".

`typed=false` gives the text of each value instead of Julia types.
`timeout` (seconds) replaces the query timeout of the connection for this call.
"""
function DBInterface.execute(st::SW.Statement, params=(); typed::Bool=true, stream::Bool=false,
                             timeout=nothing)
    if stream
        p = SW.positional(params)
        length(p) == st.nparams || throw(SW.SmartWireError("$(length(p)) parameters supplied " *
            "but $(st.nparams) placeholders; nothing was sent"))
        sql = st.nparams == 0 ? st.sql : SW.render_params(st.sql, p)
        return SW.StreamCursor(SW.stream(st.conn, sql; timeout=timeout); typed=typed)
    end
    SW.Cursor(SW.query(st, params; timeout=timeout); typed=typed)
end
DBInterface.execute(c::SW.Connection, sql::AbstractString, params=(); kw...) =
    DBInterface.execute(SW.prepare(c, sql), params; kw...)

function DBInterface.execute(f::Base.Callable, st::SW.Statement, params=(); kw...)
    cur = DBInterface.execute(st, params; kw...)
    try
        return f(cur)
    finally
        DBInterface.close!(cur)
    end
end
DBInterface.execute(f::Base.Callable, c::SW.Connection, sql::AbstractString, params=(); kw...) =
    DBInterface.execute(f, SW.prepare(c, sql), params; kw...)

DBInterface.close!(::SW.Cursor) = nothing
DBInterface.close!(sc::SW.StreamCursor) = SW.close(sc)

"""
    DBInterface.executemultiple(conn, sql, params=(); typed=true)

One `SmartWire.Cursor` for each statement of a text such as
"SELECT 1 AS a; SELECT 2 AS b". When statement k fails, the error holds the
results of statements 1..k-1 (`err.results`).
"""
function DBInterface.executemultiple(c::SW.Connection, sql::AbstractString, params=(); typed::Bool=true)
    st = SW.prepare(c, sql)
    p = SW.positional(params)
    length(p) == st.nparams || throw(SW.SmartWireError("$(length(p)) parameters supplied but " *
        "$(st.nparams) placeholders; nothing was sent"))
    text = st.nparams == 0 ? st.sql : SW.render_params(st.sql, p)
    [SW.Cursor(r; typed=typed) for r in SW.query_multi(c, text)]
end

"""
    DBInterface.executemany(stmt, params)

Run the statement once for each set of values: `params[k]` holds the values
of placeholder k, one for each run. The runs go in one transaction when no
transaction is open, so a failure leaves no part of the batch.
"""
function DBInterface.executemany(st::SW.Statement, params)
    cols = collect(Any, SW.positional(params))
    length(cols) == st.nparams || throw(SW.SmartWireError("$(length(cols)) parameter " *
        "columns supplied but $(st.nparams) placeholders; nothing was sent"))
    n = isempty(cols) ? 0 : length(cols[1])
    all(col -> length(col) == n, cols) || throw(SW.SmartWireError("the parameter columns " *
        "have different lengths; nothing was sent"))
    # Every row is rendered before the first send: a value with no literal
    # fails the batch before anything runs.
    texts = [SW.render_params(st.sql, Any[cols[k][i] for k in eachindex(cols)]) for i in 1:n]
    run_all() = (for t in texts; SW.query(st.conn, t); end)
    st.conn.in_tx ? run_all() : SW.transaction(run_all, st.conn)
    nothing
end
DBInterface.executemany(c::SW.Connection, sql::AbstractString, params) =
    DBInterface.executemany(SW.prepare(c, sql), params)

DBInterface.transaction(f, c::SW.Connection) = SW.transaction(f, c)

# NPS has no last-row-id value: say so, instead of a MethodError.
DBInterface.lastrowid(::Union{SW.Cursor,SW.StreamCursor}) = throw(SW.SmartWireError(
    "NPS has no last row id; take the key from a sequence (SELECT NEXT VALUE FOR seq) " *
    "before the INSERT"))

# ---- Tables.jl ----------------------------------------------------------------------

Tables.istable(::Type{SW.Cursor}) = true
Tables.columnaccess(::Type{SW.Cursor}) = true
Tables.columns(c::SW.Cursor) = SW.columntable(c)
Tables.rowaccess(::Type{SW.Cursor}) = true
Tables.rows(c::SW.Cursor) = c
Tables.schema(c::SW.Cursor) = Tables.Schema(c.names, [eltype(col) for col in c.columns])

Tables.getcolumn(r::SW.CursorRow, i::Int) = r[i]
Tables.getcolumn(r::SW.CursorRow, nm::Symbol) = getproperty(r, nm)
Tables.getcolumn(r::SW.CursorRow, ::Type{T}, i::Int, nm::Symbol) where {T} = r[i]
Tables.columnnames(r::SW.CursorRow) = propertynames(r)

# A Result of SmartWire.query is a table too (typed columns).
Tables.istable(::Type{SW.Result}) = true
Tables.columnaccess(::Type{SW.Result}) = true
Tables.columns(r::SW.Result) = SW.columntable(r)

Tables.istable(::Type{SW.StreamCursor}) = true
Tables.rowaccess(::Type{SW.StreamCursor}) = true
Tables.rows(sc::SW.StreamCursor) = sc
Tables.schema(sc::SW.StreamCursor) = Tables.Schema(sc.names, SW.stream_types(sc))
