# SmartWire.jl — Smart Associates pure-Julia driver for IBM Netezza (NPS).
#
# Implements the NPS wire protocol over a stdlib TCPSocket using ONLY what
# ships with Julia — no registry packages, no ODBC, no build step. SHA-256
# and Base64 come from the standard library; MD5 (which Julia's SHA stdlib
# does not provide) is implemented below, self-tested against the RFC 1321
# vectors. TLS is a direct `ccall` into the system libssl (present on every
# mainstream Linux) — no MbedTLS.jl/OpenSSL.jl needed, which matters because
# the enterprise networks Netezza lives in often cannot reach the Julia
# package registry at all.
#
# Ported from Smart Associates' fully-debugged JDBC/Rust/.NET/Perl/Ruby/
# Elixir/R drivers and verified live against NPS 7.2 (CP_VERSION 3, MD5
# auth) and NPS 11.2 (CP_VERSION 5, SHA-256 auth). Every framing rule was
# confirmed by raw wire capture — see the program's PROTOCOL.md.
#
#     using .SmartWire
#     conn = SmartWire.connect(host="nps-host", database="DEVELOPMENT",
#                            user="admin", password="secret")
#     res = SmartWire.query(conn, "SELECT id, name FROM customers")
#     # res.columns :: Vector{(name,oid)}; res.rows :: Vector{Vector{Union{String,Missing}}}
#     SmartWire.query_params(conn, "SELECT * FROM t WHERE name = ?", ["O'Brien"])
#     n = SmartWire.execute(conn, "UPDATE t SET active = false")
#     SmartWire.close(conn)

module SmartWire

using Sockets
using FileWatching: poll_fd
using SHA: sha256
using Base64: base64encode
import Dates

include("Kerberos.jl")
using .Kerberos: KerberosError, KerberosUnavailable

# ---- HSV2 handshake opcodes / auth codes / the master key -------------------

const HSV2_CLIENT_BEGIN  = 0x0001
const HSV2_DB            = 0x0002
const HSV2_USER          = 0x0003
const HSV2_REMOTE_PID    = 0x0006
const HSV2_CLIENT_TYPE   = 0x0008
const HSV2_PROTOCOL      = 0x0009
const HSV2_SSL_NEGOTIATE = 0x000B
const HSV2_SSL_CONNECT   = 0x000C
const HSV2_64BIT_VARLENA = 0x0011
const HSV2_CLIENT_DONE   = 0x03E8
const CP_VERSION_5       = 5

# THE MASTER KEY (verified live NPS 7.2 + 11.2): announce as a "blessed"
# client type and the appliance treats us as trusted on EVERY generation —
# external tables, describes and decoding all work through one code path.
# This driver announces ODBC (2); use REMOTESOURCE 'odbc' in SQL.
const CLIENT_TYPE_ODBC = 0x0002

# (#1024, owner decision) The client version that every SmartWire driver
# announces, as the first session statement after login. The value is the
# same in every driver; a shared CI gate compares them.
const CLIENT_VERSION = "Release 12.0.5.0"
const CLIENT_VERSION_SQL = "SET CLIENT_VERSION = '$CLIENT_VERSION'"

const AUTH_OK = 0; const AUTH_PASSWORD = 3; const AUTH_MD5 = 5; const AUTH_SHA256 = 6
# Kerberos: code 2 is the legacy krb5_sendauth exchange (the path THIS
# driver actually takes — it announces CLIENT_TYPE_ODBC, same as the C
# reference driver, and the live matrix puts ODBC on code 2); code 7 is
# the PostgreSQL-style GSS-API exchange, implemented for completeness in
# case a differently configured appliance offers it instead. See
# Kerberos.jl and kerberos_sendauth!/kerberos_gss! below.
const AUTH_KRB5 = 2; const AUTH_GSS = 7; const AUTH_GSS_CONTINUE = 8

# external-table block protocol statuses
const EXTAB_DATA = 1; const EXTAB_ERROR = 2; const EXTAB_DONE = 3
const EXT_MAX_BLOCK_SIZE = 16 * 1024 * 1024   # largest accepted load block (#44)

# dbos field type codes (the DBOS engine enum, not PG OIDs)
const T_DOUBLE=2;  const T_INT=3;    const T_FLOAT=4;  const T_DATE=6
const T_NUMERIC=7; const T_TIME=8;   const T_TIMESTAMP=9; const T_INTERVAL=10
const T_TIMETZ=11; const T_BOOL=12;  const T_INT1=13;  const T_BINARY=14
const T_CHAR=15;   const T_VARCHAR=16; const T_UNKNOWN=18; const T_INT2=19
const T_INT8=20;   const T_VARFIXEDCHAR=21; const T_GEOMETRY=22
const T_VARBINARY=23; const T_NCHAR=25; const T_NVARCHAR=26
const T_JSON=30;   const T_JSONB=31; const T_JSONPATH=32

"A decoded result set. Values are Strings; `missing` = SQL NULL."
struct Result
    columns::Vector{Tuple{String,Int32}}   # (name, PG-style type OID)
    rows::Vector{Vector{Union{String,Missing}}}
    update_count::Int                      # from the command tag; -1 if none
end

"""
    SmartWire.BadRow

(Contract 7) A row that the server refused in a bulk load (`load_rows`,
`load_csv`), from the "Found bad records" list of the server's .nzlog file:
`row` is the 1-based record of the load file, `line` the CSV line (`nothing`
for `load_rows`), `column` the column name, `type` the column type of the
server and `reason` the full server reason. The reason can quote the field,
so the driver never writes it to a log line above DEBUG or into an error
message.
"""
struct BadRow
    row::Int
    line::Union{Int,Nothing}
    column::String
    type::String
    reason::String
end

"""
The server's error text (or a clear client-side message), verbatim.
`results` (#237): when statement k of a multi-statement string fails, the
results of statements 1..k-1, in order. The caller can see what ran before the
error. Empty for every other error.
"""
struct SmartWireError <: Exception
    msg::String
    results::Vector{Result}
    # (#817) NPS sends no SQLSTATE: its error frame is only the text
    # "ERROR:  ...". For a server error the first active row of
    # error-rules.json whose text matches gives `sqlstate` (see
    # sqlstate_for), and `sqlstate_rule` is the rule_order of that row. The
    # message stays the server text, so a caller that reads the text sees no
    # change. A text that matches no row, and a client-side error, give
    # `nothing`. A stream timeout (#816) gives "57014".
    sqlstate::Union{String,Nothing}
    sqlstate_rule::Union{Int,Nothing}
    # (Contract 7) An error of a bulk load after its INSERT went out: the bad
    # rows that the server logged (maybe none) and the number of rows sent.
    # `nothing` for every other error.
    bad_rows::Union{Vector{BadRow},Nothing}
    rows_sent::Union{Int,Nothing}
end
SmartWireError(msg::AbstractString, results::Vector{Result}, sqlstate, rule) =
    SmartWireError(String(msg), results, sqlstate, rule, nothing, nothing)
SmartWireError(msg::AbstractString, results::Vector{Result}=Result[]) =
    SmartWireError(String(msg), results, nothing, nothing)

# (#817) The error for a server text `srv` that the message `msg` contains:
# the code comes from the server text only, never from the words the driver
# adds to the message.
function server_error(msg::AbstractString, results::Vector{Result}, srv)
    srv === nothing && return SmartWireError(msg, results)
    occursin(srv, msg) || return SmartWireError(msg, results)
    row = sqlstate_row(srv)
    row === nothing && return SmartWireError(msg, results)
    SmartWireError(String(msg), results, row.sqlstate, row.rule_order)
end

# ---- #817: the SQLSTATE table (error-rules.json) ------------------------------
# A copy of the table of the sync Python driver (#337); test/sqlstate_817_test.jl
# checks that the two files hold the same rows. The table is data: a new row
# changes the result with no code change. The standard library of Julia has no
# JSON reader, and this driver uses only the standard library, so a small
# reader for the JSON subset of the file follows.

# Reads one JSON value at b[i]. Returns (value, next index).
function json_value(b::Vector{UInt8}, i::Int)
    i = json_ws(b, i)
    i > length(b) && error("error-rules.json: unexpected end")
    ch = b[i]
    if ch == UInt8('{')
        d = Dict{String,Any}()
        i = json_ws(b, i + 1)
        b[i] == UInt8('}') && return (d, i + 1)
        while true
            k, i = json_value(b, i)
            k isa String || error("error-rules.json: a key must be a string")
            i = json_ws(b, i)
            b[i] == UInt8(':') || error("error-rules.json: ':' expected at byte $i")
            v, i = json_value(b, i + 1)
            d[k] = v
            i = json_ws(b, i)
            b[i] == UInt8('}') && return (d, i + 1)
            b[i] == UInt8(',') || error("error-rules.json: ',' expected at byte $i")
            i += 1
        end
    elseif ch == UInt8('[')
        a = Any[]
        i = json_ws(b, i + 1)
        b[i] == UInt8(']') && return (a, i + 1)
        while true
            v, i = json_value(b, i)
            push!(a, v)
            i = json_ws(b, i)
            b[i] == UInt8(']') && return (a, i + 1)
            b[i] == UInt8(',') || error("error-rules.json: ',' expected at byte $i")
            i += 1
        end
    elseif ch == UInt8('"')
        out = IOBuffer()
        i += 1
        while true
            i > length(b) && error("error-rules.json: unterminated string")
            c = b[i]
            if c == UInt8('"')
                return (String(take!(out)), i + 1)
            elseif c == UInt8('\\')
                e = b[i+1]
                if e == UInt8('u')
                    print(out, Char(parse(UInt32, String(b[i+2:i+5]); base=16)))
                    i += 6
                    continue
                end
                write(out, get(Dict(UInt8('n') => UInt8('\n'), UInt8('t') => UInt8('\t'),
                                    UInt8('r') => UInt8('\r'), UInt8('b') => 0x08,
                                    UInt8('f') => 0x0c), e, e))
                i += 2
            else
                write(out, c)
                i += 1
            end
        end
    elseif ch == UInt8('t') && b[i:i+3] == b"true"
        return (true, i + 4)
    elseif ch == UInt8('f') && b[i:i+4] == b"false"
        return (false, i + 5)
    elseif ch == UInt8('n') && b[i:i+3] == b"null"
        return (nothing, i + 4)
    else
        j = i
        while j <= length(b) && b[j] in b"+-0123456789.eE"
            j += 1
        end
        j == i && error("error-rules.json: unexpected byte at $i")
        t = String(b[i:j-1])
        return (something(tryparse(Int, t), tryparse(Float64, t)), j)
    end
end

function json_ws(b::Vector{UInt8}, i::Int)
    while i <= length(b) && b[i] in (0x20, 0x09, 0x0a, 0x0d)
        i += 1
    end
    i
end

const RuleRow = NamedTuple{(:rule_order, :is_active, :match, :sqlstate),Tuple{Int,Bool,String,String}}

"""
    SmartWire.parse_rules(json_text) -> Vector of rule rows

(#817) The rows of an error-rules.json text, sorted by rule_order. A broken
file throws: an empty table would make every server error read as "no
SQLSTATE".
"""
function parse_rules(src::AbstractString)::Vector{RuleRow}
    doc, _ = json_value(Vector{UInt8}(src), 1)
    rows = RuleRow[]
    for r in doc["rules"]
        push!(rows, (rule_order = Int(r["rule_order"]), is_active = r["is_active"] === true,
                     match = String(r["match"]), sqlstate = String(r["sqlstate"])))
    end
    sort!(rows; by = r -> r.rule_order)
end

const RULES_FILE = joinpath(@__DIR__, "error-rules.json")
include_dependency(RULES_FILE)
"(#817) The SQLSTATE rows, in rule_order. A caller can add a row at run time (keep the order)."
const ERROR_RULES = parse_rules(read(RULES_FILE, String))

# (#817) The first active row whose match is in the server text (any case),
# or nothing. Same rule as _server_error in the Python core.py: the text
# loses its trailing NUL and blanks first.
function sqlstate_row(text::AbstractString, rules=ERROR_RULES)
    low = lowercase(rstrip(rstrip(String(text), '\0')))
    for r in rules
        r.is_active && occursin(lowercase(r.match), low) && return r
    end
    nothing
end

"""
    SmartWire.sqlstate_for(server_text[, rules]) -> String or nothing

(#817) The SQLSTATE that error-rules.json gives for a server error text.
"""
function sqlstate_for(text::AbstractString, rules=ERROR_RULES)
    r = sqlstate_row(text, rules)
    r === nothing ? nothing : r.sqlstate
end
Base.showerror(io::IO, e::SmartWireError) = print(io, "SmartWireError: ", e.msg)

mutable struct Connection
    sock::TCPSocket
    tls::Ptr{Cvoid}      # OpenSSL SSL* when upgraded, C_NULL otherwise
    tls_ctx::Ptr{Cvoid}
    host::String
    database::String
    user::String
    # GH #5: confine external-table local file I/O to this directory. `nothing`
    # (the default) leaves behaviour unchanged. Honest threat model: the path
    # arrives in the appliance's external-table handshake, echoed from the
    # caller's OWN DATAOBJECT clause, so under the normal trust model it is not
    # attacker-controlled and this is NOT a live vulnerability. It is
    # defence-in-depth against a COMPROMISED OR SPOOFED appliance -- a real
    # scenario precisely because certificate verification is off by default,
    # which lets a man-in-the-middle choose these paths.
    local_data_dir::Union{String,Nothing}
    # A refusal recorded mid-statement; surfaced at 'Z'. See ext_refuse!.
    ext_refused::Union{String,Nothing}
    # Set when the connection is closed (by close, or after a lost stream
    # position). Every later call then fails at once with a closed-connection
    # error. (#266: a failed load no longer closes the connection.)
    closed::Bool
    # ---- #188: cancel and drain, never close mid-query ----------------------
    # NPS 7.2 restarts the whole system when a client closes a socket under a
    # running query. The CancelRequest dials the connected peer address (not a
    # new DNS lookup) with the pid and key from BackendKeyData 'K'.
    peer::Union{Tuple{IPAddr,UInt16},Nothing}
    has_key::Bool
    backend_pid::Int32
    backend_key::Int32
    cancel_lock::ReentrantLock
    running::Int          # number of the running statement; 0 when idle
    seq::Int
    inflight::Int         # cancel sends that have not finished their EOF read
    query_task::Union{Task,Nothing}
    at_boundary::Bool     # true only while the driver waits for a message type byte
    draining::Bool
    noted_interrupt::Bool # a second interrupt arrived during the drain
    tx_tag::Union{String,Nothing}
    deadline::Float64     # absolute drain deadline for TLS waits; 0 = none
    tls_fd::Cint          # dup of the socket fd, polled while TLS waits (-1 = none)
    close_requested::Bool # close() from another task gave up waiting: the query task closes
    # Read buffer (#188): each standard message is read whole into it before
    # it is parsed, so an interrupt always leaves the stream at a message
    # boundary. rbuf[rpos:end] holds the bytes not yet taken.
    rbuf::Vector{UInt8}
    rpos::Int
    # ---- #237: transaction state, kept by the driver -------------------------
    # NPS sends ReadyForQuery 'Z' with NO transaction-status byte. After an
    # error inside a transaction NPS answers every later statement with the tag
    # "*ABORT STATE*" and no error, and it answers COMMIT with the tag "COMMIT"
    # while it rolls back. Only the client can know that the transaction failed.
    in_tx::Bool
    tx_failed::Bool
    # (#817) The first server error text of the running call, or nothing.
    server_err::Union{String,Nothing}
    # ---- #816: the open row stream and its socket-wait deadline -------------
    # `stream` is the open Stream (busy guard), or nothing. While a stream
    # reads, each socket wait at a message boundary runs under a deadline:
    # wait_mode 1 = the timeout of the stream (wait_budget seconds left, Inf
    # for none), 2 = the drain of an early end (drain_timeout seconds for
    # each message), 0 = no deadline (every call that is not a stream).
    stream::Any
    wait_mode::Int
    wait_budget::Float64
    in_wait::Bool
    wait_task::Union{Task,Nothing}
    wait_timer::Union{Timer,Nothing}
    wait_gen::Int
    # (#816, owner decision) The no-data limit of the drain after an early
    # end of a stream: the connect option drain_timeout. It restarts at each
    # message (msg_t0 is the start of the current message).
    drain_timeout::Float64
    msg_t0::Float64
    # #656 (owner decision): an unload never replaces an existing file unless
    # the caller sets this. The file name comes from the server, so a silent
    # replace let a spoofed or wrong statement destroy any client file.
    unload_overwrite::Bool
    # #656 (owner decision): when an unload name is taken, write to
    # NAME.YYYYMMDD-HHMMSS (local time) instead of a refusal. Off by default;
    # unload_overwrite wins when both are set.
    unload_timestamp::Bool
    # (#862) The unload file that the statement being read created by an
    # exclusive create: (dirfd, name, device, inode) or nothing. It belongs to
    # ONE statement: the CommandComplete tag clears it, so an error of a later
    # statement of the same SQL text never removes it.
    unl_created::Any
    # (#953) The decoder of CHAR, VARCHAR and VARFIXEDCHAR bytes: :latin9
    # (the default), :latin1 or :utf8. The connect option
    # char_varchar_encoding sets it. NCHAR, NVARCHAR and JSON stay UTF-8.
    char_enc::Symbol
    # (#986) The NOTICE texts of the server, oldest first (SmartWire.notices).
    notices::Vector{String}
    # (#1063, contract 9.11) The decoder of JSON, JSONB and JSONPATH values:
    # :auto (UTF-8, else LATIN9), :utf8 (strict) or :latin9.
    json_enc::Symbol
    # (#986) One call at a time on the wire: run_call holds this lock, so
    # statements from several Tasks wait for each other and never mix their
    # bytes. cancel and close do not take it: they must reach a running call.
    call_lock::ReentrantLock
    # ---- #1067 (contract 9.10.1): no cancel after the complete answer --------
    # A CancelRequest that reaches NPS after the 'Z' of a statement, while the
    # session is idle in a transaction, aborts the transaction, and the server
    # then sends an extra 'E' and 'Z'. So a cancel for an answer that may be
    # complete in the client's buffers is HELD: `held` is the number of the
    # statement, held_t0 the moment, held_read the seconds the reader spent in
    # socket reads since then, held_bytes the byte count at that moment.
    held::Int
    held_t0::Float64
    held_read::Float64
    held_bytes::Int
    held_timer::Union{Timer,Nothing}
    bytes_read::Int        # every byte read from the socket or TLS
    in_read::Bool          # the query task is inside a socket read
    read_gen::Int
    ext_sending::Bool      # an external-table load sends its file
    cancel_sent_seq::Int   # the statement for which a cancel went out
    drain_saw_cancel::Bool # the last drain read a cancel 'E'
    sending::Int           # the statement whose cancel send runs now (0 = none)
    drain_ignored::Union{String,Nothing}  # a "COMMIT ignored" notice of the last drain
    # (9.10) What the drain after a cancel learned about a COMMIT statement:
    # :none (no COMMIT), :committed (a clean COMMIT tag), :rolled_back (the
    # tag ROLLBACK or a "COMMIT ignored" notice) or :unknown.
    commit_verdict::Symbol
    # ---- #986 (contract 7, 9.6): the query timeout of non-stream calls --------
    # query_timeout: the default in seconds (0 = no limit); the session
    # setting query_timeout sets it. timeout_seq: the statement whose timer
    # fired and asked for a cancel. timed_out: the limit of the statement
    # that the timeout cancelled (0 = none), read by locked_call.
    query_timeout::Float64
    timeout_seq::Int
    timed_out::Float64
    # (#986) The session settings that the connect applied: (name, literal, source).
    session_applied::Vector{Tuple{String,String,String}}
    # (#1041) The NPS version and the stored name of the current database,
    # read once by SmartWire.Catalog.
    nps_version::Union{Vector{Int},Nothing}
    catalog_db::Union{String,Nothing}
    # (Contract 5.1) The identifier_case of the server, read once.
    catalog_case::Union{String,Nothing}
    # (Contract 6) true while SmartWire.transaction runs its block: a COMMIT or
    # ROLLBACK in the SQL text is refused, and a nested block is refused.
    tx_block::Bool
    # (Contract 6) The last command tag, for example "INSERT 0 5"
    # (SmartWire.status_message).
    status_tag::Union{String,Nothing}
    late_pending::Bool     # a late 'E' can still arrive (in a transaction)
    late_abort::Bool       # a late cancel aborted the transaction
    # ---- Contract 7: the file guard of a bulk load (load_rows, load_csv) -----
    # While the INSERT of a load runs, `load_file` is the load's own data file
    # and `load_dir` its private work directory (both normal real paths). The
    # server may then read only that file and write its log files only into
    # that directory; any other file request and any unload is refused, and
    # the load fails. `load_served`: the driver sent the whole file (DONE).
    load_file::Union{String,Nothing}
    load_dir::Union{String,Nothing}
    load_served::Bool

    Connection(sock, tls, tls_ctx, host, database, user, local_data_dir, ext_refused, closed) =
        new(sock, tls, tls_ctx, host, database, user, local_data_dir, ext_refused, closed,
            nothing, false, Int32(0), Int32(0), ReentrantLock(), 0, 0, 0, nothing,
            false, false, false, nothing, 0.0, Cint(-1), false, UInt8[], 1, false, false,
            nothing, nothing, 0, Inf, false, nothing, nothing, 0, 60.0, 0.0, false, false, nothing,
            :latin9, String[], :auto, ReentrantLock(),
            0, 0.0, 0.0, 0, nothing, 0, false, 0, false, 0, false, 0, nothing,
            :none, 0.0, 0, 0.0, Tuple{String,String,String}[], nothing, nothing, nothing, false, nothing, false, false,
            nothing, nothing, false)
end

# ---- transport (message envelope is BIG-endian) ------------------------------

function raw_write(c::Connection, data::Vector{UInt8})
    c.closed && throw(SmartWireError("connection is closed"))   # (#29)
    if c.tls == C_NULL
        write(c.sock, data); flush(c.sock)
    else
        # all post-upgrade I/O goes through OpenSSL on the raw fd. The fd is
        # non-blocking (#188), so a wait yields to other tasks: a Timer can
        # call cancel(c) while a TLS query runs.
        while true
            c.tls == C_NULL && throw(SmartWireError("connection is closed"))
            n = @ccall "libssl".SSL_write(c.tls::Ptr{Cvoid}, data::Ptr{UInt8},
                                          length(data)::Cint)::Cint
            n == length(data) && return
            err = @ccall "libssl".SSL_get_error(c.tls::Ptr{Cvoid}, n::Cint)::Cint
            err in (SSL_ERROR_WANT_READ, SSL_ERROR_WANT_WRITE) ||
                throw(SmartWireError("SSL_write failed"))
            tls_wait(c, err == SSL_ERROR_WANT_READ)
        end
    end
end

const SSL_ERROR_WANT_READ = Cint(2)
const SSL_ERROR_WANT_WRITE = Cint(3)

# Waits until the TLS fd is readable (or writable). It yields to other tasks.
# During a drain (#188) it obeys the drain deadline, and an interrupt is noted
# and the wait goes on: the drain must finish before the interrupt is raised.
function tls_wait(c::Connection, readable::Bool)
    c.tls_fd < 0 && throw(SmartWireError("TLS socket is closed"))
    while true
        timeout = c.deadline > 0 ? c.deadline - time() : -1.0
        c.deadline > 0 && timeout <= 0 &&
            throw(SmartWireError("the drain deadline passed while waiting for the server"))
        ev = try
            poll_fd(RawFD(c.tls_fd), timeout; readable=readable, writable=!readable)
        catch e
            (e isa InterruptException && c.draining && !c.close_requested) || rethrow()
            c.noted_interrupt = true
            continue
        end
        # the connection can be closed while this task waited
        (c.closed || c.tls == C_NULL || c.tls_fd < 0) && throw(SmartWireError("connection is closed"))
        ev.timedout || return
    end
end

# Reads at least 1 and at most k bytes. The wait (eof) takes no byte, so an
# interrupt during it loses nothing. During a drain the interrupt is noted and
# the read goes on (unless close() asked the task to stop).
function sock_read_some(c::Connection, k::Integer)
    while true
        try
            eof(c.sock) && throw(SmartWireError("connection closed mid-message"))
            return read(c.sock, min(k, bytesavailable(c.sock)))
        catch e
            (e isa InterruptException && c.draining && !c.close_requested) || rethrow()
            c.noted_interrupt = true
        end
    end
end

function tls_read_some(c::Connection, k::Integer)
    buf = Vector{UInt8}(undef, k)
    while true
        c.tls == C_NULL && throw(SmartWireError("connection is closed"))
        r = @ccall "libssl".SSL_read(c.tls::Ptr{Cvoid}, buf::Ptr{UInt8}, k::Cint)::Cint
        r > 0 && return resize!(buf, r)
        err = @ccall "libssl".SSL_get_error(c.tls::Ptr{Cvoid}, r::Cint)::Cint
        err in (SSL_ERROR_WANT_READ, SSL_ERROR_WANT_WRITE) ||
            throw(SmartWireError("SSL_read failed"))
        tls_wait(c, err == SSL_ERROR_WANT_READ)
    end
end

buffered(c::Connection) = length(c.rbuf) - c.rpos + 1

# Make at least n bytes available in the read buffer. Each read appends at
# once, so an interrupt between reads keeps every byte read so far.
function fill_buf!(c::Connection, n::Integer)
    while buffered(c) < n
        k = min(n - buffered(c), READ_CHUNK)
        # (#1067, 9.10.1) A held cancel goes out when the answer is not
        # complete after all: 8 MiB or 1 s of reading after the cancel moment,
        # or a read that finds no byte within 5 ms (the probe timer below).
        # The probe is the read itself: it never loses or reorders a byte.
        h = c.held
        probe = nothing
        if h != 0 && h == c.running
            if c.bytes_read - c.held_bytes >= HOLD_MAX_BYTES || c.held_read >= HOLD_READ_SECONDS
                @async release_held!(c, h)
            elseif read_would_wait(c)
                gen = c.read_gen
                probe = Timer(PROBE_SECONDS) do _
                    c.in_read && c.read_gen == gen && (@async release_held!(c, h))
                end
            end
        end
        t0 = time()
        c.in_read = true
        data = try
            timed_read(c, k)
        finally
            c.in_read = false
            c.read_gen += 1
            probe === nothing || Base.close(probe)
            c.held != 0 && (c.held_read += time() - t0)
        end
        c.bytes_read += length(data)
        append!(c.rbuf, data)
    end
end

read_some(c::Connection, k::Integer) = c.tls == C_NULL ? sock_read_some(c, k) : tls_read_some(c, k)

# (#816) The deadline of a stream wakes the socket wait itself: a Timer
# throws WaitTimeout into the task that waits. Only waits at a message
# boundary (prefetch_message!) get a deadline. There the read buffer keeps
# every byte read so far, so the stream stays in step and the driver can
# cancel and drain (timeout) or close (drain deadline). The time between two
# waits, when the caller has the rows, never counts.
struct WaitTimeout <: Exception
    mode::Int
end

function timed_read(c::Connection, k::Integer)
    (c.wait_mode == 0 || !c.at_boundary) && return read_some(c, k)
    # (#816) The read will wait for the server: hand the rows read so far to
    # the caller first. Without this, a part batch waits for rows that the
    # server sends later, or never.
    st = c.stream
    if st !== nothing && st.task === current_task() && !isempty(st.batch) && read_would_wait(c)
        b = st.batch
        st.batch = Row[]
        put!(st.ch, b)
    end
    t0 = time()
    c.wait_task = current_task()
    c.in_wait = true
    arm_wait!(c)
    try
        return read_some(c, k)
    finally
        c.in_wait = false
        c.wait_gen += 1
        c.wait_timer === nothing || (Base.close(c.wait_timer); c.wait_timer = nothing)
        c.wait_mode == 1 && (c.wait_budget -= time() - t0)
    end
end

# True when no byte waits in the socket buffer (plain) or in the TLS layer.
# For TLS the kernel may still hold bytes: then a batch goes out early, which
# costs nothing.
read_would_wait(c::Connection) = c.tls == C_NULL ? bytesavailable(c.sock) == 0 :
    (@ccall "libssl".SSL_pending(c.tls::Ptr{Cvoid})::Cint) == 0

# Starts the deadline of the current wait. close(::Stream) calls it again when
# it switches a waiting stream to the drain deadline. The generation number
# makes a late timer of an earlier wait do nothing.
function arm_wait!(c::Connection)
    c.wait_timer === nothing || Base.close(c.wait_timer)
    c.wait_timer = nothing
    c.wait_gen += 1
    # Mode 2: the limit counts from the start of the current message, so a
    # server that sends one message in many small parts cannot hold the
    # drain open without end.
    lim = c.wait_mode == 1 ? c.wait_budget : c.drain_timeout - (time() - c.msg_t0)
    isfinite(lim) || return nothing
    gen = c.wait_gen
    task = c.wait_task
    mode = c.wait_mode
    c.wait_timer = Timer(max(lim, 0.0)) do _
        # Assumption: the timer runs on the thread of the waiting task (one
        # thread, or a sticky task), so the task cannot run at this moment.
        if c.in_wait && c.wait_gen == gen && task !== nothing && !istaskdone(task)
            c.in_wait = false
            schedule(task, WaitTimeout(mode); error=true)
        end
    end
    nothing
end

function take_buf!(c::Connection, n::Integer)
    v = c.rbuf[c.rpos:c.rpos+n-1]
    c.rpos += n
    if c.rpos > length(c.rbuf)
        empty!(c.rbuf); c.rpos = 1
    elseif c.rpos > READ_CHUNK
        c.rbuf = c.rbuf[c.rpos:end]; c.rpos = 1
    end
    v
end

const STANDARD_TYPES = "ZCTDXYNPLEIK"

# #188: read the next message whole into the buffer (type, marker, length,
# body) before any of it is taken. Other message types (external tables)
# have other framing and are not read ahead.
function prefetch_message!(c::Connection)
    c.msg_t0 = time()     # (#816) the drain limit restarts at each message
    fill_buf!(c, 1)
    occursin(Char(c.rbuf[c.rpos]), STANDARD_TYPES) || return
    fill_buf!(c, 9)
    len = ntoh(reinterpret(Int32, c.rbuf[c.rpos+5:c.rpos+8])[1])
    0 <= len <= MAX_MESSAGE_BYTES && fill_buf!(c, 9 + len)
end

# #68: a server length is bounded (as .NET MaxMessageBytes), and the TLS path
# grows its buffer in chunks as bytes arrive, so a 4-byte header cannot make
# the client reserve 2 GiB before any data.
const MAX_MESSAGE_BYTES = 1 << 30
const READ_CHUNK = 1 << 20
const MAX_EXT_NAME = 65536

function read_n(c::Connection, n::Integer)::Vector{UInt8}
    (n < 0 || n > MAX_MESSAGE_BYTES) && throw(SmartWireError("malformed server message: length $n out of range"))
    n == 0 && return UInt8[]
    fill_buf!(c, n)
    take_buf!(c, n)
end

read_byte(c::Connection) = read_n(c, 1)[1]
read_i32(c::Connection) = ntoh(reinterpret(Int32, read_n(c, 4))[1])
read_body(c::Connection) = read_n(c, read_i32(c))
function read_ext_name(c::Connection)
    n = read_i32(c)
    (n < 0 || n > MAX_EXT_NAME) && throw(SmartWireError("malformed server message: file name length $n out of range"))
    read_n(c, n)
end

pack_i16(v) = UInt8[(v >> 8) & 0xFF, v & 0xFF]
pack_i32(v) = UInt8[(v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF]

"wire = [int32 totalLen][payload]; totalLen counts its own 4 bytes"
send_msg(c::Connection, payload::Vector{UInt8}) =
    raw_write(c, vcat(pack_i32(length(payload) + 4), payload))

"""
A handshake/auth step that expects a specific frame and gets 'E' instead is
being handed the server's own explanation of why — read the ErrorResponse
body and surface it, instead of reporting only the frame letter. Live case:
GSS auth against a user pinned to AUTH LOCAL surfaced only "expected 'R'
continuation, got 0x45", hiding the appliance's own message and costing
four rounds of guessing before the real cause (visible in that discarded
text) was found by hand. Reused at every handshake/auth "unexpected frame"
site below.
"""
function read_error_body(c::Connection)
    # (#238) The text after a handshake 'E' arrives in three shapes (live
    # NPS 7.2 and 11.2): unframed text up to a NUL (the secure-session
    # refusal, a bad password); [marker 0x00000000][int32 length][text] (a
    # wrong database name, after the login); and [int32 length][text]. The
    # old readers assumed one shape: "Incorrect request type" read as a
    # length gave "length 1231971183 out of range", and a one-read take of
    # the buffered bytes gave "" or "P". Unframed text never starts with a
    # NUL, and a length below 16 MiB always does, so the first bytes decide.
    b1 = read_byte(c)
    body = if b1 != 0x00
        buf = UInt8[b1]
        while buf[end] != 0x00 && length(buf) < MAX_HANDSHAKE_ERROR
            b = try
                read_byte(c)
            catch e
                # The server may close after the text with no NUL: keep it.
                e isa SmartWireError || rethrow()
                break
            end
            push!(buf, b)
        end
        buf
    else
        rest = read_n(c, 3)
        if all(==(0x00), rest)
            # Four zero bytes: a marker (then a length), or a length-only
            # text of length 0. The server ends the session after a handshake
            # error, so EOF here means the length-0 shape: no text. Assumption
            # (as for every handshake read; connect has no read timeout): a
            # server that sends four zero bytes and then keeps the socket
            # open with no more bytes blocks this read.
            try
                read_body(c)                               # marker, then length
            catch e
                (e isa SmartWireError && e.msg == "connection closed mid-message") || rethrow()
                UInt8[]
            end
        else
            read_n(c, ntoh(reinterpret(Int32, vcat(UInt8[0x00], rest))[1]))
        end
    end
    text = strip(split(String(body), '\0')[1])
    # An empty text must still say that the server gave no reason.
    isempty(text) ? "the server gave no reason" : text
end

const MAX_HANDSHAKE_ERROR = 65536

function expect_n(c::Connection, step::String)
    r = read_byte(c)
    if r == UInt8('E')
        throw(SmartWireError("$step: authentication failed: $(read_error_body(c)) (frame 'E')"))
    end
    r == UInt8('N') || throw(SmartWireError("$step: expected 'N' got 0x$(string(r, base=16))"))
end

# ---- Kerberos -----------------------------------------------------------------
# ★ THE TWO LENGTH CONVENTIONS. In the sendauth exchange below, each int32
# length counts ONLY the bytes that follow it. Every other message on this
# socket (send_msg, and the GSS token framing in kerberos_gss!) uses a
# length that INCLUDES its own four bytes. Confusing the two corrupts
# every length in the sendauth exchange and hangs the server waiting for
# bytes that never arrive — kept as two separate tiny helpers rather than
# one "clever" shared one so that mistake can't happen by accident.

write_lp(c::Connection, payload::Vector{UInt8}) =
    raw_write(c, vcat(pack_i32(length(payload)), payload))

function read_lp(c::Connection)::Vector{UInt8}
    n = read_i32(c)
    n == 0 ? UInt8[] : read_n(c, n)
end

# (#42) True only when the GSS context is complete and GSS_C_MUTUAL_FLAG is
# set in the returned flags: the peer proved its identity.
mutual_ok(complete::Bool, flags::Integer) =
    complete && (UInt32(flags) & UInt32(Kerberos.GSS_C_MUTUAL_FLAG)) != 0

"""
AUTH_KRB5 (code 2) — the legacy krb5_sendauth exchange this driver
actually takes. Idiomatic port of smartwire.c's krb_auth_sendauth,
byte-for-byte identical on the wire; see that function's comments for the
full narrative. Everything Kerberos-side that can fail happens before the
first byte goes out, so a failure here never leaves a half-written token
on the wire.
"""
function kerberos_sendauth!(c::Connection, ctx=Kerberos.Context(c.host))
    try
        token, _complete = Kerberos.step(ctx, UInt8[])
        ap_req = Kerberos.strip_gss(token)

        # Two SEPARATE length-prefixed fields, not one blob, both carrying
        # their trailing NUL inside the counted length (19 and 8) —
        # exactly what MIT's krb5_sendauth() puts on the wire.
        write_lp(c, Vector{UInt8}("KRB5_SENDAUTH_V1.0\0"))
        write_lp(c, Vector{UInt8}("netezza\0"))

        # ★ ONE ACK BYTE, easy to miss: the server answers the two
        # strings with a single byte (0 = accepted) before it will even
        # look at the AP-REQ. Skip it and every later read is one byte
        # out of phase — a nonsense AP-REP length, then a hang.
        ack = read_byte(c)
        ack == 0 || throw(SmartWireError(
            "Kerberos: server rejected the sendauth handshake (ack byte " *
            "0x$(string(ack, base=16))) — the appliance may not have " *
            "Kerberos enabled for this database/user"))

        write_lp(c, ap_req)

        status = read_i32(c)
        status == 0 || throw(SmartWireError(
            "Kerberos: appliance rejected the AP-REQ (status $status) — " *
            "the ticket is for the wrong service principal, or the " *
            "appliance's keytab does not match the KDC"))

        ap_rep = read_lp(c)
        if isempty(ap_rep) || ap_rep[1] != 0x6f
            got = isempty(ap_rep) ? "0 bytes" :
                "$(length(ap_rep)) bytes starting 0x$(string(ap_rep[1], base=16))"
            throw(SmartWireError("Kerberos: expected a bare AP-REP (tag 0x6f), got $got"))
        end

        # Complete mutual auth (#42). The AP-REP is the proof that the server
        # holds the service key. A rogue acceptor can send any blob tagged
        # 0x6f, so a failed verification is FATAL, never a warning, and the
        # context must report complete AND mutual.
        complete, flags = try
            _tok, complete, flags = Kerberos.step(ctx, Kerberos.wrap_gss(ap_rep))
            complete, flags
        catch e
            e isa KerberosError || rethrow()
            throw(SmartWireError("Kerberos: AP-REP mutual-auth verification failed, " *
                "the server is not authenticated: $(e.msg)"))
        end
        mutual_ok(complete, flags) || throw(SmartWireError(
            "Kerberos: the server did not complete mutual authentication, " *
            "refusing to continue"))
    finally
        Kerberos.close(ctx)
    end
end

"""
AUTH_GSS (code 7) — PostgreSQL-style GSS-API exchange. Not the path this
driver takes today (CLIENT_TYPE_ODBC gets code 2 on NPS 7.2) but
implemented so a differently configured appliance offering it still
authenticates. Tokens travel in NORMAL message framing (length includes
itself); server reply tokens come back [int32 len][token] with the length
EXCLUDING itself, after an 'R' + AUTH_GSS_CONTINUE header.
"""
function kerberos_gss!(c::Connection, ctx=Kerberos.Context(c.host))
    try
        token, complete, flags = Kerberos.step(ctx, UInt8[])
        send_msg(c, token)
        while true
            tag = read_byte(c)
            if tag == UInt8('E')
                throw(SmartWireError("GSS auth: authentication failed: $(read_error_body(c)) (frame 'E')"))
            end
            tag == UInt8('R') || throw(SmartWireError(
                "GSS auth: expected 'R' continuation, got 0x$(string(tag, base=16))"))
            code = read_i32(c)
            if code == AUTH_OK
                # (#42) AUTH_OK is accepted only after the GSS context is
                # complete with the mutual flag; a bare AUTH_OK proves nothing.
                mutual_ok(complete, flags) || throw(SmartWireError(
                    "GSS auth: the server sent AUTH_OK but the Kerberos context " *
                    "is not complete with mutual authentication, refusing to continue"))
                return
            end
            code == AUTH_GSS_CONTINUE || throw(SmartWireError(
                "GSS auth: unexpected auth code $code (expected 8 or 0)"))
            token_in = read_lp(c)
            token_out, complete, flags = Kerberos.step(ctx, token_in)
            token_out === nothing || send_msg(c, token_out)
        end
    finally
        Kerberos.close(ctx)
    end
end

# ---- connect ------------------------------------------------------------------

"""
Open a connection. Keywords: `host`, `database`, `user` (required);
`password` (required unless `kerberos=true`); `port` (default 5480);
`security_level` (0 prefer unsecured [default], 1 only unsecured, 2 prefer
TLS, 3 only TLS).

`require_forward_secrecy` (#134, default `false`): NPS 7.2 negotiates TLS 1.2
with RSA key exchange (`AES256-SHA256`), so a recorded session can be
decrypted later with the server's RSA key. With `false` the driver connects
and logs one `@warn` per such connection. With `true` the driver closes the
socket before any authentication byte and throws a `SmartWireError` that
names the protocol and cipher. The option also needs a TLS session: with it,
`security_level` 0 asks for TLS as level 2 does, level 1 throws before any
network I/O, and a server that declines TLS is refused before any
authentication byte.

`kerberos=true`: authenticate from the caller's Kerberos ticket cache
(kinit) instead of a password — `password` is ignored in this mode. An
explicit opt-in: a caller who did not pass `kerberos=true` gets a clear
error if the server offers a Kerberos auth code anyway (never a silent
GSSAPI attempt behind a supplied password), and a caller who did gets a
clear error if the server does not offer one (e.g. this user is not
Kerberos-mapped on this appliance). Kerberos is a RUNTIME capability only
(dlopen against the system libgssapi_krb5.so.2) — it is never required to
install or use this driver for password auth.
"""
const FS_NEEDS_TLS = "require_forward_secrecy needs a TLS session, but the server declined TLS " *
    "(or the security level allows cleartext); the connection was closed before authentication."

# (#257) Keepalive probes make a dead peer or a silent middlebox visible to a
# long idle session, so a blocked read fails instead of hanging for hours.
# libuv sets only on/idle (uv_tcp_keepalive). The interval and the count need
# setsockopt: Linux and macOS only. Windows keeps the system values for them.
# A failure here never stops the connect, but it logs a warning.
const _TCP_KEEPINTVL = Sys.islinux() ? 5 : 0x101
const _TCP_KEEPCNT = Sys.islinux() ? 6 : 0x102
# Test seam: called with the socket right after the options are set.
const _KEEPALIVE_OBSERVER = Ref{Any}(nothing)
function set_keepalive!(sock::TCPSocket, idle::Integer, interval::Integer, count::Integer)
    rc = @ccall uv_tcp_keepalive(sock.handle::Ptr{Cvoid}, 1::Cint, idle::Cuint)::Cint
    rc == 0 || @warn "smartwire: could not enable TCP keepalive (libuv code $rc)"
    if Sys.islinux() || Sys.isapple()
        fd = reinterpret(Cint, Base._fd(sock))
        for (opt, v) in ((_TCP_KEEPINTVL, interval), (_TCP_KEEPCNT, count))
            val = Ref{Cint}(v)
            r = @ccall setsockopt(fd::Cint, 6::Cint, opt::Cint, val::Ptr{Cint}, 4::Cuint)::Cint
            r == 0 || @warn "smartwire: could not set a TCP keepalive option (errno $(Libc.errno()))"
        end
    end
    _KEEPALIVE_OBSERVER[] === nothing || _KEEPALIVE_OBSERVER[](sock)
    nothing
end

"""
    parse_keepalive(v) -> Bool

`tcp_keepalive` as a Bool (#450): a Bool, or true/false/1/0/yes/no/on/off in
any case. Anything else throws.
"""
parse_keepalive(v::Bool) = v
function parse_keepalive(v::AbstractString)
    t = lowercase(strip(v))
    t in ("true", "1", "yes", "on") && return true
    t in ("false", "0", "no", "off") && return false
    throw(SmartWireError("tcp_keepalive must be true or false (true/false, 1/0, yes/no, " *
        "on/off), got $(repr(v)); nothing was sent"))
end

# (#953) The spellings of char_varchar_encoding, as the sync Python driver
# accepts them (core.py _char_varchar_encoding), in any case.
const CHAR_ENCODINGS = Dict(
    "latin9" => :latin9, "latin-9" => :latin9, "iso-8859-15" => :latin9,
    "latin1" => :latin1, "latin" => :latin1, "iso-8859-1" => :latin1,
    "utf8" => :utf8, "utf-8" => :utf8)

"""
    parse_char_encoding(v) -> Symbol

(#953) The value of the connect option `char_varchar_encoding` as `:latin9`,
`:latin1` or `:utf8`. Case and blanks around the value do not count. An
unknown value throws: a silent fall-back to LATIN9 would change the text of
every row.
"""
function parse_char_encoding(v::AbstractString)
    enc = get(CHAR_ENCODINGS, lowercase(strip(v)), nothing)
    enc === nothing && throw(SmartWireError("char_varchar_encoding $(repr(v)) is not valid: " *
        "use latin9 (default, ISO-8859-15), latin1 (ISO-8859-1) or utf8; nothing was sent"))
    enc
end

"""
    SmartWire.char_varchar_encoding(c::Connection) -> String

(#953) The decoder of CHAR, VARCHAR and VARFIXEDCHAR values of the connection:
"latin9", "latin1" or "utf8".
"""
char_varchar_encoding(c::Connection) = String(c.char_enc)

function connect(; host::String, database::String, user::String,
                 password::Union{String,Nothing}=nothing, port::Integer=5480,
                 security_level::Integer=0, kerberos::Bool=false,
                 ssl_verify::String="none", ssl_root_cert::Union{String,Nothing}=nothing,
                 local_data_dir::Union{String,Nothing}=nothing,
                 require_forward_secrecy::Bool=false, unload_overwrite::Bool=false,
                 unload_timestamp::Bool=false,
                 tcp_keepalive::Union{Bool,AbstractString}=true, tcp_keepalive_idle::Integer=60,
                 tcp_keepalive_interval::Integer=15, tcp_keepalive_count::Integer=4,
                 drain_timeout=60, char_varchar_encoding::AbstractString="latin9",
                 json_encoding::AbstractString="auto",
                 session=nothing, on_connect=nothing)
    # (Contract 6) A wrong on_connect fails before any I/O.
    on_connect === nothing || hasmethod(on_connect, Tuple{Connection}) ||
        throw(SmartWireError("on_connect must be a function that takes the connection, got " *
            "$(repr(on_connect)); no connection was opened"))
    # (#953) An unknown encoding fails here, before any I/O.
    char_enc = parse_char_encoding(char_varchar_encoding)
    json_enc = parse_json_encoding(json_encoding)
    # (#816) The drain limit after an early end of a stream. Checked before
    # any I/O.
    (drain_timeout isa Bool || !(drain_timeout isa Real) || !isfinite(drain_timeout) ||
     drain_timeout <= 0) && throw(SmartWireError("drain_timeout must be a positive " *
        "number of seconds, got $(repr(drain_timeout)); nothing was sent"))
    # (#238) Check security_level before any I/O. A value outside 0..3 reached
    # the server, which answered with an unframed error the driver misread as
    # "malformed server message: length 1231971183"; -1 connected in
    # cleartext. A Bool is an Integer in Julia, but `true` is not a level.
    if security_level isa Bool || !(0 <= security_level <= 3)
        throw(SmartWireError("security_level must be an integer from 0 to 3 (0 prefer " *
            "unsecured, 1 only unsecured, 2 prefer TLS, 3 only TLS), got " *
            "$(repr(security_level)); nothing was sent"))
    end
    # (#450) A string option (from a DSN or ENV) is parsed, never taken as
    # true because it is not empty. Anything else is refused before any I/O.
    tcp_keepalive = parse_keepalive(tcp_keepalive)
    if require_forward_secrecy
        # #134: the option needs TLS. Level 1 (only unsecured) never asks for
        # it: refuse before any I/O. Level 0 asks for TLS like level 2.
        security_level == 1 && throw(SmartWireError(FS_NEEDS_TLS))
        security_level == 0 && (security_level = 2)
    end
    # (#752) A certificate check (ssl_verify ca/full or ssl_root_cert) needs a
    # TLS session. Level 1 never asks for TLS, so the two options contradict
    # each other: refuse before any I/O. Before, the server answered 'N' and
    # the error blamed an on-path attacker. Level 0 asks for TLS like level 2,
    # or the server answers 'N' to level 0 even when it offers TLS.
    if lowercase(strip(ssl_verify)) != "none" || ssl_root_cert !== nothing
        security_level == 1 && throw(SmartWireError("ssl_verify or ssl_root_cert needs TLS, " *
            "but security_level=1 allows only cleartext; use security_level 2 or 3, or remove " *
            "the certificate setting. No connection was opened."))
        security_level == 0 && (security_level = 2)
    end
    if tcp_keepalive
        for (n, v) in (("tcp_keepalive_idle", tcp_keepalive_idle),
                       ("tcp_keepalive_interval", tcp_keepalive_interval),
                       ("tcp_keepalive_count", tcp_keepalive_count))
            (v isa Bool || v < 1 || v > typemax(Int32)) && throw(SmartWireError("$n must be an integer from 1 to $(typemax(Int32)), got $(repr(v)); nothing was sent"))
        end
    end
    # (#986, contract section 4) The session settings of this target, from
    # the machine file, the user file, the environment and `session`. Every
    # bad name, value or file fails here, before any I/O.
    settings = resolve_session(host, port, database, session)
    sock = Sockets.connect(host, port)
    if tcp_keepalive
        try
            set_keepalive!(sock, tcp_keepalive_idle, tcp_keepalive_interval, tcp_keepalive_count)
        catch
            Base.close(sock)    # do not leak the socket when the options fail
            rethrow()
        end
    end
    c = Connection(sock, C_NULL, C_NULL, host, database, user, local_data_dir, nothing, false)
    c.unload_overwrite = unload_overwrite  # #656: replace an existing unload file only on request
    c.unload_timestamp = unload_timestamp  # #656: a taken unload name gets a time stamp
    c.drain_timeout = Float64(drain_timeout)
    c.char_enc = char_enc
    c.json_enc = json_enc
    c.peer = Sockets.getpeername(sock)   # #188: the CancelRequest dials this address
    try
        connect_session!(c, user, password, security_level, kerberos, ssl_verify,
                         ssl_root_cert, database, require_forward_secrecy)
        # (Contract section 6) After the login and the driver's own
        # statements. A failed setting fails the connect and closes the socket.
        apply_session!(c, settings)
    catch
        close_now(c)    # every refusal and error closes the socket (and TLS state)
        rethrow()
    end
    on_connect === nothing || run_on_connect!(c, on_connect)
    c
end

# (Contract 6) The callable gets the open connection, after the login and the
# session settings, before connect returns. A failure closes the connection and
# the error goes to the caller: a half set-up session must not reach the caller.
# A transaction left open is refused: the first statement of the caller would
# join it.
function run_on_connect!(c::Connection, on_connect)
    try
        on_connect(c)
        c.in_tx && throw(SmartWireError("on_connect left a transaction open: send COMMIT or " *
            "ROLLBACK in on_connect"))
    catch
        try
            c.closed || close(c)
        catch ce
            @warn "on_connect failed, and the close of the connection failed too" exception = ce
            close_now(c)
        end
        rethrow()
    end
end

"""
    SmartWire.status_message(c) -> Union{String,Nothing}

(Contract 6) The command tag of the last statement of the last call that
completed on the connection, for example "INSERT 0 5" or "SELECT". A statement
list gives the tag of its last statement that completed. When the first
statement of a call fails, it is `nothing`. A stream gives its tag after the
last row has been read.
"""
status_message(c::Connection) = c.status_tag

function connect_session!(c::Connection, user, password, security_level, kerberos,
                          ssl_verify, ssl_root_cert, database, require_forward_secrecy)

    # 1. version negotiation: propose 6, walk down on 'M' + ASCII digit
    version = 6
    send_msg(c, vcat(pack_i16(HSV2_CLIENT_BEGIN), pack_i16(version)))
    hs_version = 0
    while true
        r = read_byte(c)
        if r == UInt8('N')
            hs_version = version; break
        elseif r == UInt8('M')
            version = Int(read_byte(c) - UInt8('0'))
            send_msg(c, vcat(pack_i16(HSV2_CLIENT_BEGIN), pack_i16(version)))
        elseif r == UInt8('E')
            throw(SmartWireError("version negotiation: authentication failed: $(read_error_body(c)) (frame 'E')"))
        else
            throw(SmartWireError("version negotiation: byte $r"))
        end
    end

    # 2. database (string payloads are NUL-terminated)
    send_msg(c, vcat(pack_i16(HSV2_DB), Vector{UInt8}(database), [0x00]))
    expect_n(c, "send_database")

    # 3. secure session: 'S' = server will do TLS (send SSL_CONNECT then
    # upgrade the socket in place); 'N' = proceed in the clear.
    send_msg(c, vcat(pack_i16(HSV2_SSL_NEGOTIATE), pack_i32(security_level)))
    sec = read_byte(c)
    if sec == UInt8('N') && require_forward_secrecy
        # (#134) cleartext has no forward secrecy; connect() closes the socket.
        throw(SmartWireError(FS_NEEDS_TLS))
    end
    # The answer byte is CLEARTEXT: an on-path attacker can flip 'S' to 'N'
    # and strip the TLS the caller demanded. Level 3 = "only secured
    # session" -- fail closed rather than proceed in the clear.
    if sec == UInt8('N') && security_level >= 3
        throw(SmartWireError("server (or an on-path attacker) refused TLS " *
            "('N') but security_level 3 requires a secured session; " *
            "refusing to continue in cleartext"))
    end
    # Certificate verification requested is also a TLS requirement (#63).
    if sec == UInt8('N') && (lowercase(strip(ssl_verify)) != "none" || ssl_root_cert !== nothing)
        throw(SmartWireError("server (or an on-path attacker) refused TLS " *
            "('N') but certificate verification was requested (ssl_verify=" *
            "\"$ssl_verify\"" * (ssl_root_cert === nothing ? "" : ", ssl_root_cert set") *
            "); refusing to continue in cleartext"))
    end
    if sec == UInt8('S')
        send_msg(c, vcat(pack_i16(HSV2_SSL_CONNECT), pack_i32(0)))
        upgrade_tls!(c, ssl_verify, ssl_root_cert)
        check_forward_secrecy!(c, require_forward_secrecy)
    elseif sec == UInt8('E')
        # (#238) This is the answer to the TLS request, not to a login.
        throw(SmartWireError("secure_session: the server refused security_level " *
            "$security_level: $(read_error_body(c)) (frame 'E')"))
    elseif sec != UInt8('N')
        throw(SmartWireError("secure_session: byte $sec (security_level $security_level)"))
    end

    # 4. HSV2 handshake
    send_msg(c, vcat(pack_i16(HSV2_USER), Vector{UInt8}(user), [0x00]))
    expect_n(c, "USER")
    send_msg(c, vcat(pack_i16(HSV2_PROTOCOL), pack_i16(3), pack_i16(5)))
    expect_n(c, "PROTOCOL")
    send_msg(c, vcat(pack_i16(HSV2_REMOTE_PID), pack_i32(getpid() % Int32)))
    expect_n(c, "REMOTE_PID")
    send_msg(c, vcat(pack_i16(HSV2_CLIENT_TYPE), pack_i16(CLIENT_TYPE_ODBC)))
    expect_n(c, "CLIENT_TYPE")
    if hs_version == CP_VERSION_5
        send_msg(c, vcat(pack_i16(HSV2_64BIT_VARLENA), pack_i16(1)))
        expect_n(c, "64BIT_VARLENA")
    end
    send_msg(c, vcat(pack_i16(HSV2_CLIENT_DONE), [0x00]))  # no ack follows

    # 5. authenticate: 'R' + int32 code; MD5/SHA-256 of salt||password,
    # base64 with trailing '=' stripped.
    t = read_byte(c)
    t == UInt8('N') && (t = read_byte(c))
    if t == UInt8('E')
        throw(SmartWireError("auth: authentication failed: $(read_error_body(c)) (frame 'E')"))
    end
    t == UInt8('R') || throw(SmartWireError("auth: expected 'R' got $t"))
    code = read_i32(c)
    if code == AUTH_KRB5 || code == AUTH_GSS
        # Kerberos-mapped user. Never silently fall back to a supplied
        # password when the server demanded a ticket — and never silently
        # attempt GSSAPI when the caller didn't ask for it.
        if !kerberos
            # #786: NPS sends this code also when the user name does not
            # exist, so the text must not send a mistyped name to Kerberos only.
            throw(SmartWireError("the server asks for Kerberos login for user " *
                "'$user' (authentication code $code). NPS sends this code also " *
                "when the user name does not exist: check the user name, or " *
                "connect with Kerberos (pass kerberos=true to SmartWire.connect())"))
        end
        if code == AUTH_KRB5
            kerberos_sendauth!(c)
        else
            kerberos_gss!(c)
        end
        # Both exchanges consume their own 'R'+AUTH_OK on success; fall
        # through to the shared post-auth drain loop below.
    elseif kerberos
        # Asked for Kerberos, offered a password code: there is no
        # ticket-based path here at all — say so instead of silently
        # trying a password that may not even have been supplied.
        throw(SmartWireError("kerberos=true was requested but the server " *
            "offered password auth code $code for user '$user' — this " *
            "user is not Kerberos-mapped on this appliance"))
    elseif code == AUTH_PASSWORD
        password === nothing && throw(SmartWireError("server requires a password for user '$user'"))
        send_msg(c, vcat(Vector{UInt8}(password), [0x00]))
    elseif code == AUTH_MD5 || code == AUTH_SHA256
        password === nothing && throw(SmartWireError("server requires a password for user '$user'"))
        salt = read_n(c, 2)
        input = vcat(salt, Vector{UInt8}(password))
        digest = code == AUTH_MD5 ? md5(input) : sha256(input)
        b64 = rstrip(base64encode(digest), '=')
        send_msg(c, vcat(Vector{UInt8}(b64), [0x00]))
    elseif code != AUTH_OK
        throw(SmartWireError("unsupported auth code $code"))
    end
    # consume the auth response stream up to ReadyForQuery
    while true
        r = read_byte(c)
        r in (UInt8('R'), UInt8('N'), UInt8('E')) || read_n(c, 8)
        if r == UInt8('R'); read_n(c, 4)
        elseif r == UInt8('K')
            # BackendKeyData: pid and key for the CancelRequest (#188)
            k = read_n(c, 8)
            c.backend_pid = ntoh(reinterpret(Int32, k[1:4])[1])
            c.backend_key = ntoh(reinterpret(Int32, k[5:8])[1])
            c.has_key = true
        elseif r == UInt8('Z'); break
        elseif r == UInt8('E')
            # (#238) Not one partial read: that took only the bytes already
            # buffered, often ONE byte, so a wrong database gave "" and a bad
            # password gave "P". read_error_body reads the whole text in each
            # of its shapes. The database and user name the request, so an
            # empty server reason still says what was refused.
            why = read_error_body(c)
            throw(SmartWireError("authentication failed for user '$user' on database " *
                "'$database': $why" * (why == "the server gave no reason" ?
                " (the database may not exist, or the user has no access to it)" : "")))
        end
    end

    # 6. session bootstrap. (#1024, owner decision) The client version comes
    # FIRST: NPS 11.2 decides from it whether the client can read the JSON,
    # JSONB and JSONPATH types. With no version it refuses a JSON column
    # ("Client does not support JSON datatype"). NPS 7.2 accepts the statement.
    query(c, CLIENT_VERSION_SQL)
    # UTF-8 for frontend-computed text (dbos tuples keep the stored encoding,
    # see the decode paths) + ISO dates.
    query(c, "set nz_encoding to 'utf8'")
    # #488: the only DateStyle statement the driver itself may send.
    run_call(c, "set DateStyle to 'ISO'"; own_datestyle=true)
    c
end

"""
Close the connection. When a statement runs in another task (#188), close
first cancels it and waits until that task has drained the answer to 'Z'. It
sends the CancelRequest again at half of `DRAIN_SECONDS[]` and closes under
the statement only at the full deadline: a close under a running query
restarts an NPS 7.2 system.
"""
function close(c::Connection)
    # (#816) An open stream is drained first, with NO cancel (owner rule).
    # The drain closes the connection itself when the server sends no data
    # for DRAIN_SECONDS.
    st = c.stream
    if st !== nothing && !c.closed
        try
            close(st)
        catch e
            @warn "smartwire: the drain of the open stream before the close failed" exception = e
        end
    end
    t = c.query_task
    if c.running != 0 && t !== nothing && t !== current_task() && !c.closed
        limit = DRAIN_SECONDS[]
        t0 = time()
        cancel(c)
        resent = false
        while c.running != 0 && time() - t0 < limit
            if !resent && time() - t0 >= limit / 2
                resent = true
                cancel(c)
            end
            sleep(0.02)
        end
        if c.running != 0
            @warn "smartwire: the statement in another task did not end " *
                "within $(limit) s after the cancel; closing the connection"
            # Never free the socket under a task that waits on it: that task
            # closes the connection itself when it gets this interrupt.
            c.close_requested = true
            try
                istaskdone(t) || schedule(t, InterruptException(); error=true)
            catch e
                @warn "smartwire: could not interrupt the query task" exception = e
            end
            t1 = time()
            while c.running != 0 && time() - t1 < CANCEL_SECONDS
                sleep(0.02)
            end
        end
    end
    close_now(c)
end

# (#237 review) The stream position of a running statement is lost. Close,
# but send the CancelRequest first: NPS 7.2 restarts when a client closes its
# socket under a running query. cancel() waits until the server has applied it.
function abandon!(c::Connection)
    c.closed && return
    try
        cancel(c; now=true)    # the close follows at once (#1067: no hold)
    catch e
        @warn "smartwire: the CancelRequest before the close failed" exception = e
    end
    close_now(c)
end

function close_now(c::Connection)
    # (#1067, 9.10.1) A drain that ends before its 'Z' sends a held cancel
    # before it closes the socket: NPS 7.2 restarts on a close mid-query.
    c.closed || flush_held!(c)
    c.closed = true
    # (#237) The server rolls back an open transaction when the session ends.
    c.in_tx = false
    c.tx_failed = false
    c.late_abort = false
    c.late_pending = false
    empty!(c.rbuf); c.rpos = 1
    if c.tls != C_NULL
        @ccall "libssl".SSL_free(c.tls::Ptr{Cvoid})::Cvoid
        @ccall "libssl".SSL_CTX_free(c.tls_ctx::Ptr{Cvoid})::Cvoid
        c.tls = C_NULL
    end
    if c.tls_fd >= 0
        ccall(:close, Cint, (Cint,), c.tls_fd)
        c.tls_fd = Cint(-1)
    end
    Base.close(c.sock)
end

# Upgrade the socket to TLS in place via the SYSTEM libssl (direct ccall —
# no packages). Appliances ship self-signed certificates; like every
# reference Netezza client we encrypt without verifying the chain by
# default. configure_tls_ctx! sets the TLS 1.2 floor and security level 1.
# The fd is taken from libuv and switched back to blocking mode — from then
# on ALL I/O goes through SSL_read/SSL_write, never the TCPSocket.
# Treat any certificate in the trust store as a trust ANCHOR, not only a
# self-signed root — required for pinning a non-self-signed appliance leaf.
const X509_V_FLAG_PARTIAL_CHAIN = Culong(0x80000)

# Once per PROCESS, not per connection: a pool opening hundreds of connections
# must not bury the log, but the operator must still be told the channel is
# unauthenticated.
const TLS_WARNED = Ref(false)

function warn_unverified_tls_once()
    TLS_WARNED[] && return nothing
    TLS_WARNED[] = true
    @warn "smartwire: TLS is encrypting this connection but NOT verifying the server " *
          "certificate, so it is not protected against an active man-in-the-middle. " *
          "Fix: ssl_verify=\"ca\" with ssl_root_cert=<pem>, pinning the appliance " *
          "certificate from <data-dir>/security/server-cert.pem."
    return nothing
end

# #179: protocol floor and OpenSSL security level of every TLS context.
# Both appliances refuse TLS 1.0 and 1.1, so the floor is TLS 1.2.
# Security level 1 (not 0): measured in #179, both appliances connect at
# level 1 and 2, and a stock NPS 7.x certificate (RSA 1024, MD5 signature)
# connects at level 1 with ssl_verify="none", because the RSA key reaches the
# level-1 minimum of 1024 bits and an unverified chain has no signature
# check. Level 1 still refuses export suites, keys below 1024 bits and MD5
# MACs. This governs PARAMETER STRENGTH, not whether the certificate is
# checked: ssl_verify decides that (GH #3).
const TLS1_2_VERSION = Clong(0x0303)
const SSL_CTRL_SET_MIN_PROTO_VERSION = Cint(123)
const TLS_SECURITY_LEVEL = Cint(1)

const TLS_FLOOR_FIX = "set enable_tls_v12 = true in postgresql.conf (NPS 7.x) and restart"
# Only a real version refusal names the fix. "wrong version number" and
# "record layer failure" mean the server sent non-TLS bytes after 'S' (a
# plaintext 'E' frame, a proxy, the wrong port), not an old TLS version.
const TLS_VERSION_FAILURE =
    r"protocol version|unsupported protocol|version too low|no protocols available"i
const TLS_NOT_TLS = r"wrong version number|record layer failure|packet length too long|http request"i
const TLS_NOT_TLS_TEXT = "the server answered with non-TLS bytes after accepting TLS; check the host and port"

# Drain the OpenSSL error queue of this thread into one string.
function openssl_error_text()
    parts = String[]
    buf = Vector{UInt8}(undef, 256)
    while true
        code = @ccall "libcrypto".ERR_get_error()::Culong
        code == 0 && break
        @ccall "libcrypto".ERR_error_string_n(code::Culong, buf::Ptr{UInt8}, length(buf)::Csize_t)::Cvoid
        push!(parts, unsafe_string(pointer(buf)))
    end
    return join(parts, "; ")
end

function configure_tls_ctx!(ctx::Ptr{Cvoid})
    @ccall "libssl".SSL_CTX_set_security_level(ctx::Ptr{Cvoid}, TLS_SECURITY_LEVEL::Cint)::Cvoid
    ok = @ccall "libssl".SSL_CTX_ctrl(ctx::Ptr{Cvoid}, SSL_CTRL_SET_MIN_PROTO_VERSION::Cint,
                                      TLS1_2_VERSION::Clong, C_NULL::Ptr{Cvoid})::Clong
    # The caller owns ctx and frees it when this throws (#196).
    if ok != 1
        throw(SmartWireError("cannot set the TLS 1.2 minimum (SSL_CTX_ctrl $ok)"))
    end
    return ctx
end

function upgrade_tls!(c::Connection, ssl_verify::String="none",
                      ssl_root_cert::Union{String,Nothing}=nothing)
    fdr = Ref{Cint}(-1)
    r = ccall(:uv_fileno, Cint, (Ptr{Cvoid}, Ptr{Cint}), c.sock.handle, fdr)
    r == 0 || throw(SmartWireError("cannot obtain socket fd for TLS (uv_fileno $r)"))
    fd = fdr[]
    # libuv keeps fds non-blocking; SSL_read needs blocking semantics here
    F_GETFL = 3; F_SETFL = 4; O_NONBLOCK = 0o4000
    flags = ccall(:fcntl, Cint, (Cint, Cint, Cint), fd, F_GETFL, 0)
    ccall(:fcntl, Cint, (Cint, Cint, Cint), fd, F_SETFL, flags & ~Cint(O_NONBLOCK))

    method = @ccall "libssl".TLS_client_method()::Ptr{Cvoid}
    ctx = @ccall "libssl".SSL_CTX_new(method::Ptr{Cvoid})::Ptr{Cvoid}
    ctx != C_NULL || throw(SmartWireError("SSL_CTX_new failed"))
    # #196: every error after SSL_CTX_new frees what this call created and
    # gives the socket back its non-blocking mode, then rethrows.
    ssl = C_NULL
    try
        # #179: TLS 1.2 floor and security level 1.
        configure_tls_ctx!(ctx)

        mode = lowercase(strip(ssl_verify))
        # Naming a certificate to trust and then not verifying against it is never
        # what anyone means, so a root cert on its own implies "ca".
        if mode == "none" && ssl_root_cert !== nothing
            mode = "ca"
        end
        mode in ("none", "ca", "full") || throw(SmartWireError(
            "ssl_verify must be none, ca or full (got \"$ssl_verify\"). Use \"ca\" with " *
            "ssl_root_cert for a self-signed appliance certificate; \"full\" also checks " *
            "the hostname and cannot pass against a stock appliance certificate."))

        if mode == "none"
            @ccall "libssl".SSL_CTX_set_verify(ctx::Ptr{Cvoid}, 0::Cint, C_NULL::Ptr{Cvoid})::Cvoid
            warn_unverified_tls_once()
        else
            @ccall "libssl".SSL_CTX_set_verify(ctx::Ptr{Cvoid}, 1::Cint, C_NULL::Ptr{Cvoid})::Cvoid
            if ssl_root_cert !== nothing
                ok = @ccall "libssl".SSL_CTX_load_verify_locations(
                    ctx::Ptr{Cvoid}, ssl_root_cert::Cstring, C_NULL::Ptr{Cvoid})::Cint
                ok == 1 || throw(SmartWireError(
                    "ssl_root_cert=\"$ssl_root_cert\" could not be loaded as a PEM " *
                    "certificate (check the path is readable and holds a PEM-encoded " *
                    "X.509 certificate)"))
                # Treat the pinned certificate as a trust ANCHOR in its own right.
                # Appliance certificates are not necessarily self-signed (one measured
                # is a leaf CN=PSPL issued by CN=NTZA, sent with no intermediate), so
                # without this the chain cannot be built to anything trusted.
                param = @ccall "libssl".SSL_CTX_get0_param(ctx::Ptr{Cvoid})::Ptr{Cvoid}
                if param != C_NULL
                    @ccall "libssl".X509_VERIFY_PARAM_set_flags(
                        param::Ptr{Cvoid}, X509_V_FLAG_PARTIAL_CHAIN::Culong)::Cint
                end
            else
                @ccall "libssl".SSL_CTX_set_default_verify_paths(ctx::Ptr{Cvoid})::Cint
            end
            if mode == "full"
                param = @ccall "libssl".SSL_CTX_get0_param(ctx::Ptr{Cvoid})::Ptr{Cvoid}
                if param != C_NULL
                    # An IP must be matched against the iPAddress SAN, a DIFFERENT
                    # call: set1_host only ever compares DNS names.
                    ipok = @ccall "libssl".X509_VERIFY_PARAM_set1_ip_asc(
                        param::Ptr{Cvoid}, c.host::Cstring)::Cint
                    if ipok != 1
                        @ccall "libssl".X509_VERIFY_PARAM_set1_host(
                            param::Ptr{Cvoid}, c.host::Cstring, 0::Csize_t)::Cint
                    end
                end
            end
        end

        ssl = @ccall "libssl".SSL_new(ctx::Ptr{Cvoid})::Ptr{Cvoid}
        ssl != C_NULL || throw(SmartWireError("SSL_new failed"))
        @ccall "libssl".SSL_set_fd(ssl::Ptr{Cvoid}, fd::Cint)::Cint
        rc = @ccall "libssl".SSL_connect(ssl::Ptr{Cvoid})::Cint
        if rc != 1
            err = @ccall "libssl".SSL_get_error(ssl::Ptr{Cvoid}, rc::Cint)::Cint
            reason = openssl_error_text()
            occursin(TLS_NOT_TLS, reason) &&
                throw(SmartWireError("TLS handshake failed: $TLS_NOT_TLS_TEXT ($reason)."))
            if occursin(TLS_VERSION_FAILURE, reason)
                throw(SmartWireError(
                    "TLS handshake failed: the server offers no TLS 1.2 or later ($reason). " *
                    "This driver needs TLS 1.2: on the appliance, $TLS_FLOOR_FIX."))
            end
            if mode != "none"
                vr = @ccall "libssl".SSL_get_verify_result(ssl::Ptr{Cvoid})::Clong
                reasonp = @ccall "libssl".X509_verify_cert_error_string(vr::Clong)::Cstring
                reason = reasonp == C_NULL ? "" : unsafe_string(reasonp)
                throw(SmartWireError(
                    "TLS certificate verification failed for $(c.host) (ssl_verify=$mode): " *
                    "$reason. Appliances ship certificates that no system trust store " *
                    "contains — pass ssl_root_cert pointing at the appliance certificate " *
                    "(copy it from <data-dir>/security/server-cert.pem). A stock appliance " *
                    "certificate has no subjectAltName and is long expired, so neither ca " *
                    "nor full can pass against one until it is rotated."))
            end
            throw(SmartWireError("TLS handshake failed (SSL_get_error $err" *
                                 (isempty(reason) ? ")" : ": $reason)")))
        end
        # #188: from now on the fd is non-blocking, and a TLS wait polls a dup of
        # it, so a wait yields to other tasks and obeys the drain deadline.
        dupfd = ccall(:dup, Cint, (Cint,), fd)
        dupfd >= 0 || throw(SmartWireError("cannot duplicate the socket fd for TLS"))
        ccall(:fcntl, Cint, (Cint, Cint, Cint), fd, F_SETFL, flags | Cint(O_NONBLOCK))
        c.tls_fd = dupfd
        c.tls = ssl
        c.tls_ctx = ctx
    catch
        ssl != C_NULL && @ccall "libssl".SSL_free(ssl::Ptr{Cvoid})::Cvoid
        @ccall "libssl".SSL_CTX_free(ctx::Ptr{Cvoid})::Cvoid
        ccall(:fcntl, Cint, (Cint, Cint, Cint), fd, F_SETFL, flags)
        rethrow()
    end
end

# #134: OpenSSL key-exchange NIDs (obj_mac.h). TLS 1.3 suites report
# NID_kx_any; the key exchange is then always ephemeral.
const NID_KX_RSA = Cint(1037)
const NID_KX_ECDHE = Cint(1038)
const NID_KX_DHE = Cint(1039)
const NID_KX_ECDHE_PSK = Cint(1040)
const NID_KX_DHE_PSK = Cint(1041)
const NID_KX_ANY = Cint(1063)

"""
True when a TLS session with this protocol (`SSL_get_version`) and OpenSSL
key-exchange NID (`SSL_CIPHER_get_kx_nid`) has forward secrecy (#134). TLS
1.3 always has it. Below TLS 1.3 only an ephemeral (EC)DHE key exchange has
it; RSA key exchange (NPS 7.2: `AES256-SHA256`) and plain PSK do not.
"""
forward_secret(protocol::AbstractString, kx_nid::Integer) =
    protocol == "TLSv1.3" ||
    kx_nid in (NID_KX_ECDHE, NID_KX_DHE, NID_KX_ECDHE_PSK, NID_KX_DHE_PSK, NID_KX_ANY)

# #134: runs after SSL_connect and before the first HSV2 user frame, so a
# refusal sends no user name, password or Kerberos token.
function check_forward_secrecy!(c::Connection, required::Bool)
    vp = @ccall "libssl".SSL_get_version(c.tls::Ptr{Cvoid})::Cstring
    protocol = vp == C_NULL ? "" : unsafe_string(vp)
    cipher = @ccall "libssl".SSL_get_current_cipher(c.tls::Ptr{Cvoid})::Ptr{Cvoid}
    kx = Cint(0)
    name = ""
    if cipher != C_NULL
        kx = @ccall "libssl".SSL_CIPHER_get_kx_nid(cipher::Ptr{Cvoid})::Cint
        np = @ccall "libssl".SSL_CIPHER_get_name(cipher::Ptr{Cvoid})::Cstring
        name = np == C_NULL ? "" : unsafe_string(np)
    end
    forward_secret(protocol, kx) && return nothing
    if required
        close(c)
        throw(SmartWireError(
            "TLS session has no forward secrecy (protocol $protocol, cipher $name); " *
            "require_forward_secrecy refuses it, so the connection was closed before " *
            "authentication."))
    end
    @warn "smartwire: TLS session without forward secrecy ($protocol $name): a recorded " *
          "session can be decrypted later with the server's RSA key; set " *
          "require_forward_secrecy to refuse such sessions"
    return nothing
end

# ---- query channel --------------------------------------------------------------

"""
Run a SQL statement → `Result`. Row-returning statements fill `columns`/
`rows`; DDL/DML leave them empty and set `update_count`. Server errors
throw `SmartWireError` (the connection remains usable).

A multi-statement string gives ONE result (#237), by the rule of the C
driver: the result of the LAST statement that returns rows (a SELECT, also
with 0 rows); if no statement returns rows, the result of the last statement.
`update_count` is the TOTAL of the INSERT, UPDATE and DELETE counts of the text
(#635), or -1 when it has none. Use
`query_multi` to read the result of every statement.

Transactions (#237): NPS does not report the transaction state, so the
driver keeps it. After a statement fails inside a transaction, every later
statement throws (SQLSTATE 25P02) and is not sent, until ROLLBACK. COMMIT of
such a transaction sends ROLLBACK in its place and throws ("rolled back, not
committed", SQLSTATE 40000). Empty or blank SQL throws and sends nothing.

COMMIT as SQL text (#253): a COMMIT statement (COMMIT WORK too, also inside a
multi-statement text) that the server answers with the tag ROLLBACK throws
"rolled back, not committed" (SQLSTATE 40000). When the connection is lost
after the COMMIT went out and before its tag, the call throws "commit outcome
unknown" (SQLSTATE 08007): the server may have committed, so check the data
before you run the transaction again. The driver sends nothing more on that
connection. When the COMMIT tag arrived before the loss, the transaction is
committed: a text that is only COMMIT returns, with a warning.

A COMMIT statement whose answer has the tag COMMIT and a NOTICE that contains
"COMMIT ignored" (any case) throws "rolled back, not committed" (SQLSTATE
40000) with the notice text (#282). NPS answers so when the server aborted
the transaction and rolled it back.
"""
function query(c::Connection, sql::String; timeout=nothing)::Result
    results = run_call(c, sql; timeout=timeout)
    isempty(results) && return Result(Tuple{String,Int32}[], Vector{Union{String,Missing}}[], -1)
    # (#635) One call gives ONE count: the TOTAL of its INSERT, UPDATE and
    # DELETE statements (owner rule, as the Go driver). Only those statements
    # have a count (>= 0). Before, it was the count of the last of them, so
    # "insert 3; update 2; select 1" gave 2. With none, -1 stays.
    count = -1
    for r in results
        r.update_count >= 0 && (count = max(count, 0) + r.update_count)
    end
    i = findlast(r -> !isempty(r.columns), results)
    pick = results[something(i, length(results))]
    Result(pick.columns, pick.rows, count)
end

"""
    SmartWire.query_multi(c, sql) -> Vector{Result}

Run a SQL string and return one `Result` per statement, in order (#237).
"SELECT 1 AS a; SELECT 2 AS b" gives two results, each with its own columns.
When statement k fails, it throws a `SmartWireError` whose `results` field
holds the results of statements 1..k-1. The rules of `query` for empty SQL and
failed transactions also apply.
"""
query_multi(c::Connection, sql::String; timeout=nothing)::Vector{Result} = run_call(c, sql; timeout=timeout)

# ---- #816: the row stream ------------------------------------------------------

"Rows in one batch of a stream."
const STREAM_BATCH = 1000
"Full batches that a stream holds ahead of the caller."
const STREAM_DEPTH = 2

const BUSY_MSG = "busy: a row stream (SmartWire.stream) is open on this connection; end it " *
    "first (leave the do-block, read to the end, or close the stream); nothing was sent"
const STREAM_CLOSED_MSG = "the stream was closed before its end; the rows after that point were not read"
const TWO_SETS_MSG = "the SQL text gives more than one row set; SmartWire.stream reads one row " *
    "set only (use query_multi); the rest of the answer was read and dropped"
drain_no_data_msg(c::Connection) = "the stream ended early, and the server sent no " *
    "complete message within drain_timeout ($(c.drain_timeout) s) while the driver read " *
    "the rest of the answer; the driver closed the connection. The server may still run " *
    "the statement, and it rolls back an open transaction of this connection"

const Row = Vector{Union{String,Missing}}

"""
An open row stream of `SmartWire.stream`. Iterate it to get the rows
(`Vector{Union{String,Missing}}`, `missing` = SQL NULL). `columns` holds the
(name, type OID) pairs. `update_count` is the INSERT, UPDATE and DELETE
total after the end, as in `query`. `rows_read` counts the rows that the
driver read from the socket.
"""
mutable struct Stream
    conn::Connection
    ch::Channel{Any}
    task::Union{Task,Nothing}
    columns::Vector{Tuple{String,Int32}}
    batch::Vector{Row}       # filled by the reader task
    cur::Vector{Row}         # read by the caller
    pos::Int
    stop::Bool               # early end: drop the rest
    sets::Int
    state::Symbol            # :open, :done, :closed, :failed
    err::Any
    update_count::Int
    rows_read::Int
end

"""
    SmartWire.stream(c, sql; timeout=nothing) -> Stream
    SmartWire.stream(f, c, sql; timeout=nothing)

(#816) Run a SELECT and read its rows from the socket as the caller takes
them, so memory stays flat for any number of rows. `query` reads the whole
result into memory first. A reader task holds at most $(STREAM_DEPTH) batches of
$(STREAM_BATCH) rows ahead of the caller. Use the do-block form: it ends the stream
when the block ends, also on `return`, `break` out of the loop, or an exception.

```julia
SmartWire.stream(conn, "SELECT id, name FROM big"; timeout=60) do s
    s.columns
    for row in s
        # ...
    end
end
```

- `timeout` (seconds, or `nothing`): the total time that the driver may WAIT
  FOR THE SERVER. The time the caller uses between rows does not count. The
  deadline wakes the socket wait. When it passes, the driver sends a cancel,
  reads the answer to its end, and throws a `SmartWireError` with `sqlstate`
  "57014". The connection stays usable.
- Early end (the block ends, an exception, `close(s)`, `close(conn)`): the
  driver NEVER sends a cancel. It reads the rest of the answer and drops the
  rows, so it never closes the socket in the middle of an answer (NPS 7.2
  restarts, #188). The connection stays usable. The connect option
  `drain_timeout` (default 60 s) limits the time for EACH message of that
  drain; the limit restarts at each message. When it passes, the driver
  closes the connection and throws. The server may then still run the
  statement, and it rolls back an open transaction of the connection. To stop a long statement, use
  `SmartWire.cancel(conn)` or `timeout`.
- Busy: while a stream is open, every other statement on the connection
  throws ("busy") and sends nothing. Without the do-block, call `close(s)` or
  read to the end: a `break` out of a plain `for` loop leaves it open.
- A server error, a lost connection or a protocol error ends the iteration
  with a `SmartWireError` (with `sqlstate`, #817), never with a normal end.
  A read after `close(s)` or `close(conn)` throws too.
- A SQL text that gives two row sets throws at the end (use `query_multi`).
  The stream is for SELECT; run external-table statements with `query`.
"""
function stream(c::Connection, sql::String; timeout=nothing)::Stream
    if timeout !== nothing && !(timeout isa Real && !(timeout isa Bool) &&
                                isfinite(timeout) && timeout > 0)
        throw(SmartWireError("timeout must be a positive number of seconds or nothing, " *
                             "got $(repr(timeout)); nothing was sent"))
    end
    c.closed && throw(SmartWireError("connection is closed"))
    c.stream === nothing || throw(SmartWireError(BUSY_MSG))
    # (#986, contract 7) The query timeout of the connection is the default.
    timeout === nothing && c.query_timeout > 0 && (timeout = c.query_timeout)
    # (Contract 9.6.1) No cancel key: the timeout cannot be enforced.
    timeout !== nothing && !c.has_key && throw(SmartWireError(NO_CANCEL_KEY_MSG * "; nothing was sent"))
    s = Stream(c, Channel{Any}(STREAM_DEPTH), nothing, Tuple{String,Int32}[], Row[], Row[], 1,
               false, 0, :open, nothing, -1, 0)
    c.stream = s
    s.task = @async stream_reader(s, sql, timeout)
    # The first item is the column list. An answer with no row set (INSERT)
    # closes the channel at once: an empty stream.
    first = try
        take!(s.ch)
    catch e
        if e isa InvalidStateException && e.state === :closed
            istaskdone(s.task) || wait(s.task)
            s.state = :done
            return s
        end
        s.state = :failed; s.err = e
        throw(e)
    end
    s.columns = first
    s
end

function stream(f::Function, c::Connection, sql::String; timeout=nothing)
    s = stream(c, sql; timeout=timeout)
    ok = false
    r = try
        v = f(s)
        ok = true
        v
    finally
        if !ok
            # The caller's exception goes on; a drain failure is logged.
            try
                close(s)
            catch e
                @warn "smartwire: the drain after the early end of a stream failed" exception = e
            end
        end
    end
    close(s)
    r
end

# The reader task: runs the statement with the stream as the row sink.
function stream_reader(s::Stream, sql::String, timeout)
    c = s.conn
    try
        # The deadline of the stream starts when this task HOLDS the call
        # lock. Set earlier, it fired in the read of a call that another task
        # still ran on this connection, and cancelled that call.
        arm() = (c.wait_budget = timeout === nothing ? Inf : Float64(timeout);
                 c.wait_mode = s.stop ? 2 : 1)
        results = run_call(c, sql; sink=s, on_lock=arm)
        s.sets > 1 && throw(SmartWireError(TWO_SETS_MSG))
        s.stop || isempty(s.batch) || put!(s.ch, s.batch)
        s.batch = Row[]
        count = -1
        for r in results
            r.update_count >= 0 && (count = max(count, 0) + r.update_count)
        end
        s.update_count = count
        Base.close(s.ch)
    catch e
        # Never a normal end: the caller gets the error at its next read.
        Base.close(s.ch, e isa Exception ? e : ErrorException(string(e)))
    finally
        c.wait_mode = 0
        c.wait_budget = Inf
        c.stream === s && (c.stream = nothing)
    end
end

function stream_columns!(s::Stream, cols)
    s.sets += 1
    if s.sets == 1
        s.stop || put!(s.ch, copy(cols))
    else
        # A second row set: drop it and the rest, then throw at the end.
        s.stop = true
        s.conn.wait_mode == 1 && (s.conn.wait_mode = 2)
    end
end

function stream_row!(s::Stream, row)
    s.rows_read += 1
    s.stop && return
    push!(s.batch, row)
    if length(s.batch) >= STREAM_BATCH
        b = s.batch
        s.batch = Row[]
        put!(s.ch, b)      # blocks while the caller is STREAM_DEPTH batches behind
    end
end

Base.IteratorSize(::Type{Stream}) = Base.SizeUnknown()
Base.eltype(::Type{Stream}) = Row

function Base.iterate(s::Stream, _=nothing)
    while true
        if s.pos <= length(s.cur)
            r = s.cur[s.pos]
            s.pos += 1
            return (r, nothing)
        end
        s.state == :done && return nothing
        s.state == :closed && throw(SmartWireError(STREAM_CLOSED_MSG))
        s.state == :failed && throw(s.err)
        item = try
            take!(s.ch)
        catch e
            if e isa InvalidStateException && e.state === :closed
                istaskdone(s.task) || wait(s.task)
                s.state = :done
                return nothing
            end
            s.state = :failed; s.err = e
            throw(e)
        end
        s.cur = item
        s.pos = 1
    end
end

"""
    close(s::SmartWire.Stream)

(#816) End a stream. Before its end, the driver reads the rest of the answer
and drops it, with NO cancel. It throws when that drain fails (the
connection is then closed). Nothing happens for a stream that has ended.
"""
function Base.close(s::Stream)
    s.state == :open || return nothing
    c = s.conn
    s.stop = true
    s.state = :closed
    s.cur = Row[]; s.pos = 1
    t = s.task
    if c.stream === s && c.wait_mode != 0
        # Switch the reader to the drain deadline, also for a wait that
        # runs now: the drain deadline counts from this moment.
        c.wait_mode = 2
        c.msg_t0 = time()     # the drain limit counts from this moment
        c.in_wait && c.wait_task === t && arm_wait!(c)
    end
    err = nothing
    while true
        try
            take!(s.ch)       # drop; this lets a blocked reader go on
        catch e
            (e isa InvalidStateException && e.state === :closed) || (err = e)
            break
        end
    end
    t === nothing || istaskdone(t) || wait(t)
    # (#1002, decode-error rule) The caller ended the stream before it read
    # the row that the client could not decode: a row never read never
    # raises. The answer was read to 'Z', so the connection is in step. A
    # server error is never dropped here: it has the SQLSTATE of its rule.
    if client_decode_error(err)
        @warn "smartwire: a row after the early end of the stream was not valid " *
              "in its encoding; the caller did not read it" reason = err.msg
        err = nothing
    end
    if err !== nothing
        s.err = err
        throw(err)
    end
    nothing
end

# (#1002) The error of a value that the client could not decode, with no
# server error: SQLSTATE 22021 and no rule of error-rules.json.
client_decode_error(e) = e isa SmartWireError && e.sqlstate == "22021" && e.sqlstate_rule === nothing

close(s::Stream) = Base.close(s)

const ABORTED_MSG = "the transaction is aborted because an earlier statement " *
                    "failed; roll back (SQLSTATE 25P02)"
# (#1067) Why the transaction failed when a late cancel aborted it.
const LATE_ABORT_NOTE = "a cancel reached the server after an earlier statement had ended, " *
    "and the server aborted the transaction"
# (#1067) The server text of a cancelled statement (9.10).
is_cancel_text(t::AbstractString) = (l = lowercase(t);
    occursin("query was cancelled", l) || occursin("transaction block is aborted", l))

# (#237) NPS answers an empty or blank string with EmptyQueryResponse 'I'.
# That is never what the caller meant (an empty variable, a bad split), so
# the driver refuses it and sends nothing.
sql_blank(sql::AbstractString) = all(isspace, sql)

# (#253 review N3) The index after the /* */ comment that starts at b[i],
# or `nothing` when it does not end. Comments nest: NPS accepts
# "/* a /* b */ */" (live on NPS 7.2 and 11.2). Every statement scanner
# (first_keyword_is, statement_heads, scan_code, blank_non_code) uses this one
# grammar.
function block_comment_end(b::AbstractVector{UInt8}, i::Int)
    n = length(b)
    depth = 1
    i += 2
    while depth > 0
        i < n || return nothing
        if b[i] == UInt8('/') && b[i+1] == UInt8('*')
            depth += 1; i += 2
        elseif b[i] == UInt8('*') && b[i+1] == UInt8('/')
            depth -= 1; i += 2
        else
            i += 1
        end
    end
    i
end

# (#944, live on NPS 7.2 and 11.2) The index after the '--' comment that starts
# at b[i]. NPS ends it at the first "\n" or at a bare "\r" ('SELECT 1 AS a --x\r,
# 2 AS b' gives two columns). A scanner that ends it at "\n" only would hide
# code after a "\r" inside the comment, so every scanner uses this one rule.
function line_comment_end(b::AbstractVector{UInt8}, i::Int)
    k = findnext(x -> x == 0x0a || x == 0x0d, b, i)
    k === nothing ? length(b) + 1 : k + 1
end

# (#944) Calls visit(i) for the byte index of each code byte of the SQL text:
# every non-blank byte outside comments. A '...' literal or "..." name counts
# once, at its opening quote. A '--' comment ends at "\r" or "\n", a /* */
# comment nests (NPS reads it so). An unterminated literal, name or block
# comment throws. All delimiters are ASCII, so a scan over the UTF-8 code
# units is exact.
function scan_code(visit, sql::AbstractString)
    b = codeunits(sql)
    n = length(b)
    i = 1
    while i <= n
        ch = b[i]
        if ch == UInt8('\'') || ch == UInt8('"')
            j = i + 1
            while true
                k = findnext(==(ch), b, j)
                if k === nothing
                    kind = ch == UInt8('\'') ? "string literal" : "quoted identifier"
                    throw(SmartWireError("unterminated $kind at offset $(i - 1)"))
                end
                if k < n && b[k + 1] == ch
                    j = k + 2
                    continue
                end
                visit(i)
                i = k + 1
                break
            end
        elseif ch == UInt8('-') && i < n && b[i + 1] == UInt8('-')
            i = line_comment_end(b, i)
        elseif ch == UInt8('/') && i < n && b[i + 1] == UInt8('*')
            e = block_comment_end(b, i)
            e === nothing && throw(SmartWireError("unterminated /* comment at offset $(i - 1)"))
            i = e
        else
            ch in (0x20, 0x09, 0x0a, 0x0b, 0x0c, 0x0d) || visit(i)
            i += 1
        end
    end
    nothing
end

# (#944) The SQL text with each literal, quoted name and comment (nested
# /* */ and '--' to "\r" or "\n") replaced by one blank. A part that does not
# end is left as it is: the caller then reads more as code, never less.
# `datestyle_name` (QUOTED SET NAME, review of #1126, live on NPS 7.2 and
# 11.2): NPS accepts SET "DATESTYLE" and SET "datestyle". So the DATESTYLE
# guard asks for a quoted name whose content (any case, "" is one quote) is
# DATESTYLE to stay as the plain word, not to become a blank.
function blank_non_code(sql::AbstractString; datestyle_name::Bool=false)::String
    b = codeunits(sql)
    n = length(b)
    out = IOBuffer()
    i = 1
    while i <= n
        ch = b[i]
        stop = 0
        if ch == UInt8('\'') || ch == UInt8('"')
            j = i + 1
            while true
                k = findnext(==(ch), b, j)
                k === nothing && break
                if k < n && b[k + 1] == ch
                    j = k + 2
                    continue
                end
                stop = k + 1
                break
            end
        elseif ch == UInt8('-') && i < n && b[i + 1] == UInt8('-')
            stop = line_comment_end(b, i)
        elseif ch == UInt8('/') && i < n && b[i + 1] == UInt8('*')
            e = block_comment_end(b, i)
            e === nothing || (stop = e)
        end
        if stop == 0
            write(out, ch)
            i += 1
        else
            word = datestyle_name && ch == UInt8('"') &&
                lowercase(replace(String(b[i+1:stop-2]), "\"\"" => "\"")) == "datestyle"
            write(out, word ? " DATESTYLE " : " ")
            i = stop
        end
    end
    String(take!(out))
end

# (#237) True when the first keyword of the SQL text, after blanks, ';', --
# comments and /* */ comments, is `kw` (any case). Used only to let ROLLBACK
# through, and to turn COMMIT into ROLLBACK, in a failed transaction: the
# server decides everything else. Port of sw_first_keyword_is of the C driver.
function first_keyword_is(sql::AbstractString, kw::AbstractString)::Bool
    # A scan over the UTF-8 code units: every delimiter and `kw` are ASCII.
    b = codeunits(sql)
    n = length(b)
    i = 1
    while true
        # ';' too: "; ROLLBACK" is an empty statement and then ROLLBACK.
        while i <= n && (b[i] in (0x20, 0x09, 0x0a, 0x0b, 0x0c, 0x0d) || b[i] == UInt8(';'))
            i += 1
        end
        if i < n && b[i] == UInt8('-') && b[i+1] == UInt8('-')
            i = line_comment_end(b, i)     # ends at "\r" or "\n"
        elseif i < n && b[i] == UInt8('/') && b[i+1] == UInt8('*')
            # (#253 review N3) Comments nest, as in statement_heads.
            i = block_comment_end(b, i)
            i === nothing && return false
        else
            break
        end
    end
    k = codeunits(kw)
    m = length(k)
    i + m - 1 <= n || return false
    for j in 1:m
        uppercase(Char(b[i+j-1])) == uppercase(Char(k[j])) || return false
    end
    i + m > n && return true
    nx = b[i+m]
    !(nx == UInt8('_') || UInt8('0') <= nx <= UInt8('9') ||
      UInt8('a') <= nx <= UInt8('z') || UInt8('A') <= nx <= UInt8('Z'))
end

# (#237) One call: the guards, the statement, and the COMMIT rules.
# (#488) The driver reads DATE and TIMESTAMP text in the ISO style only.
# After another DateStyle the reads give wrong values or text, so a SET
# DATESTYLE is refused before anything is sent.
const DATESTYLE_REFUSED = "SET DATESTYLE is refused: the driver reads DATE and " *
    "TIMESTAMP text in the ISO style only, and another DateStyle makes it decode " *
    "dates wrongly (#488); format a date in SQL with TO_CHAR"
const _SET_DATESTYLE = r"(?:\A|;)\s*SET\s+(?:(?:SESSION|LOCAL)\s+)?DATESTYLE(?![A-Za-z0-9_])"i

"""
    sets_datestyle(sql) -> Bool

True when a statement of `sql` is SET [SESSION|LOCAL] DATESTYLE (#488).
Literals, other quoted identifiers and comments are removed first. A quoted
name "DATESTYLE" (any case) counts as the word: NPS accepts it. An
unterminated literal or comment keeps its text, so the check can only refuse
too much.
"""
function sets_datestyle(sql::AbstractString)::Bool
    occursin(r"DATESTYLE"i, sql) || return false
    occursin(_SET_DATESTYLE, blank_non_code(sql; datestyle_name=true))
end

function run_call(c::Connection, sql::String; own_datestyle::Bool=false, sink=nothing,
                  timeout=nothing, on_lock=nothing)::Vector{Result}
    c.closed && throw(SmartWireError("connection is closed"))
    # A stream has its own deadline (it counts only the waits on the server).
    limit = sink === nothing ? check_timeout(c, timeout) : 0.0
    # (#816) The answer of an open stream is on the wire: another statement
    # would read it. Refuse and send nothing.
    st = c.stream
    st !== nothing && st.task !== current_task() && throw(SmartWireError(BUSY_MSG))
    sql_blank(sql) && throw(SmartWireError("empty SQL statement: nothing was sent to the server"))
    !own_datestyle && sets_datestyle(sql) && throw(SmartWireError(DATESTYLE_REFUSED))
    # (#986) Several Tasks may share the connection: one call at a time.
    lock(c.call_lock) do
        on_lock === nothing || on_lock()
        locked_call(c, sql; sink=sink, timeout=limit)
    end
end

# (Contract 6) True when a statement of the SQL text is COMMIT or ROLLBACK (NPS
# 7.2 and 11.2 reject END and ABORT). A text that cannot be split counts as a
# hit when its first keyword is COMMIT or it holds a ROLLBACK word anywhere: the
# check may refuse a text that only mentions the word, never miss a statement.
function tx_end_in_text(sql::AbstractString)::Bool
    occursin(r"commit|rollback"i, sql) || return false
    heads = statement_heads(sql)
    heads === nothing && return first_keyword_is(sql, "COMMIT") ||
        occursin(r"(?<![A-Za-z0-9_])ROLLBACK(?![A-Za-z0-9_])"i, sql)
    any(h -> h in ("COMMIT", "ROLLBACK"), heads)
end

function locked_call(c::Connection, sql::String; sink=nothing, timeout::Real=0)::Vector{Result}
    # The state can change while the call waited for the lock.
    c.closed && throw(SmartWireError("connection is closed"))
    st = c.stream
    st !== nothing && st.task !== current_task() && throw(SmartWireError(BUSY_MSG))
    # (#1067, 9.10.1) A late 'E' of a cancel that crossed the answer of the
    # statement before: read it first, never as the answer of this statement.
    # A short probe (10 ms) lets bytes in the kernel reach the socket buffer.
    c.late_pending && data_within(c, 2 * PROBE_SECONDS) && read_late_error!(c)
    # (Contract 6) Inside SmartWire.transaction the block ends the transaction.
    # A COMMIT or ROLLBACK in the SQL text would end it in the middle, and the
    # rest of the block would run outside the transaction that the caller asked for.
    c.tx_block && tx_end_in_text(sql) &&
        throw(SmartWireError("COMMIT or ROLLBACK in the SQL text inside SmartWire.transaction: the " *
            "block commits or rolls back at its end; nothing was sent"))
    # In a failed transaction the server ignores every statement and still
    # answers with a tag, and it answers COMMIT with "COMMIT" while it rolls
    # back. So refuse the statement here, and make COMMIT a ROLLBACK that
    # throws: nothing may read as committed.
    if c.tx_failed && !first_keyword_is(sql, "ROLLBACK")
        if first_keyword_is(sql, "COMMIT")
            # The ROLLBACK clears late_abort: read the reason first.
            reason = c.late_abort ? LATE_ABORT_NOTE : "a statement in it failed"
            why = internal_rollback!(c)
            why === nothing || throw(SmartWireError("COMMIT refused: the transaction " *
                "failed, and the ROLLBACK sent in its place failed too: $why; " *
                "the connection is closed"))
            throw(SmartWireError("the transaction was rolled back, not committed: " *
                reason * " (SQLSTATE 40000)"))
        end
        throw(SmartWireError(c.late_abort ? ABORTED_MSG * "; " * LATE_ABORT_NOTE : ABORTED_MSG))
    end
    was_tx = c.in_tx
    results, err = run_statement(c, sql; sink=sink, timeout=timeout)
    err === nothing && return results
    srv = c.server_err     # (#817) internal_rollback! below resets it
    timed_out = c.timed_out
    is_commit = first_keyword_is(sql, "COMMIT")
    if !c.closed && srv !== nothing && is_cancel_text(srv) &&
       (is_commit || first_keyword_is(sql, "BEGIN") || first_keyword_is(sql, "ROLLBACK"))
        # (Contract 9.10) A cancel that hits BEGIN, COMMIT or ROLLBACK leaves
        # the transaction state unknown: send ROLLBACK, and report that no
        # transaction is open. The outcome of a COMMIT is not known.
        why = internal_rollback!(c)
        is_commit && (err *= "; " * COMMIT_CANCEL_UNKNOWN)
        err *= why === nothing ? "; the driver sent ROLLBACK, and no transaction is open" :
            "; the ROLLBACK after it failed too ($why); the connection is closed"
    elseif c.in_tx && !c.closed && is_commit
        # The server answered COMMIT itself with an error while the transaction is
        # still open by the tags. NPS ends the transaction there; send ROLLBACK
        # (as JDBC #140 and C #153), so client and server agree that it is over.
        why = internal_rollback!(c)
        err *= why === nothing ? "; the transaction is rolled back" :
            "; the ROLLBACK after it failed too ($why); the connection is closed"
    end
    full = batch_note(c, sql, err, results, was_tx)
    # (Contract 7) The timer of this statement cancelled it: the timeout error.
    timed_out > 0 && throw(SmartWireError(timeout_msg(timed_out) * ": " * full, results, "57014", nothing))
    throw(server_error(full, results, srv))
end

# (9.10) What the caller must know about a COMMIT that a cancel and drain
# ended: appended to the error text. "" when the statement was no COMMIT.
function commit_verdict_note(c::Connection)::String
    v = c.commit_verdict
    v === :rolled_back && return "; the transaction was rolled back, not committed" *
        (c.drain_ignored === nothing ? "" : " (server notice: $(c.drain_ignored))") * " (SQLSTATE 40000)"
    v === :committed && return "; the COMMIT completed before the cancel (tag COMMIT): the " *
        "transaction is committed"
    v === :unknown && return "; " * COMMIT_CANCEL_UNKNOWN
    ""
end

const COMMIT_CANCEL_UNKNOWN = "the outcome of the COMMIT is not known: the cancel reached the " *
    "server during the COMMIT; check the data before you run the transaction again (SQLSTATE 08007)"

# Words that start a statement whose text changes the commit state. A text with
# one of them gets no commit claim (#716).
const TX_WORDS = ("BEGIN", "START", "COMMIT", "ROLLBACK", "ABORT", "END")

# (#716) When statement k of a text fails after statements 1..k-1 ran, the
# message must name k and say what ran. The caller reads the message, not the
# `results` field, and the bare server text hides that rows are already in the
# table (autocommit) or are still open in a transaction.
# The commit state is claimed only when it is certain. "committed" needs
# autocommit before AND after the text and a normal statement error. "not
# committed" needs a transaction that is open or aborted and no COMMIT in the
# text. Everything else (a transaction word in the text, text that cannot be
# split, a closed connection, a server notice about COMMIT) keeps the plain
# error: a wrong "committed" would hide lost data. A failure of statement 1
# keeps its message too, because nothing ran before it.
function batch_note(c::Connection, sql::String, err::String, results::Vector{Result}, was_tx::Bool)::String
    n = length(results)
    n == 0 && return err
    c.closed && return err
    err == XABORT_MSG && return err
    startswith(err, "the server ignored the statement") && return err
    heads = statement_heads(sql)
    heads === nothing && return err
    any(h -> h in TX_WORDS, heads) && return err
    length(heads) > n || return err           # the tags do not match the text
    state = if !was_tx && !c.in_tx && !c.tx_failed
        "committed"
    elseif was_tx && c.in_tx
        c.tx_failed ? "not committed, the transaction is aborted: send ROLLBACK" :
                      "not committed, the transaction is open"
    else
        return err
    end
    rows = sum(r -> r.update_count > 0 ? r.update_count : 0, results)
    string(err, "; statement ", n + 1, " failed; ", n > 1 ? "statements 1-$n" : "statement 1",
           " ran (", rows, rows == 1 ? " row" : " rows", ") and ", n > 1 ? "are " : "is ", state)
end

# (#237) A ROLLBACK the driver sends itself. Returns nothing, or why it failed.
# A failed ROLLBACK leaves the transaction state unknown, so the connection is
# closed. That is safe on NPS 7.2: no statement runs at this point.
function internal_rollback!(c::Connection)
    why = try
        _, err = run_statement(c, "ROLLBACK")
        err
    catch e
        e isa InterruptException && rethrow()
        sprint(showerror, e)
    end
    if why === nothing
        c.in_tx = false; c.tx_failed = false; c.late_abort = false
    else
        c.closed || close_now(c)
    end
    why
end

# One statement on the wire, with the #188 running-statement bookkeeping.
function run_statement(c::Connection, sql::String; sink=nothing, timeout::Real=0)
    c.timed_out = 0.0
    # (Contract 9.6.1) A timeout that the driver cannot enforce fails before
    # the send: it is never left unenforced in silence.
    timeout > 0 && !c.has_key && throw(SmartWireError(NO_CANCEL_KEY_MSG * "; nothing was sent"))
    seq = lock(c.cancel_lock) do
        c.seq += 1
        c.running = c.seq
        c.query_task = current_task()
        c.timeout_seq = 0
        c.seq
    end
    # (Contract 7, 9.6.2) The timer of this run can cancel only this run:
    # cancel(run=seq) checks the number under the cancel lock. The cancel
    # follows the hold rule (9.10.1), so it never crosses a complete answer.
    timer = timeout > 0 ? Timer(_ -> (@async cancel(c; run=seq)), Float64(timeout)) : nothing
    try
        unl_drop!(c)
        local r
        try
            r = run_query(c, sql; sink=sink)
        catch e
            note = unl_cleanup!(c)
            note === nothing || !(e isa SmartWireError) ||
                (e = SmartWireError(e.msg * " (" * note * ")", e.results, e.sqlstate, e.sqlstate_rule))
            # (9.10.1) The held cancel of the timeout crossed the answer:
            # the error is the timeout error.
            e isa SmartWireError && e.msg == LATE_CANCEL_MSG && c.timeout_seq == seq &&
                (e = SmartWireError(timeout_msg(timeout) * ": " * e.msg, e.results, "57014", nothing))
            throw(e)
        end
        # The server ended the statement with the cancel error after the
        # timer of this run asked for the cancel: a timeout.
        r[2] !== nothing && c.timeout_seq == seq && c.server_err !== nothing &&
            is_cancel_text(c.server_err) && (c.timed_out = Float64(timeout))
        # (#862) A statement error does not throw here: it is the second value.
        note = r[2] === nothing ? (unl_drop!(c); nothing) : unl_cleanup!(c)
        return note === nothing ? r : (r[1], string(r[2], " (", note, ")"))
    finally
        timer === nothing || Base.close(timer)
        end_statement(c)
    end
end

const NO_CANCEL_KEY_MSG = "query_timeout is set but the server sent no cancel key, so the " *
    "driver cannot enforce it"
timeout_msg(secs) = "the query timeout of $(trim_float(Float64(secs))) s expired, and the " *
    "driver cancelled the statement (SQLSTATE 57014)"

# (Contract 7) A timeout value: `nothing` (the default of the connection) or
# a finite number of seconds >= 0 (0 = no limit). Anything else throws before
# the send.
function check_timeout(c::Connection, timeout)::Float64
    timeout === nothing && return c.query_timeout
    (timeout isa Real && !(timeout isa Bool) && isfinite(timeout) && timeout >= 0) ||
        throw(SmartWireError("timeout must be a number of seconds (0 = no limit) or nothing, " *
                             "got $(repr(timeout)); nothing was sent"))
    Float64(timeout)
end

"""
    SmartWire.query_timeout(c) -> Float64
    SmartWire.set_query_timeout!(c, seconds)

(#986, contract 7) The default query timeout of the connection in seconds;
0 means no limit. The session setting `query_timeout` sets it at connect. The
keyword `timeout` of `query`, `query_multi`, `execute`, `query_params` and
`stream` replaces it for one call. When a statement runs longer, the driver
sends a CancelRequest and the call throws a `SmartWireError` with `sqlstate`
"57014". The connection stays usable.
"""
query_timeout(c::Connection) = c.query_timeout
function set_query_timeout!(c::Connection, seconds)
    seconds === nothing && throw(SmartWireError("the query timeout must be a number of seconds"))
    c.query_timeout = check_timeout(c, seconds)
end

# ['P'][0xFFFFFFFF marker][sql][NUL] — the simple-query message
query_msg(sql::String) = vcat(UInt8['P', 0xFF, 0xFF, 0xFF, 0xFF], Vector{UInt8}(sql), [0x00])

# Sends one SQL string and reads the answer to 'Z'. Returns (results, err):
# one Result per statement in order (#237), and the first server error or
# nothing. A server error does not throw here: the stream is read to 'Z' first,
# so the connection stays in step, and run_call decides what the caller sees.
function run_query(c::Connection, sql::String; sink=nothing)
    c.tx_tag = nothing
    c.status_tag = nothing     # a statement that fails first has no tag
    c.server_err = nothing
    # (#266 review) A load failure is recorded for the call that had it. The
    # 'Z' branch and the error path below report and clear it. Clear it here
    # too, so that no reason of an earlier call can fail a healthy statement.
    c.ext_refused = nothing
    try
        raw_write(c, query_msg(sql))
    catch
        # A partial send leaves part of the SQL on the wire. No statement runs
        # yet, so the close is safe.
        close_now(c)
        rethrow()
    end

    # (#237) Each CommandComplete 'C' closes one statement (live NPS 7.2 and
    # 11.2: "SELECT 1; SELECT 2" gives P T D C P T D C Z). Before #237 the rows
    # of every statement went into one result under one growing column list.
    results = Result[]
    columns = Tuple{String,Int32}[]
    rows = Vector{Union{String,Missing}}[]
    count = -1
    dbos = nothing          # descriptor is per-statement
    unload_io = nothing
    err = nothing           # the FIRST server error; later ones are consequences
    # (#237 review) True when the stream is at a message boundary: the last
    # message was read whole. A decode error then leaves the stream in step.
    pos_known = true
    done = false            # 'Z' was read: the statement is over
    xabort = false          # (#266) the server sent the 'x' abort
    # (#253) The first word of each statement, the number of tags read, and
    # whether a COMMIT tag arrived: a lost link then has a known outcome.
    heads = statement_heads(sql)
    ntags = 0
    commit_done = false
    # (#282) The text of a "COMMIT ignored" notice since the last tag or error,
    # and the first word of the last tag (a notice can follow its tag).
    ignored = nothing
    last_head = ""
    load_guard = nothing    # (#266) the watchdog of a failed load (load_watchdog)
    # (#953) The first CHAR/VARCHAR value that the client could not decode, as
    # the error text. The loop still reads the answer to 'Z': a cancel or a
    # close under a running query can restart NPS 7.2.
    decode_err = nothing
    decode_keep = 0         # the number of complete results before that value
    # (#1067) saw_cancel: the answer holds the cancel error. late_skip: a
    # late 'E' of an earlier statement can come first; it is not this answer.
    saw_cancel = false
    late_skip = c.late_pending
    c.late_pending = false
    late_e_seen = false
    late_own = nothing
    late_aborted = false    # a late 'E' aborted the transaction before this answer
    late = false

    try
        while true
            c.at_boundary = true
            prefetch_message!(c)
            c.at_boundary = false
            pos_known = false
            r = Char(read_byte(c))
            read_n(c, 4)    # 4-byte marker follows every control byte
            # Every standard message is read whole before it is decoded, so a
            # decode error (or a whole message of a type that does not belong
            # here) leaves the stream at a message boundary.
            body = UInt8[]
            if occursin(r, STANDARD_TYPES)
                body = read_body(c)
                pos_known = true
            end
            # (#1067, 9.10.1) The late 'E' and 'Z' of a cancel that crossed
            # the answer of the statement before: they are not this answer.
            # Never when a cancel went out for this statement: its 'E' is
            # the answer.
            if late_skip
                if r == 'E' && !late_e_seen && is_cancel_text(String(body))
                    late_e_seen = true
                    # A cancel also went out for THIS statement: the 'E' can
                    # be the late one or the answer. The 'Z' below decides.
                    late_own = c.cancel_sent_seq == c.running ? String(strip(split(String(body), '\0')[1])) : nothing
                    c.in_tx && (c.tx_failed = true; c.late_abort = true; late_aborted = true)
                    continue
                elseif r == 'Z' && late_e_seen
                    late_skip = false
                    # The late pair is followed by the answer of this
                    # statement. When nothing follows within 0.5 s and a
                    # cancel went out for this statement, the pair was the
                    # answer: the statement was cancelled.
                    if late_own === nothing || data_within(c, LATE_E_SECONDS)
                        continue
                    end
                    c.late_abort = false
                    late_aborted = false
                    saw_cancel = true
                    c.server_err = late_own
                    err = late_own
                else
                    late_skip = false
                end
            end
            if r == 'Z'     # ReadyForQuery: length (always 0) + empty body
                done = true
                # (#1067) The answer is complete: a held cancel is void. A
                # cancel that went out and crossed the answer gets its late
                # 'E' read here, so the next statement reads its own answer.
                void_held!(c)
                late = !saw_cancel && late_cancel!(c)
                late && err !== nothing && (err = "$err; $LATE_CANCEL_MSG")
                xabort && err === nothing && (err = XABORT_MSG)
                # (#282 review N1) A "COMMIT ignored" notice after the COMMIT tag.
                ignored !== nothing && last_head == "COMMIT" && err === nothing &&
                    (err = commit_ignored_msg(ignored))
                # GH #5: the server is ready again, so the connection is back in
                # sync and a recorded refusal can now be surfaced. (#266) The
                # server text follows the local reason: the caller sees both.
                if c.ext_refused !== nothing
                    why = c.ext_refused
                    c.ext_refused = nothing
                    decode_err === nothing || (why *= "; the client also could not decode a value: $decode_err")
                    throw(SmartWireError(err === nothing ? why : "$why; the server answered: $err"))
                end
                # (#953) The answer is read in full, so the connection is in
                # step. A value that could not be decoded fails the call with
                # SQLSTATE 22021 (character not in repertoire) and no result.
                # A server error stays the main error and keeps its SQLSTATE.
                if decode_err !== nothing
                    err === nothing && throw(SmartWireError(decode_err, Result[], "22021", nothing))
                    err = "$err (the client also could not decode a value: $decode_err)"
                    # The incomplete result set and the later ones are not
                    # results: an error never carries rows that are missing.
                    resize!(results, decode_keep)
                end
                # A statement with rows but no tag still counts (not seen live).
                err === nothing && (!isempty(columns) || !isempty(rows)) &&
                    push!(results, Result(columns, rows, count))
                # (#1067) The statement ended, but the late cancel aborted the
                # transaction: its results are not committed.
                late && err === nothing && throw(SmartWireError(LATE_CANCEL_MSG, Result[], "57014", nothing))
                return (results, err)
            elseif r == 'I'
                # (#237) EmptyQueryResponse. Live NPS 7.2 and 11.2 frame it like
                # every other message: marker, int32 length 1, one NUL byte, then
                # 'Z' follows. The old code returned here and left the body and
                # the 'Z' in the stream, so every later call read the answer of
                # the call before it. It gives no result. (The body is read above.)
            elseif r == 'T' # row descriptor
                columns = Tuple{String,Int32}[]   # (#237) a new statement
                rows = Vector{Union{String,Missing}}[]
                p = 1
                n = (Int(body[p]) << 8) | Int(body[p+1]); p += 2
                for _ in 1:n
                    z = findnext(==(0x00), body, p)
                    name = String(body[p:z-1]); p = z + 1
                    oid = ntoh(reinterpret(Int32, body[p:p+3])[1])
                    p += 4 + 2 + 4 + 1     # oid, typlen, atttypmod, format
                    push!(columns, (name, oid))
                end
                # (#816) A stream gets the columns before the rows.
                sink === nothing || stream_columns!(sink, columns)
            elseif r == 'D' # PG-style row: bitmap (MSB first) + len-prefixed values
                n = length(columns)
                bm = body[1:cld(n, 8)]
                p = length(bm) + 1
                row = Vector{Union{String,Missing}}(missing, n)
                for i in 1:n
                    present = (bm[(i-1)÷8 + 1] >> (7 - (i-1) % 8)) & 0x01
                    present == 0x01 || continue
                    incl = ntoh(reinterpret(Int32, body[p:p+3])[1]); p += 4
                    # On our UTF-8 session every 'D'-format value is UTF-8.
                    # (#1002) Strict: a value that is not UTF-8 is recorded
                    # as decode_err, as in the dbos path below. The loop reads
                    # the answer to 'Z' first and never sends a cancel.
                    v = try
                        # (#1063, 9.11) A JSON, JSONB or JSONPATH value has
                        # the same rule in a text row as in a table row.
                        columns[i][2] in JSON_OIDS ?
                            decode_json(view(body, p:p+incl-5), c.json_enc, i, "a JSON") :
                            strict_utf8(view(body, p:p+incl-5), i, "a text-format")
                    catch de
                        de isa CharDecodeError || rethrow()
                        if decode_err === nothing
                            decode_keep = length(results)
                            decode_err = decode_error_text(de, columns, c.char_enc)
                        end
                        nothing
                    end
                    p += incl - 4
                    v === nothing && (row = nothing; break)
                    row[i] = text_row_value(v, columns[i][2])
                end
                # (#816) A stream hands each row on and keeps none. (#1002)
                # After a value that could not be decoded, drop every row.
                if row !== nothing && decode_err === nothing
                    sink === nothing ? push!(rows, row) : stream_row!(sink, row)
                end
            elseif r == 'X' # dbos tuple descriptor (real-table scans)
                dbos = dbos_parse(body)
            elseif r == 'Y' # dbos data tuple
                dbos === nothing && throw(SmartWireError("'Y' before 'X'"))
                row = try
                    dbos_decode(dbos, body, length(columns), c.char_enc, c.json_enc)
                catch de
                    de isa CharDecodeError || rethrow()
                    if decode_err === nothing
                        decode_keep = length(results)
                        decode_err = decode_error_text(de, columns, c.char_enc)
                    end
                    nothing
                end
                # (#953) After a value that could not be decoded, the rows of
                # this call are incomplete: drop them all, never return a part.
                if row !== nothing && decode_err === nothing
                    sink === nothing ? push!(rows, row) : stream_row!(sink, row)
                end
            elseif r == 'C' # CommandComplete: tag like "INSERT 0 5"
                unl_drop!(c)   # (#862) this statement is complete: its file is a result
                tag = split(String(body), '\0')[1]
                note_tx_tag!(c, tag)
                c.status_tag = String(tag)
                # (#253) Tag k answers statement k of the text. When the
                # text cannot be split, only the first tag of a text that
                # starts with COMMIT is known to answer a COMMIT.
                ntags += 1
                answers_commit = heads === nothing ?
                    (ntags == 1 && first_keyword_is(sql, "COMMIT")) :
                    (ntags <= length(heads) && heads[ntags] == "COMMIT")
                words = split(strip(tag))
                head = isempty(words) ? "" : uppercase(String(words[1]))
                # (#282) A notice binds to the tag of its own statement: the
                # next tag, or (review N1) the COMMIT tag just before it.
                why_ignored = ignored
                ignored = nothing
                if why_ignored !== nothing && head != "COMMIT" && last_head == "COMMIT"
                    err === nothing && (err = commit_ignored_msg(why_ignored))
                    why_ignored = nothing
                end
                last_head = head
                if strip(tag) == ABORT_STATE_TAG
                    # (#237) The server ignored this statement: it must never
                    # read as success. Normally refused before the send
                    # (tx_failed); this catches a failed transaction the driver
                    # did not see.
                    err === nothing && (err = "the server ignored the statement: " * ABORTED_MSG)
                elseif answers_commit && head == "ROLLBACK"
                    # (#253) The server rolled back instead of committing.
                    # The old code recorded the tag as a success. The tag
                    # has ended the transaction (note_tx_tag! above).
                    err === nothing && (err = COMMIT_ROLLBACK_MSG)
                elseif head == "COMMIT" && late_aborted
                    # (#1067, 9.10.1 rule 3) The late 'E' of a cancel came
                    # before this answer: the server aborted the transaction,
                    # so this COMMIT tag is a rollback, never a commit.
                    err === nothing && (err = "the transaction was rolled back, not committed: " *
                                              LATE_ABORT_NOTE * " (SQLSTATE 40000)")
                elseif head == "COMMIT" && why_ignored !== nothing
                    # (#282) Live NPS 7.2 and 11.2: the COMMIT of a transaction
                    # that the server aborted gets the tag COMMIT and the notice
                    # "transaction is aborted, COMMIT ignored; now accepting
                    # queries", and the server rolls back. It never sends the
                    # tag ROLLBACK there. Before, this read as committed when
                    # the driver had not seen the failure.
                    err === nothing && (err = commit_ignored_msg(why_ignored))
                else
                    head == "COMMIT" && (commit_done = true)
                    parts = split(strip(tag))
                    if length(parts) >= 3 && parts[1] == "INSERT"
                        count = something(tryparse(Int, parts[3]), count)
                    elseif length(parts) >= 2 && parts[1] in ("UPDATE", "DELETE")
                        count = something(tryparse(Int, parts[2]), count)
                    end
                    # After an error the server runs nothing more, but a later
                    # result must never pass as part of a failed call.
                    err === nothing && push!(results, Result(columns, rows, count))
                end
                columns = Tuple{String,Int32}[]
                rows = Vector{Union{String,Missing}}[]
                count = -1
                dbos = nothing
            elseif r == 'E'
                # Server error. Keep reading to ReadyForQuery BEFORE the call
                # fails, or the connection desyncs one message per statement.
                # The loop does that.
                emsg = strip(split(String(body), '\0')[1])
                is_cancel_text(emsg) && (saw_cancel = true)    # (#1067)
                # (#817) The first server text: its SQLSTATE goes on the error.
                c.server_err === nothing && (c.server_err = String(emsg))
                err === nothing && (err = String(emsg))
                ignored = nothing                   # (#282) the statement is over
                c.in_tx && (c.tx_failed = true)     # (#237)
                # The failed statement's partial rows are not a result.
                columns = Tuple{String,Int32}[]
                rows = Vector{Union{String,Missing}}[]
                count = -1
            elseif r == 'N'                # notice: body read above
                # (#282) Keep a "COMMIT ignored" notice (any case) for the
                # next tag, with its text for the error.
                t = strip(split(String(body), '\0')[1])
                occursin("commit ignored", lowercase(t)) && (ignored = String(t))
                note_notice!(c, t)     # (#986) SmartWire.notices(c)
            elseif r in ('P', 'L')         # portal / log: body read above
            # ---- external-table data channel (REMOTESOURCE 'odbc') ---------
            elseif r == 'u'
                unload_io = ext_unload_init(c)
            elseif r == 'U'
                unload_io === nothing && throw(SmartWireError("'U' before 'u'"))
                why = ext_unload_data(c, unload_io)
                unload_io = nothing
                if why !== nothing
                    # The error record was read whole: a message boundary.
                    pos_known = true
                    throw(SmartWireError(why))
                end
            elseif r == 'l'
                # (#1067) While the file goes out, a cancel goes out at once.
                c.ext_sending = true
                g = try
                    ext_load_file(c)
                finally
                    c.ext_sending = false
                end
                g === nothing || (load_guard = g)
            elseif r == 'x'
                read_n(c, 4)
                # (#266) The abort was read whole. Read on: the server sends
                # more of the answer itself (live NPS 11.2, after a failed
                # load: the log-file exchange 'e', then 'E' and 'Z'). A throw
                # here sent a cancel, and the drain cannot read 'e', so it
                # closed the socket in the middle of the exchange.
                pos_known = true
                xabort = true
                c.in_tx && (c.tx_failed = true)     # the statement failed
            elseif r == 'e'
                ext_receive_log(c)
            else
                throw(SmartWireError("unexpected message type $(repr(r))"))
            end
        end
    catch e
        # (#816) A stream deadline expired in a socket wait at a message
        # boundary. Mode 2: the drain of an early end got no data for
        # drain_timeout; the owner rule is to close with an error, and never
        # to cancel. Mode 1: the timeout of the stream; cancel, drain to 'Z'
        # and report SQLSTATE 57014, as a query timeout does.
        mode = c.wait_mode
        c.wait_mode = 0
        if e isa WaitTimeout && !c.closed
            c.at_boundary = false
            if e.mode == 2
                close_now(c)
                throw(SmartWireError(drain_no_data_msg(c)))
            end
            recover!(c, sql)
            c.in_tx && (c.tx_failed = true)
            m = "the stream timeout passed while the driver waited for the server; " *
                "the driver cancelled the statement (SQLSTATE 57014)"
            m *= commit_verdict_note(c)
            c.closed && (m *= "; the connection is closed")
            throw(SmartWireError(m, Result[], "57014", nothing))
        end
        # #188: an interrupt (Ctrl-C, or an InterruptException scheduled by a
        # timer) while the driver waits for the next message: cancel and
        # drain, then raise the interrupt. Anywhere else the read position is
        # unknown, so the only safe end is a cancel and a close.
        if e isa InterruptException && !c.closed
            if c.close_requested
                close_now(c)     # close() from another task gave up waiting
            elseif c.at_boundary
                c.at_boundary = false
                recover!(c, sql)
            else
                @warn "smartwire: interrupted in the middle of a server message; closing the connection"
                abandon!(c)
            end
            throw(e)
        end
        # The statement is over, or the connection is already closed: the
        # error is the answer (a refusal recorded at 'Z', #29, a closed link).
        (done || c.closed) && rethrow()
        # (#237 review) A protocol or decode error between the send and 'Z'.
        # Before this guard the driver threw and kept the connection with the
        # rest of the answer unread, so the NEXT call read the answer of this
        # one. NPS 7.2 restarts when a client closes under a running query,
        # so a close always comes after the cancel (rule of Python
        # _recover_stream #188 and C #153).
        msg = e isa SmartWireError ? e.msg : "protocol error: " * sprint(showerror, e)
        if err !== nothing
            # The server already said why the statement failed (an 'E', then
            # EOF or a broken message): its text is the answer, not the
            # protocol error that came after it.
            @warn "smartwire: after the server error, the answer broke off" exception = e
            msg = err
        end
        # (#953) A value that could not be decoded earlier in this call
        # belongs to this error, never to the next call.
        decode_err === nothing || (msg *= " (the client also could not decode a value: $decode_err)")
        # (#266 review) A failed load recorded its local reason: report it with
        # the protocol error, and clear it, so a later call cannot throw it.
        if c.ext_refused !== nothing
            msg = c.ext_refused * "; " * msg
            c.ext_refused = nothing
        end
        if load_guard !== nothing && load_guard.expired[]
            msg *= "; the server did not end the failed load within $(load_guard.secs) s " *
                   "after two cancels"
        end
        rolled_back = false
        if pos_known
            # At a message boundary: cancel, drain to 'Z' within the drain
            # deadline, and keep the connection. recover! closes it when the
            # drain fails, and rolls back a transaction this call opened.
            rolled_back = recover!(c, sql)
        else
            # Inside a message (or the link failed): the position is lost.
            abandon!(c)
        end
        # The statement failed: an open transaction is failed too. A closed
        # session has no transaction (close_now clears the flags).
        c.in_tx && (c.tx_failed = true)
        # As run_call does for a COMMIT: the caller must know that the
        # transaction this call opened is gone.
        rolled_back && (msg *= "; the transaction is rolled back")
        # (9.10) A COMMIT that the cancel and drain ended, on a connection
        # that stays open: say what the drain learned, never "committed"
        # without a clean COMMIT tag.
        !c.closed && err === nothing && pos_known && (msg *= commit_verdict_note(c))
        # (#253) The link is lost (the connection is closed) and the server
        # sent no error. When a COMMIT statement of this text has no tag yet,
        # the server may have committed or not: never claim a rollback. When
        # the COMMIT tag arrived, the transaction is committed.
        if c.closed && err === nothing
            pending = heads === nothing ? (ntags == 0 && first_keyword_is(sql, "COMMIT")) :
                any(k -> heads[k] == "COMMIT", ntags+1:length(heads))
            # (#282 review S3) The server sent "COMMIT ignored" for the COMMIT
            # statement that had no tag yet: it rolled back.
            next_commit = heads === nothing ? (ntags == 0 && first_keyword_is(sql, "COMMIT")) :
                (ntags + 1 <= length(heads) && heads[ntags+1] == "COMMIT")
            if ignored !== nothing && (next_commit || last_head == "COMMIT")
                msg = commit_ignored_msg(ignored) * " ($msg)"
            elseif pending
                msg = COMMIT_UNKNOWN_MSG * " ($msg)"
            elseif commit_done && heads == ["COMMIT"]
                # The text is only COMMIT, and it completed: that is what the
                # caller asked for. The next call says that the connection is
                # closed.
                @warn "smartwire: the connection was lost after the COMMIT completed " *
                      "(tag COMMIT): the transaction is committed; the connection is closed" exception = e
                return (results, nothing)
            elseif commit_done
                msg *= "; the COMMIT in this text completed (tag COMMIT) before the loss, " *
                       "so the transaction is committed"
            end
        end
        c.closed && !endswith(msg, "the connection is closed") &&
            (msg *= "; the connection is closed")
        throw(server_error(msg, Result[], c.server_err))
    finally
        c.at_boundary = false
        unload_io === nothing || Base.close(unload_io)  # never leak on error
        if load_guard !== nothing
            Base.close(load_guard.half); Base.close(load_guard.full)
            c.deadline = 0.0
        end
    end
end

const XABORT_MSG = "external table: cancelled by server (parser abort)"

# (#253) The server answered a COMMIT statement with the tag ROLLBACK.
const COMMIT_ROLLBACK_MSG = "the transaction was rolled back, not committed: the server " *
    "answered COMMIT with the tag ROLLBACK (SQLSTATE 40000)"
# (#282) The server answered COMMIT with the notice "... COMMIT ignored ...".
commit_ignored_msg(notice) = "the transaction was rolled back, not committed: " *
    "the server answered COMMIT with the notice: $notice (SQLSTATE 40000)"
# (#253) The link was lost after the COMMIT went out and before its answer.
const COMMIT_UNKNOWN_MSG = "commit outcome unknown: the connection was lost during COMMIT, " *
    "so the driver cannot know whether the server committed the transaction or rolled it " *
    "back; check the data before you run the transaction again (SQLSTATE 08007)"

"""
    statement_heads(sql) -> Vector{String} or nothing

(#253) The first word of each statement of a SQL text, in upper case and in
order. The body of a procedure, from BEGIN_PROC to END_PROC, is one unit. A statement that starts with something other than a word (a quoted
identifier, a parenthesis) gives "". Empty statements give no entry. Quotes
with doubled-quote escapes, -- comments and nested /* */ comments (NPS
accepts nesting) are skipped, so a ';' in them does not split. Returns
`nothing` for an unterminated quote or comment. All delimiters are ASCII, so
a scan over the UTF-8 code units is exact.
"""
function statement_heads(sql::AbstractString)
    b = codeunits(sql)
    n = length(b)
    heads = String[]
    need = true                       # the next word starts a statement
    i = 1
    isword(x) = x == UInt8('_') || UInt8('0') <= x <= UInt8('9') ||
                UInt8('a') <= x <= UInt8('z') || UInt8('A') <= x <= UInt8('Z')
    while i <= n
        ch = b[i]
        if ch in (0x20, 0x09, 0x0a, 0x0b, 0x0c, 0x0d)
            i += 1
        elseif ch == UInt8(';')
            need = true
            i += 1
        elseif ch == UInt8('-') && i < n && b[i+1] == UInt8('-')
            i = line_comment_end(b, i)     # ends at "\r" or "\n"
        elseif ch == UInt8('/') && i < n && b[i+1] == UInt8('*')
            i = block_comment_end(b, i)
            i === nothing && return nothing
        else
            j = i
            if isword(ch)
                while j <= n && isword(b[j])
                    j += 1
                end
            end
            if need
                push!(heads, uppercase(String(b[i:j-1])))
                need = false
            end
            if j > i
                # (#253 review N2) The body of CREATE PROCEDURE, from
                # BEGIN_PROC to END_PROC, is raw text with its own ';' and
                # quotes: skip it whole, so tag k still answers statement k.
                if uppercase(String(b[i:j-1])) == "BEGIN_PROC"
                    m = match(r"(?i)(?<![A-Za-z0-9_])END_PROC(?![A-Za-z0-9_])", sql, j)
                    m === nothing && return nothing
                    i = m.offset + 8
                else
                    i = j
                end
            elseif ch == UInt8('\'') || ch == UInt8('"')
                j = i + 1
                while true
                    k = findnext(==(ch), b, j)
                    k === nothing && return nothing
                    if k < n && b[k+1] == ch
                        j = k + 2
                        continue
                    end
                    i = k + 1
                    break
                end
            else
                i += 1
            end
        end
    end
    heads
end

# ---- cancel and drain (#188) ----------------------------------------------------

const CANCEL_REQUEST_CODE = 80877102
const CANCEL_SECONDS = 5.0
"Drain deadline after a cancel, in seconds (a test hook; default 10)."
const DRAIN_SECONDS = Ref(10.0)

"""
    SmartWire.cancel(c) -> Bool

Ask the server to stop the statement that runs on `c` in another task (for
example from a `Timer`). It sends the NPS CancelRequest on a new connection
to the connected peer address and waits (at most 5 s) until the server closes
that connection. It returns `false` and sends nothing when no statement runs.
The running `query` then fails with the server error ("Query was cancelled."),
and the connection stays usable.

(#1067, contract 9.10.1) When the complete answer may already be in the
client's buffers, the driver holds the cancel: a cancel that reaches NPS after
the answer aborts an open transaction. It sends the held cancel only when the
answer turns out to be incomplete (a read finds no byte within 5 ms, or 8 MiB
or 1 s of reading, or 30 s pass). When the reader reads the end of the answer,
the held cancel is dropped. `cancel` then returns `true` at once.
"""
function cancel(c::Connection; only::Int=0, now::Bool=false, waits::Bool=false, run::Int=0)::Bool
    # `run` (internal, contract 9.6.2): the cancel of the timeout timer of
    # statement `run`. It does nothing when that statement has ended. Unlike
    # `only`, it follows the hold rule of 9.10.1.
    seq_sent = 0
    action = lock(c.cancel_lock) do
        # `only` (internal): a cancel that the driver itself scheduled for
        # statement `only`. A timer can fire after that statement ended, so
        # the check runs under the lock, with the in-flight count: a cancel
        # for statement N must never stop statement N+1 (#265, #266).
        if c.running == 0 || (only != 0 && c.running != only) ||
           (run != 0 && c.running != run) ||
           c.closed || c.peer === nothing || !c.has_key
            :none
        elseif c.held == c.running
            :held          # one cancel for one statement: it is held already
        elseif c.sending == c.running
            :held          # (9.10.1 rule 5) only one cancel send runs for one statement
        # (#1067) Send at once: a resend or a load watchdog (`only`), a
        # caller that must close (`now`), an external-table load that sends
        # its file, a cancel that already went out for this statement, or a
        # query task that found no byte in a probe (`waits`, see recover!).
        elseif now || only != 0 || c.ext_sending || c.cancel_sent_seq == c.running || waits
            c.inflight += 1
            c.sending = c.running
            c.cancel_sent_seq = c.running
            seq_sent = c.running
            run != 0 && (c.timeout_seq = run)
            :send
        else
            seq = c.running
            run != 0 && (c.timeout_seq = run)
            c.held = seq
            c.held_t0 = time()
            c.held_read = 0.0
            c.held_bytes = c.bytes_read
            # The wall-clock bound: it fires also when the caller has stopped
            # reading (a paused stream).
            c.held_timer = Timer(_ -> (@async release_held!(c, seq)), HOLD_MAX_SECONDS[])
            # The reader is inside a socket read now. That read is the probe:
            # when it gets no byte within 5 ms, the reader waits on the
            # server, and the cancel goes out. A byte that the kernel already
            # holds wakes the read first, so a complete answer is never
            # crossed. (fill_buf! starts this probe for every later read.)
            if c.in_read
                gen = c.read_gen
                Timer(PROBE_SECONDS) do _
                    c.in_read && c.read_gen == gen && (@async release_held!(c, seq))
                end
            end
            :hold
        end
    end
    action === :none && return false
    action === :send || return true
    tracked_send(c, seq_sent)
end

# One cancel send for statement `seq`, with the bookkeeping of the in-flight
# count. (Contract 9.9.3) When the send fails, the statement runs on, and the
# "timeout fired" flag is cleared, so a later error of that statement is never
# reported as a timeout. send_cancel logs the WARNING with the cause.
function tracked_send(c::Connection, seq::Int)::Bool
    sent = false
    try
        sent = send_cancel(c)
        return sent
    finally
        lock(c.cancel_lock) do
            c.inflight -= 1
            c.sending = 0
            sent || (c.timeout_seq == seq && (c.timeout_seq = 0))
        end
    end
end

# ---- #1067 (contract 9.10.1): the held cancel ------------------------------------

"Bytes that the reader may read after a held cancel before it sends it."
const HOLD_MAX_BYTES = 8 * 1024 * 1024
"Seconds of socket reads after a held cancel before the driver sends it."
const HOLD_READ_SECONDS = 1.0
"A read that finds no byte within this time sends the held cancel."
const PROBE_SECONDS = 0.005
"The wall-clock bound of a held cancel (a test hook; default 30 s)."
const HOLD_MAX_SECONDS = Ref(30.0)
"The wait for a late 'E' after a cancel crossed a complete answer."
const LATE_E_SECONDS = 0.5

# Sends the held cancel of statement `seq`, if it is still held and the
# statement still runs. Only one task sends it.
function release_held!(c::Connection, seq::Int)
    go = lock(c.cancel_lock) do
        if c.held == seq && c.running == seq && !c.closed
            c.held = 0
            c.held_timer === nothing || (Base.close(c.held_timer); c.held_timer = nothing)
            c.inflight += 1
            c.sending = seq
            c.cancel_sent_seq = seq
            true
        else
            false
        end
    end
    go || return false
    tracked_send(c, seq)
end

# The reader read the 'Z': the answer is complete, so the held cancel is void.
function void_held!(c::Connection)
    lock(c.cancel_lock) do
        c.held = 0
        c.held_timer === nothing || (Base.close(c.held_timer); c.held_timer = nothing)
    end
    nothing
end

# A close before the 'Z' sends the held cancel first (9.10 step 4).
function flush_held!(c::Connection)
    h = c.held
    h != 0 && h == c.running && release_held!(c, h)
    nothing
end

# True when a byte of the next message arrives within `secs`. It takes no
# byte: a reader reads it later, in order.
function data_within(c::Connection, secs::Real)::Bool
    buffered(c) > 0 && return true
    c.closed && return false
    if c.tls == C_NULL
        bytesavailable(c.sock) > 0 && return true
        secs <= 0 && return false
        t = @async try eof(c.sock) catch; true end
        timedwait(() -> istaskdone(t) || bytesavailable(c.sock) > 0, Float64(secs); pollint=0.005)
        return bytesavailable(c.sock) > 0
    end
    (@ccall "libssl".SSL_pending(c.tls::Ptr{Cvoid})::Cint) > 0 && return true
    c.tls_fd < 0 && return false
    ev = poll_fd(RawFD(c.tls_fd), max(Float64(secs), 0.0); readable=true)
    !ev.timedout
end

const LATE_CANCEL_MSG = "the cancel reached the server after the statement had ended, and the " *
    "server aborted the open transaction (Query was cancelled.); the results of the " *
    "statement are not committed: roll back (SQLSTATE 57014)"

# (#1067, 9.10.1) A cancel went out for the statement that just read its 'Z',
# and the answer had no cancel error: the cancel crossed the complete answer.
# In a transaction the server then sends an extra 'E' and 'Z'. Wait for the
# cancel send to end, then at most 0.5 s for that 'E', and read it with its
# 'Z'. Returns true when a late 'E' was read (the transaction is then failed).
# When nothing came, the next statement looks for it first (late_pending).
function late_cancel!(c::Connection)::Bool
    seq = c.running
    (seq != 0 && c.cancel_sent_seq == seq && c.in_tx && !c.closed) || return false
    t = time() + CANCEL_SECONDS
    while c.inflight > 0 && time() < t
        sleep(0.005)
    end
    if !data_within(c, LATE_E_SECONDS)
        c.late_pending = true
        return false
    end
    read_late_error!(c)
end

# Reads a late 'E' and its 'Z' within the cancel deadline. A failed read
# closes the connection (drain_cancelled! closes the plain socket at the
# deadline): the stream position is then unknown.
function read_late_error!(c::Connection)::Bool
    why = drain_cancelled!(c, CANCEL_SECONDS; resend=false)
    if why !== nothing
        close_now(c)
        throw(SmartWireError("the server sent more after the end of the answer, and the " *
            "driver could not read it: $why; the connection is closed"))
    end
    c.late_pending = false
    c.drain_saw_cancel || return false
    c.in_tx && (c.tx_failed = true; c.late_abort = true)
    true
end

# The 16-byte CancelRequest in plaintext on a new socket. ONE 5 s deadline
# covers the dial and the read to EOF: the server closes the socket after it
# applied the cancel, so a late cancel cannot hit the next statement.
# (#816) INTERNAL, not part of the API and not exported: the number of
# CancelRequests this process sent. Tests read it as SmartWire.CANCELS_SENT.
const CANCELS_SENT = Threads.Atomic{Int}(0)

function send_cancel(c::Connection)::Bool
    Threads.atomic_add!(CANCELS_SENT, 1)
    peer = c.peer
    s = TCPSocket()
    expired = Ref(false)
    timer = Timer(_ -> (expired[] = true; Base.close(s)), CANCEL_SECONDS)
    sent = false
    try
        Sockets.connect(s, peer[1], peer[2])
        write(s, vcat(pack_i32(16), pack_i32(CANCEL_REQUEST_CODE),
                      pack_i32(c.backend_pid), pack_i32(c.backend_key)))
        flush(s)
        sent = true
        read(s)          # to EOF
        expired[] && @warn "smartwire: the cancel connection did not close within $(CANCEL_SECONDS) s"
    catch e
        @warn "smartwire: the CancelRequest failed" exception = e
    finally
        Base.close(timer)
        Base.close(s)
    end
    sent
end

function end_statement(c::Connection)
    lock(c.cancel_lock) do
        c.running = 0
        c.query_task = nothing
        # (#1067) A cancel still held for this statement is void.
        c.held = 0
        c.held_timer === nothing || (Base.close(c.held_timer); c.held_timer = nothing)
    end
    # A cancel sent from another task must finish its EOF read before the
    # next statement starts, or it can stop that statement.
    t = time() + CANCEL_SECONDS
    while c.inflight > 0 && time() < t
        sleep(0.005)
    end
end

const ABORT_STATE_TAG = "*ABORT STATE*"

# Follows the transaction tags in stream order: tx_tag for the #188 drain, and
# (#237) in_tx/tx_failed, so "BEGIN; SELECT 1/0" ends with an open, failed
# transaction. BEGIN WORK, COMMIT WORK and ROLLBACK WORK give the bare tags;
# NPS 7.2 and 11.2 reject START TRANSACTION, END and ABORT (live).
function note_tx_tag!(c::Connection, tag)
    t = strip(String(tag))
    if t == ABORT_STATE_TAG
        c.in_tx = true; c.tx_failed = true
        return
    end
    w = split(t)
    isempty(w) && return
    if w[1] == "BEGIN"
        c.in_tx = true; c.tx_failed = false; c.late_abort = false
    elseif w[1] in ("COMMIT", "ROLLBACK")
        c.in_tx = false; c.tx_failed = false; c.late_abort = false
    end
    w[1] in ("BEGIN", "COMMIT", "ROLLBACK") && (c.tx_tag = String(w[1]))
end

# A transaction is open after the drain when the cancel hit BEGIN after it
# completed, or a COMMIT that did not complete.
rollback_needed(c::Connection, sql::String) =
    c.tx_tag == "BEGIN" ||
    (first_keyword_is(sql, "COMMIT") && !(c.tx_tag in ("COMMIT", "ROLLBACK")))

# Returns true when it sent ROLLBACK and that ROLLBACK ended at 'Z'.
function recover!(c::Connection, sql::String)::Bool
    c.commit_verdict = :none
    c.draining = true
    c.noted_interrupt = false
    rolled_back = false
    try
        # A second Ctrl-C waits until the drain is over: Julia raises it then.
        disable_sigint() do
            # (#1067, 9.10.1) The query task itself asks for the cancel. A
            # probe of 5 ms that takes no byte: with no byte the reader waits
            # on the server and the cancel goes out at once. With a byte the
            # answer may be complete, so the cancel is held and the drain
            # below decides.
            cancel(c; waits=!data_within(c, PROBE_SECONDS))
            why = drain_cancelled!(c, DRAIN_SECONDS[]; resend=true)
            # (#1067) The cancel crossed the complete answer: read the late
            # 'E' of the server, so that the next statement reads its own.
            why === nothing && !c.drain_saw_cancel && late_cancel!(c)
            # (9.10) The drain applies the verdict rules of the main loop to
            # a COMMIT: the tag ROLLBACK or a "COMMIT ignored" notice is a
            # rollback; only a clean COMMIT tag is a commit; all else is
            # unknown. Read it before the ROLLBACK below changes tx_tag.
            c.commit_verdict = !first_keyword_is(sql, "COMMIT") ? :none :
                (c.drain_ignored !== nothing || c.tx_tag == "ROLLBACK") ? :rolled_back :
                (why === nothing && c.tx_tag == "COMMIT") ? :committed : :unknown
            if why === nothing && rollback_needed(c, sql)
                why = drain_cancelled!(c, CANCEL_SECONDS; resend=false, rollback=true)
                rolled_back = why === nothing
            end
            if why !== nothing
                close_now(c)     # close first, at the deadline; then log
                @warn "smartwire: the cancelled statement $why; the connection is closed"
            end
        end
        c.noted_interrupt &&
            @warn "smartwire: a second interrupt arrived during the drain; it was held until the drain ended"
    finally
        c.draining = false
    end
    rolled_back
end

# Reads to 'Z' within ONE absolute deadline. At half the deadline it sends the
# CancelRequest once more (a first cancel can be lost); only the full deadline
# closes. Returns nothing at 'Z', or the reason on the deadline or on a
# protocol error.
function drain_cancelled!(c::Connection, secs::Real; resend::Bool, rollback::Bool=false)
    c.deadline = time() + secs
    expired = Ref(false)
    # plaintext reads end when the socket closes; TLS waits obey c.deadline
    # (#1067) A held cancel goes out before the deadline close.
    timer = Timer(_ -> (expired[] = true; flush_held!(c); c.tls == C_NULL && Base.close(c.sock)), secs)
    c.drain_saw_cancel = false
    c.drain_ignored = nothing
    # (#265) The resend is for THIS statement only. When the timer fires in the
    # same event-loop turn in which 'Z' arrives, the timer task runs first and
    # schedules the cancel task, the query task then ends the statement and
    # starts the next one, and the cancel task runs later. cancel(only=seq)
    # checks the statement number under the lock, so that late task sends
    # nothing.
    seq = c.running
    half = resend ? Timer(_ -> (@async cancel(c; only=seq)), secs / 2) : nothing
    try
        rollback && raw_write(c, query_msg("ROLLBACK"))
        while true
            r = Char(read_byte(c))
            # (CANCEL CLEANUP RULE, review of python-async #1112; PARSER ABORT)
            # A cancelled external-table statement still sends its own
            # frames: 'x' (the parser abort), the log files 'e', and maybe a
            # file request 'l'. The drain reads each with its framing and goes
            # on to 'Z'. Before, it closed the socket at the first of them,
            # in the middle of the answer: on NPS 7.2 that can restart the
            # appliance. A log goes where the main loop puts it (for a load:
            # its work directory, which the load removes only after this
            # drain); a file request gets the EXTAB_ERROR frame (#266).
            if r == 'x'
                read_n(c, 4); read_n(c, 4)
                continue
            elseif r == 'e'
                read_n(c, 4)
                ext_receive_log(c)
                continue
            elseif r == 'l'
                read_n(c, 4)
                ext_drain_load_request(c)
                continue
            end
            occursin(r, STANDARD_TYPES) ||
                throw(SmartWireError("unexpected message type $(repr(r)) while draining"))
            read_n(c, 4)
            # every standard message, 'I' too (length 1, NUL body), has a length
            body = read_body(c)
            r == 'C' && note_tx_tag!(c, split(String(body), '\0')[1])
            # (#237) A cancelled statement inside a transaction aborts it.
            r == 'E' && c.in_tx && (c.tx_failed = true)
            r == 'E' && is_cancel_text(String(body)) && (c.drain_saw_cancel = true)
            if r == 'N'
                # The drain applies the rules of the main loop: a "COMMIT
                # ignored" notice means that the server rolled back (#282).
                t = strip(split(String(body), '\0')[1])
                occursin("commit ignored", lowercase(t)) && (c.drain_ignored = String(t))
                note_notice!(c, t)
            end
            r == 'Z' && (void_held!(c); return nothing)
        end
    catch e
        return expired[] || c.deadline <= time() ? "did not end within $(secs) s" :
            "failed ($(sprint(showerror, e)))"
    finally
        Base.close(timer)
        half === nothing || Base.close(half)
        c.deadline = 0.0
    end
end

"DDL/DML helper: the affected-row count (0 when the tag carries none). For a text with several statements it is the total of the INSERT, UPDATE and DELETE counts (#635)."
execute(c::Connection, sql::String; timeout=nothing) = max(query(c, sql; timeout=timeout).update_count, 0)

"""
Run a query with `?` placeholders bound by injection-safe client-side
interpolation (NPS's simple-query channel has no server-side binds).
Strings are single-quoted with every quote doubled — on NPS a backslash is
a literal character, so quote-doubling is the complete defence.
Placeholders inside string literals, quoted identifiers and comments in
the template are untouched (#80).
"""
query_params(c::Connection, sql::String, params::Vector; timeout=nothing)::Result =
    query(c, render_params(sql, params); timeout=timeout)

"""
Byte indexes of each `?` outside '...' literals, "..." identifiers (both
with doubled-quote escapes), -- comments and /* */ comments (#80). An
unterminated literal, identifier or block comment throws. A /* */ comment
nests, as on NPS (live on 7.2 and 11.2), and a -- comment ends at "\r" or "\n"
(`scan_code`).
"""
function placeholder_positions(sql::AbstractString)::Vector{Int}
    b = codeunits(sql)
    pos = Int[]
    scan_code(sql) do i
        b[i] == UInt8('?') && push!(pos, i)
    end
    pos
end

"Render `?` placeholders as literals (#80); see `placeholder_positions`."
function render_params(sql::String, params::Vector)::String
    b = codeunits(sql)
    out = IOBuffer()
    prev = 1
    p = 0
    for i in placeholder_positions(sql)
        p += 1
        p <= length(params) || throw(SmartWireError("parameter $p not supplied"))
        write(out, view(b, prev:i-1))
        print(out, literal(params[p]))
        prev = i + 1
    end
    write(out, view(b, prev:length(b)))
    p == length(params) ||
        throw(SmartWireError("$(length(params)) parameters supplied but $p placeholders"))
    String(take!(out))
end

literal(::Missing) = "NULL"
literal(::Nothing) = "NULL"
literal(v::Bool) = v ? "true" : "false"
# Numbers render bare with a leading space (#46). Only an Integer or a finite
# AbstractFloat renders bare (#93): NaN and Inf would reach the server as
# identifiers, and string() of other Real types (an Irrational such as pi, a
# Rational 1//3) is not a numeric literal either. Float16/Float32 go through
# Float64 because string(1.5f0) is "1.5f0".
literal(v::Integer) = " " * string(v)
function literal(v::AbstractFloat)
    isfinite(v) || throw(SmartWireError("NaN and infinity have no SQL literal: $v"))
    # #677: NPS reads a bare number as NUMERIC first. A Float64 with 17 digits
    # and a large or small exponent (1.2345678901234567e38, floatmax(),
    # floatmin()) then fails with "make_const: numeric value out of range".
    # The cast sends the shortest round-trip text to the float8 input, which
    # reads it back bit for bit. JDBC does the same (#268/#358). A Float32
    # goes as its exact Float64 value, which a REAL column stores unchanged.
    " CAST('" * string(v isa Union{Float16,Float32} ? Float64(v) : v) * "' AS DOUBLE PRECISION)"
end
literal(v::Real) = throw(SmartWireError(
    "a $(typeof(v)) parameter has no SQL literal; convert it to an Integer, a finite float or a string"))
# The simple-query wire message is the SQL text followed by a single
# trailing NUL, so the appliance reads the query as a NUL-terminated
# string. A parameter value containing '\0' would truncate the rendered
# SQL at that byte -- silently dropping everything after it, including
# the closing quote and any trailing predicate an application relies on
# for authorization. That's a NUL-truncation injection vector, so it is
# refused rather than passed through.
# (#456) Bytes go as a hex literal. Any other collection has no SQL literal:
# string(UInt8[0,255,1]) is Julia text ("UInt8[0x00, ..."), and sending it
# would store wrong data without an error.
literal(v::Vector{UInt8}) = "x'" * bytes2hex(v) * "'"
literal(v::Union{AbstractVector,Tuple,AbstractDict,AbstractSet}) = throw(SmartWireError(
    "a $(typeof(v)) parameter has no SQL literal; send one value, or a Vector{UInt8} for bytes"))
function literal(v)
    s = string(v)
    occursin('\0', s) && throw(SmartWireError("parameter value contains a NUL byte, which would truncate the query on the wire"))
    "'" * replace(s, "'" => "''") * "'"
end

# ---- external tables -------------------------------------------------------------
# The appliance streams table data over THIS socket; the client reads/writes
# the local file named in the SQL's DATAOBJECT clause.

# ---- external-table path containment (GH #5) ---------------------------------

"""
Record a containment refusal without disturbing the wire.

It cannot be thrown where it happens: the external-table channel is
mid-conversation, and abandoning it leaves the connection one message out of phase
for every later statement (the same desync trap as surfacing a server 'E' without
draining to 'Z'). So the refusal is recorded, the protocol carried to its normal
end with the data discarded, and the statement failed once the server is ready
again.
"""
function ext_refuse!(c::Connection, message::String)
    if c.ext_refused === nothing
        c.ext_refused = message        # keep the FIRST reason
    end
    nothing
end

# ---- client paths: one normal form (WINDOWS PATHS, review of rust #1118 and #1126) ----
# Windows can give a path with the verbatim prefix \\?\ (or \\?\UNC\ for a
# share). That form is not a path for SQL text, and it keeps '..' as a name.
no_verbatim(p::AbstractString) =
    startswith(p, "\\\\?\\UNC\\") ? "\\\\" * String(p[9:end]) :
    startswith(p, "\\\\?\\") ? String(p[5:end]) : String(p)
# The real path in its normal form: the prefix goes before the resolve (so
# the resolve removes a '..') and again after it.
norm_real(p::AbstractString) = no_verbatim(realpath(no_verbatim(p)))
# True when two stat results name the same file. An inode of 0 means that the
# file system gave no identity (some Windows file systems), so it never
# proves the same file: the open is refused rather than trusted.
same_file(a, b) = a.inode != 0 && b.inode != 0 && a.device == b.device && a.inode == b.inode

# The separators of a path on this platform (Windows takes both).
is_sep(ch::Char) = ch == '/' || (Sys.iswindows() && ch == '\\')
trim_sep(p::AbstractString) = (q = rstrip(p, Sys.iswindows() ? ['/', '\\'] : ['/']); isempty(q) ? String(p[1:1]) : String(q))
# True when `p` lies below the directory `root` (both in normal form). A
# string prefix alone passes a sibling such as "/allowedevil" for "/allowed".
function path_inside(p::AbstractString, root::AbstractString)
    r = trim_sep(root)
    (startswith(p, r) && ncodeunits(p) > ncodeunits(r)) || return false
    is_sep(r[end]) && return true          # the root "/"
    is_sep(p[nextind(p, lastindex(r))])
end
# A sink for a refused or failed server write: the platform null device, so
# that the protocol goes on and nothing lands on disk.
null_sink() = open(Sys.iswindows() ? "NUL" : "/dev/null", "a")

"""
Resolve a server-supplied exttab path; `nothing` when refused.

Compares CANONICAL paths. A string-prefix test is worthless: it passes "..", an
absolute path, a symlink pointing out, and a sibling directory that merely shares
the prefix ("/allowedevil" vs "/allowed"). The path often does not exist yet (an
unload creates it), so the PARENT is resolved and the file name re-attached.
"""
function checked_ext_path(c::Connection, candidate::AbstractString)
    c.local_data_dir === nothing && return String(candidate)
    root = try
        norm_real(c.local_data_dir)
    catch e
        return ext_refuse!(c, "external-table containment: local_data_dir " *
                              "\"$(c.local_data_dir)\" cannot be resolved: $e")
    end
    # WINDOWS CONTAINMENT (review of #1126): the server path is checked only
    # in its normal form. A \\?\ path keeps '..' as a name, so the prefix goes
    # BEFORE the resolve, and the resolve then removes the '..'.
    candidate = no_verbatim(candidate)
    # #466: a relative name resolves against local_data_dir, not the process
    # working directory. All drivers use the same rule.
    isabspath(candidate) || (candidate = joinpath(root, candidate))
    base = basename(candidate)
    if isempty(base) || base == "." || base == ".."
        return ext_refuse!(c, "external-table path refused: the server asked for " *
                              "\"$candidate\", whose final component is not a file name")
    end
    parent = dirname(candidate)
    resolved = try
        joinpath(norm_real(isempty(parent) ? "." : parent), base)
    catch e
        return ext_refuse!(c, "external-table path refused: the server asked for " *
                              "\"$candidate\", whose directory cannot be resolved: $e")
    end
    rtrim = trim_sep(root)
    if resolved != rtrim && !path_inside(resolved, rtrim)
        return ext_refuse!(c,
            "external-table path refused: the server asked for \"$candidate\", which " *
            "resolves to \"$resolved\", outside the configured local_data_dir " *
            "\"$rtrim\". This is the GH #5 containment check; it fires when an " *
            "appliance (or something impersonating one) names a path outside the allowlist.")
    end
    resolved
end

# (#51) Raised by open_ext_file when the OPENED file breaks the local_data_dir
# rules. Internal: callers turn it into the refusal path.
struct ExtPathRefused <: Exception
    msg::String
end

# The no-follow open flag, or 0 where Julia/the platform has none. A test can
# set EXT_NOFOLLOW_OVERRIDE to force the lstat/fstat fallback.
const EXT_NOFOLLOW_OVERRIDE = Ref{Union{Nothing,Int}}(nothing)
ext_nofollow_flag() =
    EXT_NOFOLLOW_OVERRIDE[] !== nothing ? EXT_NOFOLLOW_OVERRIDE[] :
    isdefined(Base.Filesystem, :JL_O_NOFOLLOW) ? Int(Base.Filesystem.JL_O_NOFOLLOW) : 0

"""
Open a path that checked_ext_path approved. With local_data_dir unset this is
the plain `open` the driver always did. With it set:
  1. open the final component with O_NOFOLLOW (ccall open), so a symlink there
     fails (ELOOP) instead of being followed;
  2. check the OPENED descriptor, not the name: a FIFO is allowed, a regular file
     must have link count 1 (a hard link to an outside file has 2 or more),
     anything else is refused;
  3. for a load, realpath of the name must still be inside the root.
Where there is no O_NOFOLLOW (or on Windows) it does not open blindly: it lstats
the final component and refuses a symlink, opens, and requires the opened handle
to match the name by device and inode.
"""
# #109: open `path` component by component from a descriptor on the real
# local_data_dir, with openat(2) and O_NOFOLLOW for every component. A
# symlink anywhere below the root fails with ELOOP, and an intermediate that
# is not a directory fails with ENOTDIR, so the open can never create a file
# outside the root. Returns (fd, errno), or `nothing` when the path is not a
# plain descendant of the root (the caller then keeps the name-based open and
# the post-open descriptor check).
function ext_walk_openat(c::Connection, path::AbstractString, flags::Integer)
    (Sys.iswindows() || ext_nofollow_flag() == 0) && return nothing
    root = rstrip(realpath(c.local_data_dir), '/')
    prefix = root * "/"
    startswith(path, prefix) || return nothing
    comps = filter(!isempty, split(path[length(prefix)+1:end], '/'))
    (isempty(comps) || any(x -> x == "." || x == "..", comps)) && return nothing
    nf = Cint(ext_nofollow_flag())
    rdonly = Cint(Base.Filesystem.JL_O_RDONLY)
    dfd = ccall(:open, Cint, (Cstring, Cint), isempty(root) ? "/" : root, rdonly | nf)
    dfd < 0 && return (dfd, Libc.errno())
    try
        for comp in comps[1:end-1]
            nfd = ccall(:openat, Cint, (Cint, Cstring, Cint), dfd, comp, rdonly | nf)
            nfd < 0 && return (nfd, Libc.errno())
            ccall(:close, Cint, (Cint,), dfd)
            dfd = nfd
            isdir(stat(Base.Filesystem.File(RawFD(dfd)))) || return (Cint(-1), Libc.ENOTDIR)
        end
        lfd = ccall(:openat, Cint, (Cint, Cstring, Cint, Cint), dfd, comps[end],
                    Cint(flags) | nf, Cint(0o666))
        return (lfd, lfd < 0 ? Libc.errno() : 0)
    finally
        ccall(:close, Cint, (Cint,), dfd)
    end
end

# #656: the refusal for an unload into a file that exists. It names the path
# and the option, so the user knows what to change.
# Its own type: the log writer (#656) tries the next free name on it.
struct ExtExists <: Exception
    msg::String
end
ext_exists_refusal(path) = ExtExists("external-table write refused: the file " *
    "\"$path\" exists, and the driver does not replace an existing file. Remove the " *
    "file, or, for an unload, connect with unload_overwrite=true to replace it")

# #656: open a new file for an unload with O_CREAT|O_EXCL, so the open itself
# fails when the file exists and no check-then-open race can replace one. An
# existing FIFO is accepted: a write to a FIFO destroys no stored data.
# `fifo_taken` (#656 review): for a log, bad or stats name an existing FIFO
# counts as taken, so the caller moves on to the next name.
function ext_open_new(path::AbstractString; fifo_taken::Bool=false)
    if !Sys.iswindows()
        flags = Base.Filesystem.JL_O_WRONLY | Base.Filesystem.JL_O_CREAT | Base.Filesystem.JL_O_EXCL
        fd = ccall(:open, Cint, (Cstring, Cint, Cint), path, Cint(flags), Cint(0o666))
        fd >= 0 && return Base.fdio(fd, true)
        err = Libc.errno()
        err == Libc.EEXIST || throw(SystemError("opening file \"$path\"", err))
    else
        # Windows: libuv open with O_EXCL. It never follows a link and fails
        # when the name exists; Windows has no FIFO to accept here.
        flags = Base.Filesystem.JL_O_WRONLY | Base.Filesystem.JL_O_CREAT | Base.Filesystem.JL_O_EXCL
        try
            return Base.Filesystem.open(path, flags, 0o666)
        catch e
            (e isa Base.IOError && e.code == Base.UV_EEXIST) || rethrow()
            throw(ext_exists_refusal(path))
        end
    end
    fifo_taken && throw(ext_exists_refusal(path))
    ext_open_fifo(path)
end

# #656 (review): a write open of a FIFO blocks until a reader opens the other
# end, so a FIFO with no reader hung the statement. Every write open adds
# O_NONBLOCK: a FIFO with no reader then fails at once with ENXIO, and the
# statement fails at 'Z' with a clear reason. A regular file ignores the flag.
# After the open the flag is cleared, so later writes block as usual.
const EXT_O_NONBLOCK = Sys.iswindows() ? 0 : Int(Base.Filesystem.JL_O_NONBLOCK)
function ext_clear_nonblock(fd::Cint)
    EXT_O_NONBLOCK == 0 && return
    F_GETFL, F_SETFL = Cint(3), Cint(4)          # the same on Linux and macOS
    fl = ccall(:fcntl, Cint, (Cint, Cint), fd, F_GETFL)
    fl < 0 && throw(SystemError("fcntl(F_GETFL)", Libc.errno()))
    ccall(:fcntl, Cint, (Cint, Cint, Cint), fd, F_SETFL, fl & ~Cint(EXT_O_NONBLOCK)) < 0 &&
        throw(SystemError("fcntl(F_SETFL)", Libc.errno()))
    nothing
end
ext_fifo_no_reader(path) = ExtPathRefused("external-table path refused: \"$path\" is a " *
    "FIFO with no reader; start the reader before the statement")

# #656: open an existing name only when it is a FIFO. Append mode never
# empties a file, and the opened handle must be a FIFO, so a swap of the FIFO
# for a regular file between the check and the open destroys nothing.
function ext_open_fifo(path::AbstractString)
    # lstat: a symlink to a FIFO is a link, and the driver never follows one.
    s = try lstat(path) catch; nothing end
    (s !== nothing && ispath_fifo(s)) || throw(ext_exists_refusal(path))
    # O_WRONLY without O_CREAT or O_TRUNC: Julia's "a" mode seeks, which a FIFO
    # refuses (ESPIPE). Windows has no FIFO here, so it never reaches this line.
    # O_NOFOLLOW: a link swapped in after the lstat is never followed.
    fl = Base.Filesystem.JL_O_WRONLY | EXT_O_NONBLOCK | ext_nofollow_flag()
    fd = ccall(:open, Cint, (Cstring, Cint), path, Cint(fl))
    if fd < 0
        err = Libc.errno()
        err == Libc.ENXIO && throw(ext_fifo_no_reader(path))
        err == Libc.ELOOP && throw(ext_link_refusal(path))
        throw(SystemError("opening file \"$path\"", err))
    end
    ext_clear_nonblock(fd)
    io = Base.fdio(fd, true)
    if !ispath_fifo(stat(io))
        Base.close(io)
        throw(ext_exists_refusal(path))
    end
    io
end

ext_link_refusal(path) = ExtPathRefused("external-table path refused: \"$path\" is a " *
    "symbolic link, and the driver never follows a link for a write")

# #656 (coordinator rule): unload_overwrite replaces only a regular file. It
# never follows a symlink, so a server-named link cannot point the write at
# another file. O_NOFOLLOW makes the open fail on a final link (ELOOP), and
# the opened descriptor must be a regular file (then truncated) or a FIFO.
# Without O_NOFOLLOW (Windows), lstat before and after the open must show the
# same non-link file.
function ext_open_replace(path::AbstractString)
    nofollow = Sys.iswindows() ? 0 : ext_nofollow_flag()
    pre = nothing
    io = if nofollow != 0
        flags = Base.Filesystem.JL_O_WRONLY | Base.Filesystem.JL_O_CREAT | nofollow | EXT_O_NONBLOCK
        fd = ccall(:open, Cint, (Cstring, Cint, Cint), path, Cint(flags), Cint(0o666))
        if fd < 0
            err = Libc.errno()
            err == Libc.ELOOP && throw(ext_link_refusal(path))
            err == Libc.ENXIO && throw(ext_fifo_no_reader(path))
            throw(SystemError("opening file \"$path\"", err))
        end
        ext_clear_nonblock(fd)
        Base.fdio(fd, true)
    else
        pre = try (x = lstat(path); ispath(x) ? x : nothing) catch; nothing end
        pre !== nothing && islink(pre) && throw(ext_link_refusal(path))
        open(path, "a")
    end
    try
        st = stat(io)
        if pre !== nothing || nofollow == 0
            post = try lstat(path) catch; nothing end
            (post === nothing || islink(post) || !same_file(post, st)) &&
                throw(ext_link_refusal(path))
        end
        ispath_fifo(st) && return io
        isfile(st) || throw(ExtPathRefused("external-table path refused: \"$path\" is not " *
            "a regular file or a FIFO; the driver replaces only a regular file"))
        truncate(io, 0)
    catch
        Base.close(io)
        rethrow()
    end
    io
end

function open_ext_file(c::Connection, path::AbstractString, write::Bool, check_root::Bool;
                       excl::Bool=false, fifo_taken::Bool=false)
    if c.local_data_dir === nothing
        # #656: an unload creates a new file and refuses an existing one,
        # unless the caller set unload_overwrite. #466: then it replaces the
        # file, because append made a repeated export duplicate the rows.
        write && excl && return ext_open_new(path; fifo_taken=fifo_taken)
        write && return ext_open_replace(path)
        return open(path, "r")
    end
    must_fifo = false
    nofollow = Sys.iswindows() ? 0 : ext_nofollow_flag()
    link_msg = "external-table path refused: \"$path\" is a symbolic link and " *
               "local_data_dir forbids following links"
    pre = nothing
    if nofollow == 0
        pre = try (s = lstat(path); ispath(s) ? s : nothing) catch; nothing end
        pre !== nothing && islink(pre) && throw(ExtPathRefused(link_msg))
        # #656: no O_EXCL here, so refuse an existing name before the open.
        # Append mode below and no truncate in excl mode keep a race harmless.
        if excl && pre !== nothing
            (ispath_fifo(pre) && !fifo_taken) || throw(ext_exists_refusal(path))
            must_fifo = true
        end
    end
    io = if nofollow != 0
        flags = (write ? (Base.Filesystem.JL_O_WRONLY | Base.Filesystem.JL_O_CREAT |
                          EXT_O_NONBLOCK) : Base.Filesystem.JL_O_RDONLY) | nofollow
        # #656: an unload asks for a NEW file. O_EXCL makes the open fail with
        # EEXIST when the name exists, so no existing file is ever replaced.
        excl_flags = excl ? flags | Base.Filesystem.JL_O_EXCL : flags
        # #109: walk from a root descriptor, so a parent directory swapped for
        # a symlink after the check cannot move the O_CREAT outside the root.
        open_with(fl) = begin
            walked = ext_walk_openat(c, path, fl)
            walked === nothing ?
                (ccall(:open, Cint, (Cstring, Cint, Cint), path, Cint(fl), Cint(0o666)), Libc.errno()) :
                walked
        end
        fd, errno = open_with(excl_flags)
        if excl && fd < 0 && errno == Libc.EEXIST
            # The name exists. Only a FIFO may be opened (without O_CREAT, so
            # the open cannot create a file); the descriptor check below
            # requires a FIFO.
            s = try lstat(path) catch; nothing end
            (s !== nothing && ispath_fifo(s) && !fifo_taken) || throw(ext_exists_refusal(path))
            must_fifo = true
            fd, errno = open_with(flags & ~Base.Filesystem.JL_O_CREAT)
        end
        if fd < 0
            errno == Libc.ELOOP && throw(ExtPathRefused(link_msg))
            write && errno == Libc.ENXIO && throw(ext_fifo_no_reader(path))
            throw(SystemError("opening file \"$path\"", errno))
        end
        write && ext_clear_nonblock(fd)
        Base.fdio(fd, true)
    else
        open(path, write ? "a" : "r")
    end
    try
        st = stat(io)
        if nofollow == 0
            post = try (s = lstat(path); ispath(s) ? s : nothing) catch; nothing end
            if post === nothing || islink(post) || post.device != st.device ||
               !same_file(post, st) ||
               (pre !== nothing && !same_file(pre, st))
                throw(ExtPathRefused("external-table path refused: \"$path\" changed " *
                    "between the check and the open (symbolic link or swapped file)"))
            end
        end
        must_fifo && !ispath_fifo(st) && throw(ext_exists_refusal(path))
        if !(ispath_fifo(st) || (isfile(st) && st.nlink == 1))
            throw(ExtPathRefused("external-table path refused: \"$path\" is not a FIFO " *
                "or a regular file with link count 1 (link count $(st.nlink)); " *
                "local_data_dir forbids it"))
        end
        # WINDOWS CONTAINMENT: both sides in the normal form, with the
        # separator of the platform.
        root = trim_sep(norm_real(c.local_data_dir))
        if check_root
            real = norm_real(path)
            path_inside(real, root) || throw(ExtPathRefused(
                "external-table path refused: \"$path\" resolves to \"$real\", outside " *
                "the configured local_data_dir \"$root\""))
        end
        # #98: the parent was checked by name, then opened by name again, so a
        # co-user who swaps an intermediate directory for a symlink between
        # the two steps moves the open outside the root. Check where the
        # OPENED descriptor really is, for writes and loads alike.
        real_fd = ext_fd_path(io)
        if real_fd !== nothing && !path_inside(no_verbatim(real_fd), root)
            throw(ExtPathRefused(
                "external-table path refused: the opened file for \"$path\" is " *
                "\"$real_fd\", outside the configured local_data_dir \"$root\" " *
                "(a directory changed between the check and the open)"))
        end
        # #466: empty the file only after the checks, so a refused file (a
        # hard link) keeps its content.
        # #656: in excl mode the file is new or a FIFO: never empty anything.
        write && !excl && isfile(st) && truncate(io, 0)
    catch
        Base.close(io)
        rethrow()
    end
    io
end
ispath_fifo(st) = (st.mode & 0o170000) == 0o010000

# #98: the real path of an open descriptor, or `nothing` where the platform
# gives no way to ask (Windows and other systems: the name-based checks stay
# the only defence there). Linux: readlink of /proc/self/fd/N. macOS:
# fcntl(F_GETPATH). A test can set EXT_FD_PATH_OVERRIDE to simulate a swap.
const EXT_FD_PATH_OVERRIDE = Ref{Union{Nothing,Function}}(nothing)
function ext_fd_path(io)
    EXT_FD_PATH_OVERRIDE[] !== nothing && return EXT_FD_PATH_OVERRIDE[](io)
    n = Int(Base.cconvert(Cint, fd(io)))
    if Sys.islinux()
        return readlink("/proc/self/fd/$n")
    elseif Sys.isapple()
        buf = zeros(UInt8, 1024)            # MAXPATHLEN
        F_GETPATH = Cint(50)
        r = GC.@preserve buf @ccall fcntl(n::Cint, F_GETPATH::Cint; pointer(buf)::Ptr{UInt8})::Cint
        r == -1 && throw(SystemError("fcntl(F_GETPATH)", Libc.errno()))
        return String(buf[1:something(findfirst(==(0x00), buf), length(buf) + 1) - 1])
    end
    nothing
end

# Unload and log open: a violation goes to the null device, as a containment
# refusal does; the statement fails at ReadyForQuery.
function open_ext_write(c::Connection, target; excl::Bool=false)
    target === nothing && return null_sink()
    try
        return open_ext_file(c, target, true, false; excl=excl)
    catch e
        (e isa ExtPathRefused || e isa ExtExists) || rethrow()
        ext_refuse!(c, e.msg)
        return null_sink()
    end
end

# #656 (owner decision): a log, bad or stats file never replaces a file,
# never appends to one and is never discarded because the name exists. It
# opens exclusive (no symlink follow); when the name exists, it takes the
# first free name of NAME.2, NAME.3, ... Returns (io, name_used).
const EXT_LOG_MAX_TRIES = 1000
# With `stamp` (the #656 unload time-stamp option) the names are NAME, then
# NAME.YYYYMMDD-HHMMSS (local time), then NAME.YYYYMMDD-HHMMSS.2, .3, ...
function open_ext_log(c::Connection, target; stamp::Bool=false)
    target === nothing && return (null_sink(), nothing)
    ts = stamp ? Libc.strftime("%Y%m%d-%H%M%S", time()) : ""
    for k in 1:EXT_LOG_MAX_TRIES
        cand = k == 1 ? target : !stamp ? "$target.$k" :
               k == 2 ? "$target.$ts" : "$target.$ts.$(k - 1)"
        try
            # A log name: a FIFO is taken. A stamped unload: only the
            # original name may be a FIFO (named-pipe unloads stay a feature).
            return (open_ext_file(c, cand, true, false; excl=true,
                                  fifo_taken=!(stamp && k == 1)), cand)
        catch e
            e isa ExtExists && continue
            e isa ExtPathRefused || rethrow()
            ext_refuse!(c, e.msg)
            return (null_sink(), nothing)
        end
    end
    ext_refuse!(c, "no free name for \"$target\" after $EXT_LOG_MAX_TRIES tries")
    (null_sink(), nothing)
end

function ext_unload_init(c::Connection)
    read_n(c, 10); read_n(c, 16)
    # path may arrive NUL-terminated with the NUL counted — strip it
    path = strip(split(String(read_ext_name(c)), '\0')[1])
    if c.load_file !== nothing
        # (Contract 7, review of PR #1110 N1) A bulk load writes no client
        # file. A server that asks for an unload in the load statement gets
        # nothing written: the data goes to the null sink and the load fails
        # at 'Z' (its transaction rolls back).
        ext_refuse!(c, "unload refused: the server asked to write \"$path\" during a load " *
                       "from the driver's own temporary file; that statement writes no client file")
        io = null_sink()
        raw_write(c, UInt8[0, 0, 0, 0])
        return io
    end
    # Refused: keep speaking the protocol -- ack and stream as usual -- but send
    # the bytes to the null device so nothing lands outside the allowlist and no
    # temp litter is left. The statement fails at 'Z'.
    target = checked_ext_path(c, path)
    # #656: an unload refuses an existing file unless unload_overwrite is set.
    # A refusal sends the data to the null device, so no partial file appears,
    # and the statement fails at 'Z' with the reason.
    io = if !c.unload_overwrite && c.unload_timestamp
        # #656 (owner decision): a taken name moves to NAME.YYYYMMDD-HHMMSS,
        # opened exclusive with no symlink follow, and a warning names it.
        (uio, used) = open_ext_log(c, target; stamp=true)
        used !== nothing && used != target &&
            @warn "smartwire: the unload file \"$target\" exists; the data was written to \"$used\""
        uio
    else
        open_ext_write(c, target; excl=!c.unload_overwrite)
    end
    raw_write(c, UInt8[0, 0, 0, 0])   # ack: file open, start sending
    c.unload_overwrite || unl_record!(c, io)
    io
end

# (#862) Remember a file that an unload created by an exclusive create (a
# regular file, not a FIFO, not the null device). The directory that holds it
# is opened from the kernel path of the OPENED file, so a swap of a path
# component later cannot redirect the removal.
function unl_record!(c::Connection, io)
    if Sys.iswindows()
        # Windows: no inode identity and no directory handle, so the driver cannot prove
        # that the name still holds the file that it created. It removes nothing and
        # unl_cleanup! says so.
        isfile(stat(io)) && (c.unl_created = (Cint(-1), basename(string(io.name)), 0, 0, ""))
        return
    end
    try
        st = stat(io)
        isfile(st) || return
        real = ext_fd_path(io)
        real === nothing && return
        real = replace(real, r" \(deleted\)$" => "")
        dirp, name = dirname(real), basename(real)
        isempty(name) && return
        dfd = ccall(:open, Cint, (Cstring, Cint), dirp, Cint(Base.Filesystem.JL_O_RDONLY))
        dfd < 0 && return
        unl_drop!(c)
        c.unl_created = (dfd, name, st.device, st.inode, dirp)
    catch
        nothing
    end
    nothing
end

function unl_drop!(c::Connection)
    u = c.unl_created
    u === nothing || ccall(:close, Cint, (Cint,), u[1])
    c.unl_created = nothing
    nothing
end

# (#862) The statement failed: remove the file that it created, so that the
# caller can run the same unload again. The name is removed only when it
# still points at the created file (device and inode, no link followed). The
# original error stays the error; a failed removal is a WARNING and a note.
# The name is looked up in the directory that holds the file, through its
# descriptor (/proc/self/fd/N), never through a path a swapped parent could
# redirect. Residual limit: between the check and the unlink another process
# with write access to that directory can swap the name; POSIX has no unlink
# by inode. Returns a note when the removal failed.
function unl_cleanup!(c::Connection)
    u = c.unl_created
    u === nothing && return nothing
    dfd, name, dev, ino, dirp = u
    if Sys.iswindows()
        unl_drop!(c)
        note = "the driver cannot remove the partial unload file \"$name\" on Windows; remove it before you run the unload again"
        @warn "smartwire: $note"
        return note
    end
    note = nothing
    path = Sys.islinux() ? "/proc/self/fd/$dfd/$name" : joinpath(dirp, name)   # no /proc: by name
    try
        st = lstat(path)
        if ispath(st) && isfile(st) && !islink(st) && st.device == dev && st.inode == ino
            rm(path)
        end
    catch e
        if !(e isa Base.IOError && e.code == Base.UV_ENOENT) && !(e isa SystemError && e.errnum == Libc.ENOENT)
            note = "the driver could not remove the partial unload file \"$name\": $(sprint(showerror, e))"
            @warn "smartwire: $note"
        end
    finally
        unl_drop!(c)
    end
    note
end

# Write all of `data` to a client file. Returns `nothing`, or the reason of
# the failure. An IOStream write that fails (disk full) returns a short count
# and does not throw, so the count is checked: a lost block must never read
# as a written file.
function ext_write_all(io, data)::Union{Nothing,String}
    nw = try
        write(io, data)
    catch e
        e isa InterruptException && rethrow()
        return sprint(showerror, e)
    end
    nw == length(data) ? nothing : "only $nw of $(length(data)) bytes were written"
end

function ext_unload_data(c::Connection, io)
    read_n(c, 4)                       # leading pad, per reference impl
    lost = nothing
    try
        while true
            status = read_i32(c)
            if status == EXTAB_DATA
                data = read_n(c, read_i32(c))
                if lost === nothing && (why = ext_write_all(io, data)) !== nothing
                    # The file is incomplete: read the rest of the stream to
                    # DONE (a message boundary) and fail the statement then.
                    lost = "external table unload failed: the client file could not be written: $why"
                    try Base.close(io) catch end
                    io = null_sink()
                end
            elseif status == EXTAB_DONE
                return lost
            elseif status == EXTAB_ERROR
                # (two u16-length-prefixed strings: message + object). The
                # old l1 parse used only the FIRST byte of the u16 and OR'd a
                # constant 0: length 300 (0x012C) computed as 256, truncating
                # the message and leaving 44 bytes on the socket — every
                # later statement then desynced.
                a = read_n(c, 2); l1 = (Int(a[1]) << 8) | Int(a[2])
                emsg = String(read_n(c, l1))
                b = read_n(c, 2); l2 = (Int(b[1]) << 8) | Int(b[2])
                eobj = String(read_n(c, l2))
                # Returned, not thrown: run_query knows that the record was
                # read whole, so the stream is at a message boundary.
                return "external table unload failed: $emsg ($eobj)"
            else
                return lost            # unknown status ends the stream
            end
        end
    finally
        Base.close(io)
    end
end

# (#115) Server-sent NUL-terminated external-table name, capped like the
# Rust, C and JDBC drivers (#95). Past the cap the message is malformed:
# close the connection, because the stream position is lost.
function read_ext_cname(c::Connection)
    name = UInt8[]
    while (b = read_byte(c)) != 0x00
        push!(name, b)
        if length(name) >= MAX_EXT_NAME
            # (#237 review) No close here: run_query cancels first, then
            # closes (a bare close under a running query restarts NPS 7.2).
            throw(SmartWireError("malformed server message: external table file name longer than $MAX_EXT_NAME bytes; the connection is closed"))
        end
    end
    name
end

function ext_load_file(c::Connection)
    read_n(c, 4)                       # fixed pad
    name = read_ext_cname(c)
    read_n(c, 4)                       # host version
    raw_write(c, pack_i32(1))          # client version = 1
    read_n(c, 4)                       # format (unused)
    block = read_i32(c)
    # (#44) The server picks the block size. 0 or a negative value never
    # reaches EOF, and a huge one drives a huge read. Same range as the C
    # driver: 1..16 MiB. The version exchange is done, so answer EXTAB_ERROR.
    if !(1 <= block <= EXT_MAX_BLOCK_SIZE)
        return ext_load_fail(c, SmartWireError("invalid block size $block from the server " *
                                               "(must be 1..$EXT_MAX_BLOCK_SIZE)"))
    end
    fname = String(copy(name))
    # (Contract 7, review of PR #1110 N1) During a bulk load the server may
    # read only the load's own temporary file. Any other name is refused with
    # the EXTAB_ERROR frame, also when local_data_dir is not set: a server
    # must not read other client files through the load helper. The compare
    # is on the normal real path (no \\?\ prefix on either side).
    own = c.load_file !== nothing
    if own
        try_norm(fname) == c.load_file || return ext_load_fail(c, SmartWireError(
            "external-table path refused: the load sent only its own temporary file " *
            "\"$(c.load_file)\", and the server asked for \"$fname\""))
    end
    load_from = own ? c.load_file : checked_ext_path(c, fname)
    if load_from === nothing
        # A refusal is answered with EXTAB_ERROR, never DONE (DONE reads as an
        # empty file). The frame carries no detail (#51, #266): the resolved
        # path, the root or errno text would let a server probe the client's
        # file system. The detail stays in the local error.
        detail = c.ext_refused === nothing ? "refused" : c.ext_refused
        c.ext_refused = nothing
        return ext_load_fail(c, SmartWireError(detail))
    end
    # (#29) A file that cannot be opened or read must be answered with
    # EXTAB_ERROR, or the server waits for ever. See ext_load_fail.
    io = try
        # The load's own file lies in its private 0700 directory: no
        # containment walk is needed for it (and none exists off Linux).
        own ? open(load_from, "r") : open_ext_file(c, load_from, false, true)
    catch e
        e isa ExtPathRefused && return ext_load_fail(c, SmartWireError(e.msg))
        e isa Union{SystemError,Base.IOError} || rethrow()
        return ext_load_fail(c, e)
    end
    try
        while true
            data = try
                read(io, block)
            catch e
                e isa Union{SystemError,Base.IOError} || rethrow()
                return ext_load_fail(c, e)
            end
            if !isempty(data)
                raw_write(c, vcat(pack_i32(EXTAB_DATA), pack_i32(length(data)), data))
            end
            length(data) < block && break   # short block = EOF
        end
    finally
        Base.close(io)
    end
    raw_write(c, pack_i32(EXTAB_DONE))
    # (Contract 7) The load checks that the server read its whole file.
    own && (c.load_served = true)
    nothing
end

# A file request that arrives while the driver drains a cancelled statement:
# read it whole and answer with the EXTAB_ERROR frame (#266), so the server
# ends the statement and the drain reads on to 'Z'. No file is sent.
function ext_drain_load_request(c::Connection)
    read_n(c, 4)                       # fixed pad
    read_ext_cname(c)
    read_n(c, 4)                       # host version
    raw_write(c, pack_i32(1))          # client version = 1
    read_n(c, 4)                       # format
    read_n(c, 4)                       # block size
    raw_write(c, EXT_LOAD_ERROR_FRAME)
    nothing
end

# The normal real path, or `nothing` when the path cannot be resolved.
try_norm(p::AbstractString) = try norm_real(p) catch; nothing end

# (#266) The EXTAB_ERROR answer to a load request: 12 bytes, the int32
# status and two strings of 2 bytes, each with an int16 length. Observed on
# live NPS 11.2 (raw wire capture, the frames and answers are in issue #292):
# - Every frame longer than 12 bytes: the server took exactly 12 bytes, sent
#   'x', the log file 'e', 'E' and 'Z', and then read byte 13 as a new
#   command ("FATAL 1: Socket command type g unknown") and closed. The old
#   frame (status + message + file name) was such a frame.
# - This frame: 'x', 'e', 'E' "Transaction rolled back by client", 'Z', and
#   the session stayed usable. Also on NPS 7.2 (test/extab_load_fail_266_e2e.jl).
# - 12 zero bytes, and a 10-byte frame: the server sent nothing for 20 s.
# How the server parses the 8 bytes after the status is not known. The
# server never shows the two strings: the local reason stays local.
const EXT_LOAD_ERROR_FRAME = vcat(pack_i32(EXTAB_ERROR), pack_i16(2), Vector{UInt8}("ER"),
                                  pack_i16(2), Vector{UInt8}("OR"))

# (#29, #266) Answer the server's load request with EXTAB_ERROR. Never sends
# DONE: that reads as an empty file. Records the local reason (surfaced at
# 'Z' with the server text) and returns: run_query then reads the rest of the
# answer with the normal framing ('x', the log-file exchange 'e', 'E', 'Z'),
# so the connection stays in step and open. A close here would come while the
# server still runs the statement, and that restarts NPS 7.2 (#188).
# Returns a timer: when the server does not reach 'Z' within the drain
# deadline, it sends a CancelRequest for this statement only. run_query
# closes the timer at the end of the statement.
function ext_load_fail(c::Connection, e)
    msg = e isa SystemError ? "$(e.prefix): $(Libc.strerror(e.errnum))" :
          e isa SmartWireError ? e.msg : sprint(showerror, e)
    ext_refuse!(c, "external table load failed: $msg")
    raw_write(c, EXT_LOAD_ERROR_FRAME)
    seq = c.running
    seq == 0 && return nothing
    load_watchdog(c, seq)
end

# (#266 review) After the EXTAB_ERROR frame the server must end the statement
# itself. When it does not, escalate as recover! does (#188): a CancelRequest
# at half of the drain deadline, another at the full deadline, and only then
# the close. TLS waits obey c.deadline; a plaintext read ends when the socket
# closes. Every step is for statement `seq` only: when the statement ended,
# the late task sends nothing and closes nothing (#265).
function load_watchdog(c::Connection, seq::Int)
    secs = DRAIN_SECONDS[]
    expired = Ref(false)
    c.deadline = time() + secs
    half = Timer(_ -> (@async cancel(c; only=seq)), secs / 2)
    full = Timer(secs) do _
        @async begin
            cancel(c; only=seq)
            # No yield between this check and the close.
            if c.running == seq && !c.closed
                expired[] = true
                @warn "smartwire: the server did not end the failed external-table load " *
                      "within $(secs) s after two cancels; closing the connection"
                c.tls == C_NULL && Base.close(c.sock)
            end
        end
    end
    (half=half, full=full, expired=expired, secs=secs)
end

function ext_receive_log(c::Connection)
    dir = strip(split(String(read_ext_name(c)), '\0')[1])  # NUL counted
    name = read_ext_cname(c)
    t = read_i32(c)
    suffix = t == 1 ? ".nzlog" : t == 2 ? ".nzbad" : t == 3 ? ".nzstats" : ".log"
    # A refusal must NOT return early: the log stream is already in flight and
    # abandoning it mid-message desyncs the connection. Drain to the terminator
    # either way and write nothing.
    log_path = joinpath(dir, String(name) * suffix)
    io = c.load_dir !== nothing ? load_log_open(c, log_path) : ext_log_open(c, log_path)
    # (CANCEL CLEANUP RULE, #513) A log problem is never an error: a write
    # that fails (disk full, the directory gone) sends the rest of the log to
    # the null sink with a WARNING, and the read goes on to the end of the
    # stream, so the statement still reads to 'Z'.
    try
        while true
            n = read_i32(c)
            n == 0 && break            # zero length = end of file stream
            data = read_n(c, n)
            why = ext_write_all(io, data)
            if why !== nothing
                @warn "smartwire: the server's log file \"$log_path\" could not be written: " *
                      "$why; the rest of the log is discarded"
                try Base.close(io) catch end
                io = null_sink()
            end
        end
    finally
        try
            Base.close(io)
        catch e
            @warn "smartwire: the server's log file \"$log_path\" could not be closed: $(sprint(showerror, e))"
        end
    end
end

# (Contract 7, review of PR #1110 N1; LOCAL_DATA_DIR LOGS OFF LINUX, review of
# jdbc #1117) During a bulk load the server writes its log files only into
# the load's private work directory (the LOGDIR of the INSERT). A path whose
# directory is another one is refused: its data goes to the null sink and
# the load fails at 'Z'. The file is created in the work directory that the
# load just made (mode 0700) with an exclusive create, which never follows a
# link, on every platform: no local_data_dir walk is involved, so the log is
# written on Windows and macOS too. A taken name moves to NAME.2, NAME.3, ...
# A create that fails is a WARNING and the null sink: never an error.
function load_log_open(c::Connection, log_path::AbstractString)
    base = basename(log_path)
    parent = dirname(log_path)
    ok = !isempty(base) && base != "." && base != ".." &&
         try_norm(isempty(parent) ? "." : parent) == c.load_dir
    if !ok
        ext_refuse!(c, "external table: the server asked to write the log file \"$log_path\" " *
                       "outside the work directory of the load; the driver refuses it")
        return null_sink()
    end
    flags = Base.Filesystem.JL_O_WRONLY | Base.Filesystem.JL_O_CREAT | Base.Filesystem.JL_O_EXCL
    for k in 1:EXT_LOG_MAX_TRIES
        path = joinpath(c.load_dir, k == 1 ? base : "$base.$k")
        try
            return Base.Filesystem.open(path, flags, 0o600)
        catch e
            e isa Base.IOError && e.code == Base.UV_EEXIST && continue
            @warn "smartwire: the server's log file \"$path\" of the load could not be created: " *
                  "$(sprint(showerror, e)); the log is discarded"
            return null_sink()
        end
    end
    @warn "smartwire: no free name for the server's log file \"$log_path\"; the log is discarded"
    null_sink()
end

# The open of a server log file outside a bulk load (#522, #656).
function ext_log_open(c::Connection, log_path::AbstractString)
    # (#522) With local_data_dir set, the server's log directory (/tmp by
    # default) lies outside it. Containment would refuse it and fail a load
    # that the server had already committed, so a retry would load the rows
    # twice. Write the same base name INSIDE local_data_dir instead. A log file
    # is a courtesy: when it cannot be written, skip it with a warning and never
    # fail the load (the Go #333 rule).
    c.local_data_dir === nothing || (log_path = joinpath(c.local_data_dir, basename(log_path)))
    prev_refused = c.ext_refused
    log_to = checked_ext_path(c, log_path)
    io = try
        # #656: the server names the log file, so it opens exclusive: it never
        # replaces a file and never follows a final symlink. When the name
        # exists, the log goes to a fresh name, and the warning names it.
        (lio, used) = open_ext_log(c, log_to)
        used !== nothing && used != log_to &&
            @warn "smartwire: the server's log file \"$log_to\" exists; the log was written to \"$used\""
        lio
    catch e
        # An open that fails (a directory with that name, no rights): the log
        # stream is in flight, so drain it into the null device below.
        c.ext_refused = prev_refused
        @warn "smartwire: the server's log file \"$log_path\" was not written: $(sprint(showerror, e))"
        null_sink()
    end
    if c.ext_refused !== prev_refused
        why = c.ext_refused
        c.ext_refused = prev_refused          # a log problem must not fail the load
        @warn "smartwire: the server's log file \"$log_path\" was not written: $why"
    end
    io
end

# ---- dbos tuple decoding -----------------------------------------------------------
# DBOS is the appliance's storage/execution engine. Its tuples are
# LITTLE-endian (unlike the big-endian envelope): fixed-size fields at byte
# offsets from record start; variable-size fields appended after
# fixed_fields_size, each prefixed with a little-endian u16 that INCLUDES
# its own two bytes, padded to even length. Null bitmap at record offset 2,
# bit k = PHYSICAL field k, LSB-first per byte. CHAR/VARCHAR carry the
# STORED encoding (usually LATIN9) regardless of session nz_encoding; the
# connect option char_varchar_encoding selects the decoder (#953). N-types
# and JSON are UTF-8.

struct DbosDesc
    nulls_allowed::Int32
    fixed_fields_size::Int
    num_fields::Int
    ftype::Vector{Int32}
    fsize::Vector{Int32}
    foffset::Vector{Int32}
    fphys::Vector{Int32}
    ffixed::Vector{Bool}
end

be32(b, o) = ntoh(reinterpret(Int32, b[o+1:o+4])[1])   # o is 0-based
le16(b, o) = Int(b[o+1]) | (Int(b[o+2]) << 8)
le32(b, o) = ltoh(reinterpret(Int32, b[o+1:o+4])[1])
le64(b, o) = ltoh(reinterpret(Int64, b[o+1:o+8])[1])
leu32(b, o) = ltoh(reinterpret(UInt32, b[o+1:o+4])[1])

function dbos_parse(body::Vector{UInt8})
    nulls = be32(body, 4)
    ffs = Int(be32(body, 24))
    num = Int(be32(body, 32))
    ftype = Int32[]; fsize = Int32[]; foffset = Int32[]; fphys = Int32[]; ffixed = Bool[]
    pos = 36
    for _ in 1:num
        push!(ftype, be32(body, pos))
        fs = be32(body, pos + 4)
        # A Netezza row holds at most 64 KiB; the size drives CHAR padding (#56).
        0 <= fs <= 65536 || error("malformed row descriptor: field size $fs out of range")
        push!(fsize, fs)
        push!(foffset, be32(body, pos + 12))
        push!(fphys, be32(body, pos + 16))
        push!(ffixed, be32(body, pos + 28) != 0)
        pos += 36
    end
    # trailing DateStyle/EuroDates/DBcharset/EnableTime24 — skipped
    DbosDesc(nulls, ffs, num, ftype, fsize, foffset, fphys, ffixed)
end

function field_pos(d::DbosDesc, rec::Vector{UInt8}, i::Int)
    d.ffixed[i] && return Int(d.foffset[i])
    p = d.fixed_fields_size
    idx = Int(d.foffset[i])            # offset holds the varying INDEX here
    # #72: bound the server-chosen index and make each step move forward
    # inside the record, as Perl _dbos_field_pos does (#59).
    (idx < 0 || idx > d.num_fields) && error("malformed row: varying index $idx out of range")
    for _ in 1:idx
        (p < 0 || p + 2 > length(rec)) && error("malformed row: varying field at $p past record end $(length(rec))")
        len = le16(rec, p)
        len < 2 && error("malformed row: varying field length $len at $p")
        p += iseven(len) ? len : len + 1   # records pad to even
    end
    p
end

"A varying field's bytes: LE u16 length that INCLUDES its own 2 bytes."
varying(rec, pos) = rec[pos+3 : pos+le16(rec, pos)]

# LATIN9 (ISO 8859-15) → String. LATIN9 == LATIN1 except EIGHT positions.
const LATIN9 = Dict{UInt8,Char}(0xA4=>'€', 0xA6=>'Š', 0xA8=>'š', 0xB4=>'Ž',
                                0xB8=>'ž', 0xBC=>'Œ', 0xBD=>'œ', 0xBE=>'Ÿ')
latin9(bytes) = String([get(LATIN9, b, Char(b)) for b in bytes])

# (#953) A CHAR or VARCHAR value whose bytes are not valid in the encoding of
# the connection. dbos_decode throws it with the column number; run_query
# keeps the first one, reads the answer to 'Z', then fails the call.
struct CharDecodeError <: Exception
    col::Int
    why::String
    # (#1002) The value kind for the message, for example "an NVARCHAR".
    # "" is a CHAR or VARCHAR value of the char_varchar_encoding path.
    what::String
end
CharDecodeError(col::Integer, why::AbstractString) = CharDecodeError(Int(col), String(why), "")
Base.showerror(io::IO, e::CharDecodeError) =
    print(io, "CharDecodeError: column ", e.col, ": ", e.why)

# (#1002) Strict UTF-8: the bytes as a String, or a CharDecodeError with the
# first bad byte. Julia's String keeps invalid bytes without an error, so a
# value that is not UTF-8 reached the caller in silence before. Overlong
# forms and surrogates are invalid too (isvalid checks them).
function strict_utf8(bytes::AbstractVector{UInt8}, col::Int, what::String)
    s = String(copy(bytes))
    isvalid(s) && return s
    for (k, ch) in pairs(s)
        isvalid(ch) || throw(CharDecodeError(col, "byte $k (0x" *
            string(codeunit(s, k), base=16, pad=2) * ") is not valid UTF-8", what))
    end
    throw(CharDecodeError(col, "the bytes are not valid UTF-8", what))
end

# (#953) Decode CHAR, VARCHAR or VARFIXEDCHAR bytes with the encoding of the
# connection. LATIN1 byte values are the first 256 Unicode code points. UTF-8
# is strict: bytes that are not UTF-8 throw, and never become a replacement
# character, NULL or an empty string in silence.
function decode_narrow(bytes::Vector{UInt8}, enc::Symbol, col::Int)
    enc === :latin9 && return latin9(bytes)
    enc === :latin1 && return String(Char.(bytes))
    enc === :utf8 || throw(ArgumentError("unknown CHAR/VARCHAR encoding $enc"))
    strict_utf8(bytes, col, "")
end

# (#1063, contract 9.11) NPS 11.2 has no fixed wire encoding for JSON, JSONB
# and JSONPATH: a value whose characters all exist in LATIN9 comes in LATIN9,
# any other value in UTF-8, and the wire has no marker. :auto decodes as
# UTF-8 and, when the bytes are not valid UTF-8, as LATIN9: it never throws.
# :utf8 and :latin9 force one decoder; :utf8 is strict (SQLSTATE 22021).
# Limit of the server: LATIN9 bytes that are also valid UTF-8 ("Ã©", c3 a9)
# read as the UTF-8 character ("é") under :auto.
function decode_json(bytes::AbstractVector{UInt8}, mode::Symbol, col::Int, what::String)
    mode === :latin9 && return latin9(bytes)
    mode === :utf8 && return strict_utf8(bytes, col, what)
    s = String(copy(bytes))
    isvalid(s) ? s : latin9(bytes)
end

# The type OIDs of JSON, JSONB and JSONPATH in a row description (NPS 11.2).
const JSON_OIDS = (Int32(2652), Int32(2653), Int32(2654))

const JSON_ENCODINGS = Dict("auto" => :auto, "utf8" => :utf8, "utf-8" => :utf8,
                            "latin9" => :latin9, "latin-9" => :latin9, "iso-8859-15" => :latin9)

"""
    parse_json_encoding(v) -> Symbol

(#1063) The value of the connect option `json_encoding` as `:auto`, `:utf8`
or `:latin9`. An unknown value throws before any I/O.
"""
function parse_json_encoding(v::AbstractString)
    enc = get(JSON_ENCODINGS, lowercase(strip(v)), nothing)
    enc === nothing && throw(SmartWireError("json_encoding $(repr(v)) is not valid: use auto " *
        "(default: UTF-8, else LATIN9), utf8 or latin9; nothing was sent"))
    enc
end

"""
    SmartWire.json_encoding(c::Connection) -> String

(#1063) The decoder of JSON, JSONB and JSONPATH values: "auto", "utf8" or "latin9".
"""
json_encoding(c::Connection) = String(c.json_enc)

# (#1002) The names of the UTF-8 dbos types, for the decode error text.
const WIDE_NAMES = Dict(T_NCHAR => "an NCHAR", T_NVARCHAR => "an NVARCHAR",
                        T_JSON => "a JSON", T_JSONB => "a JSONB", T_JSONPATH => "a JSONPATH")

# (#1002) The text of a decode error for run_query: the column, the value
# kind and why. A CHAR or VARCHAR value gets the char_varchar_encoding hint;
# an N-type, JSON or text-row value is always UTF-8, so the option cannot help.
function decode_error_text(de::CharDecodeError, columns, enc::Symbol)
    name = 1 <= de.col <= length(columns) ? columns[de.col][1] : ""
    head = "column $(de.col) ($name): "
    tail = ". The rows of this result set were not returned"
    isempty(de.what) && return head * "the bytes of a CHAR or VARCHAR value are not " *
        "valid $(enc) ($(de.why)); set char_varchar_encoding to the character set " *
        "of the database" * tail
    hint = startswith(de.what, "a JSON") ? "; json_encoding=utf8 is set: use auto or latin9" : ""
    head * "the bytes of $(de.what) value are not valid UTF-8 ($(de.why))" * hint * tail
end

# (#667) The text row path (a query with no FROM) must give the value the table
# path gives for the same type. NPS sends BOOLEAN as t/f and VARBINARY (OID
# 2568, and 2569 for a hex literal) as the text X'00FF'. A VARBINARY text in
# another form throws: wrong bytes must never look like data.
function text_row_value(text::String, oid)
    if oid == 16
        return text == "t" ? "true" : text == "f" ? "false" : text
    elseif oid == 2568 || oid == 2569
        m = match(r"^[Xx]'((?:[0-9A-Fa-f]{2})*)'$", text)
        m === nothing && throw(SmartWireError("VARBINARY text is not X'..': $(first(text, 40))"))
        return String(hex2bytes(m.captures[1]))
    end
    text
end

# (#790) Pad with blanks to n CHARACTERS. Base `rpad` pads to the display
# width (`textwidth`): an emoji counts 2 and U+FEFF counts 0, so the value got
# the wrong number of blanks. The server field size is a character count.
padchars(s::AbstractString, n::Integer) = length(s) >= n ? String(s) : String(s) * " "^(n - length(s))

function dbos_decode(d::DbosDesc, body::Vector{UInt8}, cols::Int, enc::Symbol=:latin9,
                     json_enc::Symbol=:auto)
    rec_len = be32(body, 0)
    rec = body[5:4+rec_len]
    row = Vector{Union{String,Missing}}(missing, cols)
    for i in 1:min(cols, d.num_fields)
        ph = Int(d.fphys[i])
        if d.nulls_allowed != 0 && (rec[3 + ph÷8] >> (ph % 8)) & 0x01 == 0x01
            continue                    # stays missing = SQL NULL
        end
        pos = field_pos(d, rec, i)
        flen = Int(d.fsize[i])
        t = d.ftype[i]
        row[i] =
            if t == T_INT1;  string(reinterpret(Int8, rec[pos+1:pos+1])[1])
            elseif t == T_INT2;  string(ltoh(reinterpret(Int16, rec[pos+1:pos+2])[1]))
            elseif t == T_INT;   string(le32(rec, pos))
            elseif t == T_INT8;  string(le64(rec, pos))
            elseif t == T_DOUBLE; trim_float(ltoh(reinterpret(Float64, rec[pos+1:pos+8])[1]))
            elseif t == T_FLOAT;  trim_float(ltoh(reinterpret(Float32, rec[pos+1:pos+4])[1]))
            elseif t == T_BOOL;   rec[pos+1] == 0x00 ? "false" : "true"
            # (#953) CHAR, VARCHAR and VARFIXEDCHAR carry the bytes of the
            # database character set: the connection option decides.
            elseif t == T_CHAR;   decode_narrow(rec[pos+1:pos+flen], enc, i)   # fixed width
            elseif t == T_VARCHAR || t == T_VARFIXEDCHAR
                s = decode_narrow(varying(rec, pos), enc, i)
                t == T_VARFIXEDCHAR ? padchars(s, flen) : s
            elseif t == T_UNKNOWN
                # (#1002, coordinator rule) NPS sends an untyped literal as
                # bytes of the database character set, like VARCHAR.
                decode_narrow(varying(rec, pos), enc, i)
            elseif t in (T_JSON, T_JSONB, T_JSONPATH)
                # (#1063, contract 9.11) No fixed wire encoding: UTF-8, else
                # LATIN9; the connect option json_encoding forces one.
                decode_json(varying(rec, pos), json_enc, i, WIDE_NAMES[t])
            elseif t in (T_NCHAR, T_NVARCHAR)
                # UTF-8 on the wire. (#1002) Strict: bytes that are not
                # UTF-8 throw, never reach the caller as a String.
                s = strict_utf8(varying(rec, pos), i, WIDE_NAMES[t])
                # (#456) Measured live on NPS 7.2 and 11.2: the size of NCHAR(n) is n
                # characters, not 4 * n bytes. flen ÷ 4 padded NCHAR(6) to 1.
                t == T_NCHAR ? padchars(s, flen) : s
            elseif t in (T_BINARY, T_VARBINARY, T_GEOMETRY)
                String(copy(varying(rec, pos)))                  # raw bytes
            elseif t == T_DATE                                   # days since 2000-01-01
                y, m, dd = j2date(le32(rec, pos) + date2j(2000, 1, 1))
                fmt_date(y, m, dd)
            elseif t == T_TIME
                fmt_time(le64(rec, pos))
            elseif t == T_TIMESTAMP                              # µs since 2000-01-01
                us = le64(rec, pos)
                days = fld(us, 86_400_000_000)                   # floor: rem >= 0
                rem_us = us - days * 86_400_000_000
                y, m, dd = j2date(days + date2j(2000, 1, 1))
                fmt_date(y, m, dd, fmt_time(rem_us))
            elseif t == T_INTERVAL                               # µs + months
                us = le64(rec, pos)
                months = le32(rec, pos + 8)
                fmt_interval(us, months)
            elseif t == T_TIMETZ                                 # µs + zone secs (west+)
                us = le64(rec, pos)
                zone = le32(rec, pos + 8)
                zh = abs(zone) ÷ 3600; zm = (abs(zone) % 3600) ÷ 60
                fmt_time(us) * (zone <= 0 ? "+" : "-") * lpad(zh, 2, '0') *
                    (zm != 0 ? ":" * lpad(zm, 2, '0') : "")
            elseif t == T_NUMERIC
                # size packs precision/scale; value is 1/2/4 little-endian
                # 32-bit words, MOST significant word first, two's complement.
                # Julia's native Int128 covers the 4-word case exactly.
                prec = (d.fsize[i] >> 8) & 0x7F
                scale = Int(d.fsize[i] & 0xFF)
                words = prec <= 9 ? 1 : prec <= 18 ? 2 : 4
                acc = Int128(0)
                for w in 0:words-1
                    word = leu32(rec, pos + w * 4)
                    if w == 0
                        acc = Int128(reinterpret(Int32, word))  # sign-extend the MSW
                    else
                        acc = (acc << 32) | Int128(word)
                    end
                end
                fmt_decimal(acc, scale)
            else                                                 # unknown: varying text
                String(copy(varying(rec, pos)))
            end
    end
    row
end

trim_float(v) = (s = string(v); endswith(s, ".0") ? s[1:end-2] : s)

# (#456) A year before 1 prints as the server prints it: "0044-03-15 BC". The
# year from j2date is astronomical (0 is 1 BC). A time of day goes before BC.
# lpad(-43, 4, '0') gave "0-43-03-15", which no caller can parse.
function fmt_date(y, m, d, time=nothing)
    bc = y <= 0
    s = lpad(bc ? 1 - y : y, 4, '0') * "-" * lpad(m, 2, '0') * "-" * lpad(d, 2, '0')
    time === nothing || (s *= " " * time)
    bc ? s * " BC" : s
end

# (#456) An interval as NPS prints it: "-1 day -02:00:00", "1 year 2 mons".
# Each part keeps its own sign. The time part went through abs() before, so
# the caller read -1 day +2 h.
function fmt_interval(us, months)
    parts = String[]
    if months != 0
        y = div(months, 12); m = rem(months, 12)
        y != 0 && push!(parts, "$y " * (abs(y) == 1 ? "year" : "years"))
        m != 0 && push!(parts, "$m " * (abs(m) == 1 ? "mon" : "mons"))
    end
    days = div(us, 86_400_000_000)
    rem_us = rem(us, 86_400_000_000)
    days != 0 && push!(parts, "$days " * (abs(days) == 1 ? "day" : "days"))
    (rem_us != 0 || isempty(parts)) &&
        push!(parts, (rem_us < 0 ? "-" : "") * fmt_time(abs(rem_us)))
    join(parts, " ")
end

function fmt_decimal(v::Int128, scale::Int)
    scale == 0 && return string(v)
    neg = v < 0
    a = lpad(string(abs(v)), scale + 1, '0')
    split_at = length(a) - scale
    (neg ? "-" : "") * a[1:split_at] * "." * a[split_at+1:end]
end

function fmt_time(us)
    s = us ÷ 1_000_000
    frac = us % 1_000_000
    t = lpad(s ÷ 3600, 2, '0') * ":" * lpad((s % 3600) ÷ 60, 2, '0') * ":" * lpad(s % 60, 2, '0')
    frac == 0 ? t : t * "." * rstrip(lpad(frac, 6, '0'), '0')
end

# Julian day conversions (PostgreSQL's date2j/j2date). Julia's div/÷
# truncates toward zero — exactly the semantics the algorithm needs.
function date2j(y, m, d)
    m12 = div(m - 14, 12)
    div(1461 * (y + 4800 + m12), 4) + div(367 * (m - 2 - 12 * m12), 12) -
        div(3 * div(y + 4900 + m12, 100), 4) + d - 32075
end

function j2date(jd)
    l = jd + 68569
    n = div(4l, 146097); l -= div(146097n + 3, 4)
    i = div(4000 * (l + 1), 1461001); l += 31 - div(1461i, 4)
    j = div(80l, 2447); day = l - div(2447j, 80)
    l = div(j, 11)
    (100 * (n - 49) + i + l, j + 2 - 12l, day)
end

# ---- pure-Julia MD5 (login handshake only) ----------------------------------------
# Julia's SHA stdlib has no MD5, and the package registry may be unreachable
# in the environments we ship to, so RFC 1321 lives here (self-tested in
# test/unit_tests.jl). It hashes ~20 bytes once per connection.

function md5(data::Vector{UInt8})::Vector{UInt8}
    S = UInt32[7,12,17,22, 7,12,17,22, 7,12,17,22, 7,12,17,22,
               5, 9,14,20, 5, 9,14,20, 5, 9,14,20, 5, 9,14,20,
               4,11,16,23, 4,11,16,23, 4,11,16,23, 4,11,16,23,
               6,10,15,21, 6,10,15,21, 6,10,15,21, 6,10,15,21]
    K = UInt32[floor(UInt64, abs(sin(i)) * 2^32) % UInt32 for i in 1:64]
    msg = copy(data)
    bitlen = UInt64(length(data)) * 8
    push!(msg, 0x80)
    while length(msg) % 64 != 56
        push!(msg, 0x00)
    end
    append!(msg, reinterpret(UInt8, [htol(bitlen)]))
    a0::UInt32 = 0x67452301; b0::UInt32 = 0xefcdab89
    c0::UInt32 = 0x98badcfe; d0::UInt32 = 0x10325476
    for chunk in 1:64:length(msg)
        M = reinterpret(UInt32, msg[chunk:chunk+63])  # little-endian words
        a, b, cc, d = a0, b0, c0, d0
        for i in 0:63
            local f::UInt32, g::Int
            if i < 16;     f = (b & cc) | (~b & d);        g = i
            elseif i < 32; f = (d & b) | (~d & cc);        g = (5i + 1) % 16
            elseif i < 48; f = xor(b, cc, d);              g = (3i + 5) % 16
            else;          f = xor(cc, b | ~d);            g = (7i) % 16
            end
            tmp = d; d = cc; cc = b
            b = b + bitrotate(a + f + K[i+1] + ltoh(M[g+1]), S[i+1])
            a = tmp
        end
        a0 += a; b0 += b; c0 += cc; d0 += d
    end
    collect(reinterpret(UInt8, [htol(a0), htol(b0), htol(c0), htol(d0)]))
end

include("dbapi.jl")
include("session.jl")
include("catalog.jl")
include("load.jl")

end # module
