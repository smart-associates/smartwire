# SmartWire.jl - pure-Julia driver for IBM® Netezza®

Query IBM Netezza (NPS) from Julia with **zero registry packages**: the NPS
wire protocol implemented on Julia's standard library (Sockets, SHA,
Base64), TLS via a direct `ccall` into the system libssl. No ODBC, no
build step, installs where `Pkg.add` cannot reach.

Verified live against classic **NPS 7.2** (MD5 auth) and current
**NPS 11.2** (SHA-256 auth) from the same code path.

## Install

The driver needs Julia 1.10 (the LTS) or later. It uses only the standard
library, so it needs no other registry package.

From the Julia General registry, after the registration is complete:

```julia
using Pkg
Pkg.add("SmartWire")
```

From GitHub, before the registration is complete:

```julia
using Pkg
Pkg.add(url="https://github.com/smart-associates/smartwire",
        subdir="smartwire-drivers/smartwire-julia")
```

Without a package manager, use one of two forms.

Include mode: load the source file with `include`, and give the full path to
it when your script is in another folder:

```julia
include("/path/to/smartwire-drivers/smartwire-julia/src/SmartWire.jl")
using .SmartWire
```

Package mode: `Pkg.develop(path="/path/to/smartwire-drivers/smartwire-julia")`,
then `using SmartWire`.

## DBInterface.jl and Tables.jl (#986)

When the packages `DBInterface` and `Tables` are installed, the driver gives
the standard Julia database interface, and every result is a Tables.jl table,
so `DataFrame(...)` reads it directly. In package mode the methods load by
themselves (package extension). In include mode, include one more file:

```julia
using DBInterface, Tables, DataFrames
include("/path/to/smartwire-julia/src/SmartWire.jl"); using .SmartWire
include("/path/to/smartwire-julia/src/SmartWireInterfaces.jl")

conn = DBInterface.connect(SmartWire.Connection, "nps-host", "user", "secret";
                           database="DEVELOPMENT")
df = DataFrame(DBInterface.execute(conn, "SELECT id, amount, day FROM t WHERE id > ?", (10,)))

stmt = DBInterface.prepare(conn, "INSERT INTO t VALUES (?, ?)")
DBInterface.executemany(stmt, ([1, 2, 3], ["a", "b", missing]))   # one transaction

DBInterface.transaction(conn) do           # ROLLBACK on an exception
    DBInterface.execute(conn, "UPDATE t SET n = n + 1")
end

DBInterface.execute(conn, "SELECT * FROM big"; stream=true) do cur
    for row in cur                         # flat memory: rows come from the socket
        row.id
    end
end
cursors = DBInterface.executemultiple(conn, "SELECT 1 AS a; SELECT 2 AS b")
DBInterface.close!(conn)
```

- Typed values: BYTEINT, SMALLINT, INTEGER and BIGINT give `Int8` to `Int64`;
  REAL and DOUBLE give `Float32` and `Float64`; NUMERIC gives the exact
  `SmartWire.Decimal` (convert with `Float64`, `BigFloat` or `Rational`);
  BOOLEAN gives `Bool`; DATE, TIME and TIMESTAMP give `Date`, `Time` and
  `DateTime`; VARBINARY and ST_GEOMETRY give `Vector{UInt8}`; the text types,
  JSON, INTERVAL and TIME WITH TIME ZONE give `String`; NULL gives `missing`.
  A `DateTime` holds milliseconds: a TIMESTAMP with microseconds throws.
  Pass `typed=false` to get the text of each value.
- Parameters are positional `?` only, bound on the client with
  injection-safe literals (NPS has no server-side bind on this channel).
  `Date`, `DateTime`, `Time` and `SmartWire.Decimal` values bind too.
- `stream=true` gives a `SmartWire.StreamCursor` with the rules of
  `SmartWire.stream`: while it is open, other statements throw "busy".
- NPS has no nested transactions, no savepoints and no last row id:
  `DBInterface.lastrowid` throws and says so.

Without the two packages, the same parts are in the driver itself:
`SmartWire.prepare`, `SmartWire.Cursor(result)`,
`SmartWire.columntable(result)` (a NamedTuple of typed columns),
`SmartWire.transaction(f, conn)` and `SmartWire.notices(conn)` (the NOTICE
texts of the server, at most 100).

Several Tasks can share one connection: the driver sends one call at a time,
and a Task waits for the call before it. A statement that another Task sends
joins an open transaction of the connection: use one connection per Task for
separate transactions.

## Quick start

```julia
include("src/SmartWire.jl"); using .SmartWire

conn = SmartWire.connect(host="nps-host", database="DEVELOPMENT",
                       user="admin", password="secret")

res = SmartWire.query(conn, "SELECT id, name FROM customers")
# res.columns :: [(name, oid), ...]
# res.rows    :: [[String | missing, ...], ...]   (missing = SQL NULL)

# injection-safe '?' parameters
res = SmartWire.query_params(conn,
    "SELECT * FROM customers WHERE name = ?", ["O'Brien"])

n = SmartWire.execute(conn, "UPDATE customers SET active = false")  # row count

SmartWire.close(conn)
```

Cancel and interrupt (#188): the driver has no read timeout of its own. To
limit a statement, call `SmartWire.cancel(conn)` from another task, for
example `Timer(_ -> SmartWire.cancel(conn), 30)`. It sends the NPS cancel
request on a new connection to the connected peer address (in plaintext, as
NPS requires; it carries only the session key) and waits at most 5 s until
the server closes that connection. When no statement runs, it sends nothing
and returns `false`. The statement then fails with the server error and the
connection stays usable. An interrupt (Ctrl-C) while the driver waits for
the server does not close the socket, because NPS 7.2 restarts when a client
closes mid-query. The driver sends the cancel request, drains the answer to
its end within 10 s (it sends the cancel again after 5 s), rolls back a
transaction that a cancelled `BEGIN` or `COMMIT` left open, and then raises
the `InterruptException`. A second Ctrl-C waits until the drain ends. Only if
the drain fails does the driver close the connection. `SmartWire.close(conn)`
while a statement runs in another task cancels and drains it first. If the
statement does not end, `close` interrupts that task at the deadline, and the
task closes the connection itself. TLS I/O waits without a block of the
thread, so a `Timer` can cancel a TLS statement. TLS uses the system libssl
and POSIX calls (`dup`, `fcntl`), so TLS works on Linux and macOS only, not on
Windows.

Transactions (#237): NPS does not report the transaction state, so the driver
keeps it. After a statement fails inside a transaction, every later statement
throws `SmartWireError` with SQLSTATE 25P02 and is not sent, until `ROLLBACK`.
`COMMIT` of such a transaction sends `ROLLBACK` in its place and throws "the
transaction was rolled back, not committed" (SQLSTATE 40000). NPS itself
answers that COMMIT with a success tag and stores nothing.

COMMIT as SQL text (#253, #282): a `COMMIT` statement (also `COMMIT WORK`,
also inside a multi-statement text) throws "the transaction was rolled back,
not committed" (SQLSTATE 40000) when the server answers it with the tag
`ROLLBACK`, or with the notice "transaction is aborted, COMMIT ignored". NPS
sends that notice when the server aborted the transaction itself. When the
connection is lost after the `COMMIT` went out and before its answer, the
call throws "commit outcome unknown" (SQLSTATE 08007): check the data before
you run the transaction again. When the `COMMIT` tag arrived before the loss,
the transaction is committed.

Failed local-file load (#266): when the driver cannot read the file of a
`REMOTESOURCE 'odbc'` load, or `local_data_dir` refuses it, the statement
throws with the local reason and the server text ("Transaction rolled back by
client"). The connection stays open.

Unload to an existing file (#656): an unload (an external table or
`REMOTESOURCE` write to a client file) creates a new file. When the file
exists, the statement throws with the path and the option name, and the file
keeps its content. Connect with `unload_overwrite=true` to replace an existing
file. An existing FIFO is always accepted.
With `unload_timestamp=true`, an unload to a taken name writes to `NAME.YYYYMMDD-HHMMSS`
(local time), then `.2`, `.3`, ..., and a warning names that file.
`unload_overwrite=true` wins when both options are set. Known limit: Windows has no O_NOFOLLOW;
there the replace checks the name (lstat) before and after the open, so a
link swapped in and back around the open is not detected. A log or bad file that the server
names (`.nzlog`, `.nzbad`) is never replaced, never appended to and never follows a symbolic link.
When the name exists, the driver writes the log to the first free name of
`NAME.2`, `NAME.3`, ..., and a warning names that file. The load succeeds.

Empty SQL and multi-statement strings (#237): an empty or blank SQL text
throws and sends nothing. `query` with several statements returns ONE result:
the last statement that returns rows, or else the last statement.
`update_count` (and `execute`) is the TOTAL of the row counts of the INSERT,
UPDATE and DELETE statements (#635): `insert 3 rows; update 2 rows; select 1`
gives 5. A text with none of them gives -1 (`execute`: 0). Before #635 it was
the count of the last statement that had one. `query_multi(conn, sql)`
returns one `Result` per statement, in order. When statement k fails, the
`SmartWireError` holds the results of statements 1 to k-1 in its `results`
field.

Connect errors (#238): `security_level` must be an integer from 0 to 3. Any
other value (also a `Bool`) throws before any network I/O. A refused login
shows the full server text, for example `Database "X" does not exist.` or
`Password authentication failed for user 'U'`, with the user and database.

TLS floor (#179): the driver offers TLS 1.2 and later only, at OpenSSL
security level 1. Both NPS 7.2 and NPS 11.2 refuse TLS 1.0 and 1.1. A stock
NPS 7.x certificate (RSA 1024, MD5 signature) still connects with
`ssl_verify="none"`.

Forward secrecy (#134): NPS 7.2 negotiates TLS 1.2 with RSA key exchange
(`AES256-SHA256`). A recorded session of that kind can be decrypted later with
the server's RSA key. The driver logs one `@warn` per such connection. Pass
`require_forward_secrecy=true` to refuse the session: the driver closes the
socket before any authentication byte and throws `SmartWireError` with the
protocol and cipher. The option also needs a TLS session. With it, `security_level` 0 asks
for TLS as level 2 does, level 1 is refused before any network I/O, and a
server that declines TLS is refused before any authentication byte.

## API reference

The module `SmartWire` has no `export` list. Call every name with the module
prefix, for example `SmartWire.connect`. For the behaviour of cancel,
transactions, TLS and unload, see [Quick start](#quick-start). For streaming,
see [Large results](#large-results-stream-the-rows-816).

### `SmartWire.connect` keywords

`SmartWire.connect(; host, database, user, ...) -> Connection`. A refusal or
an error closes the socket and rethrows. Invalid values throw `SmartWireError`
before any network I/O.

| Keyword | Type | Default | Purpose |
|---|---|---|---|
| `host` | `String` | required | Netezza host name. |
| `database` | `String` | required | Database name. |
| `user` | `String` | required | User name. |
| `password` | `Union{String,Nothing}` | `nothing` | Password. Ignored when `kerberos=true`. |
| `port` | `Integer` | `5480` | Appliance port. |
| `security_level` | `Integer` | `0` | `0` prefer unsecured, `1` only unsecured, `2` prefer TLS, `3` only TLS. Must be 0 to 3, and not a `Bool`. |
| `kerberos` | `Bool` | `false` | Log in from the Kerberos ticket cache. |
| `ssl_verify` | `String` | `"none"` | `"none"`, `"ca"` or `"full"`. Another value throws. |
| `ssl_root_cert` | `Union{String,Nothing}` | `nothing` | PEM file of the appliance certificate or its CA. Implies `"ca"`. |
| `local_data_dir` | `Union{String,Nothing}` | `nothing` | Confines external-table file access to this directory. |
| `require_forward_secrecy` | `Bool` | `false` | Refuse a TLS session without forward secrecy. |
| `unload_overwrite` | `Bool` | `false` | Replace an existing unload file. |
| `unload_timestamp` | `Bool` | `false` | Write to `NAME.YYYYMMDD-HHMMSS` when the unload name is taken. |
| `tcp_keepalive` | `Union{Bool,AbstractString}` | `true` | TCP keepalive. A string must be `true`/`false`, `1`/`0`, `yes`/`no` or `on`/`off`. |
| `tcp_keepalive_idle` | `Integer` | `60` | Seconds of idle time before the first probe. |
| `tcp_keepalive_interval` | `Integer` | `15` | Seconds between probes (Linux and macOS only). |
| `tcp_keepalive_count` | `Integer` | `4` | Failed probes before the drop (Linux and macOS only). |
| `drain_timeout` | positive finite `Real` | `60` | Seconds of no data that the drain after an early stream end waits for each message. |
| `char_varchar_encoding` | `AbstractString` | `"latin9"` | Decoder of CHAR, VARCHAR and VARFIXEDCHAR bytes: `latin9`, `latin1` or `utf8`. See [CHAR and VARCHAR encoding](#char-and-varchar-encoding-953). |
| `json_encoding` | `AbstractString` | `"auto"` | Decoder of JSON, JSONB and JSONPATH values: `auto`, `utf8` or `latin9`. See [JSON encoding](#json-jsonb-and-jsonpath-encoding-1063). |
| `session` | `Dict`, `NamedTuple`, list of pairs or `nothing` | `nothing` | Session settings of this connection. See [Session settings](#session-settings-986). |
| `on_connect` | function or `nothing` | `nothing` | `on_connect(conn)` runs after the login and the session settings, before `connect` returns. See [Transactions, on_connect and status message](#transactions-on_connect-and-status-message). |

The three `tcp_keepalive_*` values must be integers from 1 to 2147483647.
`ssl_verify` or `ssl_root_cert` with `security_level=1` throws.

```julia
conn = SmartWire.connect(host="nps-host", database="DEV", user="admin",
                         password="secret", security_level=2,
                         ssl_verify="ca", ssl_root_cert="/path/to/nps.pem")
```

### Functions

| Signature | Returns | Purpose |
|---|---|---|
| `SmartWire.query(c::Connection, sql::String; timeout=nothing)` | `Result` | Run `sql`. A text with several statements gives one result: the last statement that returns rows, else the last statement. |
| `SmartWire.query_multi(c::Connection, sql::String; timeout=nothing)` | `Vector{Result}` | Run `sql` and return one `Result` for each statement. On a failure at statement k, the error holds the results of statements 1 to k-1. |
| `SmartWire.query_params(c::Connection, sql::String, params::Vector; timeout=nothing)` | `Result` | Run `sql` with `?` placeholders bound by client-side quoting. |
| `SmartWire.execute(c::Connection, sql::String; timeout=nothing)` | `Int` | Row count of the INSERT, UPDATE and DELETE statements (`0` when there is none). |
| `SmartWire.stream(c::Connection, sql::String; timeout=nothing)` | `Stream` | Run a SELECT and read rows as you take them. |
| `SmartWire.stream(f::Function, c::Connection, sql::String; timeout=nothing)` | value of `f` | The do-block form. It ends the stream when the block ends. |
| `SmartWire.cancel(c::Connection)` | `Bool` | Cancel the statement that runs in another task. `false` when none runs. |
| `SmartWire.close(c::Connection)` | none | Close the connection. It cancels and drains a running statement first. |
| `SmartWire.close(s::Stream)` | `nothing` | End a stream. It reads the rest of the answer and drops it. |
| `SmartWire.sqlstate_for(server_text[, rules])` | `String` or `nothing` | The SQLSTATE that `error-rules.json` gives for a server error text. |
| `SmartWire.char_varchar_encoding(c::Connection)` | `String` | The CHAR and VARCHAR decoder of the connection: `"latin9"`, `"latin1"` or `"utf8"`. |
| `SmartWire.json_encoding(c::Connection)` | `String` | The JSON decoder of the connection: `"auto"`, `"utf8"` or `"latin9"`. |
| `SmartWire.query_timeout(c::Connection)` | `Float64` | The default query timeout in seconds; `0` means no limit. |
| `SmartWire.set_query_timeout!(c::Connection, seconds)` | `Float64` | Set the default query timeout. |
| `SmartWire.session_settings(c::Connection)` | `Vector` of `(name, value, source)` | The session settings that `connect` applied. |
| `SmartWire.transaction(f, c::Connection)` | value of `f` | BEGIN, `f()`, COMMIT. ROLLBACK on an exception. See [Transactions, on_connect and status message](#transactions-on_connect-and-status-message). |
| `SmartWire.status_message(c::Connection)` | `String` or `nothing` | The last command tag, for example `"INSERT 0 5"`. |
| `SmartWire.Catalog.*` | rows or DDL text | The catalog API. See [Catalog and DDL](#catalog-and-ddl-1041). |

Notes:

- `query` with empty or blank SQL throws and sends nothing.
- `query_params`: a missing or extra parameter, a NUL byte in a string, `NaN`
  or `Inf`, a non-numeric `Real` and a collection other than `Vector{UInt8}`
  throw `SmartWireError`. `missing` and `nothing` bind as NULL. A
  `Vector{UInt8}` binds as a hex literal.
- `stream` accepts a `timeout` of `nothing` or a positive finite number of
  seconds. At the deadline it throws `SmartWireError` with `sqlstate` `"57014"`.
- `timeout` of `query`, `query_multi`, `query_params` and `execute`: seconds,
  `0` for no limit, or `nothing` for the default of the connection. See
  [Query timeout and cancel](#query-timeout-and-cancel-986-1067).
- While a stream is open, any other statement on the connection throws.
- `Connection` fields that a caller can read: `host`, `database`, `user`,
  `local_data_dir`, `closed`.

```julia
res = SmartWire.query_params(conn, "SELECT * FROM customers WHERE name = ?",
                             ["O'Brien"])
SmartWire.stream(conn, "SELECT id, name FROM big"; timeout=60) do s
    for row in s
        println(row[1])
    end
end
```

### Types

`SmartWire.Result` (immutable struct):

| Field | Type | Meaning |
|---|---|---|
| `columns` | `Vector{Tuple{String,Int32}}` | `(name, type OID)` for each column. |
| `rows` | `Vector{Vector{Union{String,Missing}}}` | Row values as text. `missing` is SQL NULL. |
| `update_count` | `Int` | Total row count of INSERT, UPDATE and DELETE; `-1` when none. |

`SmartWire.Stream` (iterate it; element type `Vector{Union{String,Missing}}`):

| Field | Meaning |
|---|---|
| `columns` | `(name, type OID)` pairs. |
| `update_count` | Total after the end, as in `query`. |
| `rows_read` | Number of rows that the driver read from the socket. |

`SmartWire.SmartWireError <: Exception`:

| Field | Type | Meaning |
|---|---|---|
| `msg` | `String` | Server text, or a client message. |
| `results` | `Vector{Result}` | Results of earlier statements of a multi-statement text. Empty for other errors. |
| `sqlstate` | `Union{String,Nothing}` | SQLSTATE from `error-rules.json`. `nothing` when no rule matches or the error is client-side. |
| `sqlstate_rule` | `Union{Int,Nothing}` | `rule_order` of the rule that matched. |

`SmartWire.Connection` is the type of the value that `connect` returns.

## Feature matrix (all live-tested on NPS 7.2 and 11.2)

| Capability | Status |
|---|---|
| Connect + authenticate (MD5 / SHA-256, negotiated) | ✅ |
| Full type decoding incl. real-table scans (dbos tuples) | ✅ NUMERIC(38) exact via native Int128 |
| Injection-safe `?` parameters | ✅ |
| Affected-row counts | ✅ |
| External tables (bulk load AND unload) + .nzlog/.nzbad | ✅ |
| TLS (`security_level=` 2/3, incl. NPS 7 self-signed certs) | ✅ via system libssl ccall |
| Multilingual correctness (€, accented, CJK, quotes) | ✅ |

External tables (`REMOTESOURCE 'odbc'`):

```julia
SmartWire.execute(conn, "CREATE EXTERNAL TABLE '/data/out.dat' " *
    "USING (REMOTESOURCE 'odbc' DELIMITER '|') AS SELECT * FROM t")
```

Install: `Pkg.add("SmartWire")` from the Julia General registry, or
`include` the source file, or `Pkg.develop(path=...)` this directory.

Tests: `Pkg.test("SmartWire")` runs the offline tests. They need no NPS host.

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. Driver #8 (the final one) of our native-drivers
programme: Python, Go, Java/JDBC, Rust, .NET, Perl, Ruby, Elixir, R, Julia.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*

## Large results: stream the rows (#816)

`SmartWire.query` reads the WHOLE result into memory before it returns. For a
large result, use `SmartWire.stream`. It reads the rows from the socket as
your code takes them. The driver holds at most a few batches of 1000 rows, so
memory stays flat (1,000,000 rows on NPS 11.2: no growth of the peak memory;
`query` added about 260 MB).

```julia
SmartWire.stream(conn, "SELECT id, name FROM big"; timeout=60) do s
    s.columns                       # [(name, oid), ...]
    for row in s                    # row :: [String | missing, ...]
        # ...
    end
end
s = SmartWire.stream(conn, sql)     # no block: iterate, then close(s)
```

- `timeout` counts only the time that the driver waits for the server. The
  time that your code uses between rows does not count. When the time is
  used, the driver sends a cancel, reads the answer to its end and throws a
  `SmartWireError` with `sqlstate` "57014". The connection stays usable.
- Early end (the block ends, `break`, an exception, `close(s)`,
  `SmartWire.close(conn)`): the driver never sends a cancel, in or out of a
  transaction. It reads the rest of the answer and drops it. It never closes
  the socket in the middle of an answer (NPS 7.2 restarts, #188). The
  connect option `drain_timeout` (seconds, default 60) limits the time for
  each message of that read; the limit restarts at each message. A slow
  server that keeps sending messages can take longer in total. When the
  limit passes, the driver closes the connection and throws. The error says
  that the server may still run the statement and rolls back an open
  transaction of the connection. Example: `SmartWire.connect(...;
  drain_timeout=120)`. To stop a long
  statement, use `SmartWire.cancel(conn)` or `timeout`.
- While a stream is open, every other statement on the connection throws
  ("busy") and sends nothing. Without the do-block, a `break` out of a `for`
  loop leaves the stream open: call `close(s)`.
- A server error, a lost connection or a read after `close` throws a
  `SmartWireError`. It is never a normal end of the rows.
- A SQL text that gives two row sets throws (use `query_multi`). Run
  external-table statements with `query`.

## SQLSTATE of a server error (#817)

NPS sends no SQLSTATE. `SmartWireError.sqlstate` comes from the first active
row, in `rule_order`, of `src/error-rules.json` (a copy of the table of the
sync Python driver) whose `match` text is in the server message (any case).
No match, and a client-side error, give `nothing`. `sqlstate_rule` names the
row. The message stays the server text. Example: "relation does not exist"
gives `42P01`, "Query was cancelled" gives `57014`.

## CHAR and VARCHAR encoding (#953)

NPS sends the bytes of a CHAR, VARCHAR or VARFIXEDCHAR value in the character
set of the database, whatever the session encoding is. The connect keyword
`char_varchar_encoding` selects the decoder:

| Value (any case) | Decoder |
|---|---|
| `latin9` (default), `latin-9`, `iso-8859-15` | ISO-8859-15. |
| `latin1`, `latin`, `iso-8859-1` | ISO-8859-1. |
| `utf8`, `utf-8` | UTF-8, strict. |

- NCHAR and NVARCHAR are always UTF-8. For JSON, JSONB and JSONPATH see
  [JSON encoding](#json-jsonb-and-jsonpath-encoding-1063).
- Another value throws `SmartWireError` before any network I/O.
- With `utf8`, a value that is not valid UTF-8 throws `SmartWireError` with
  `sqlstate == "22021"`. The message names the column. The driver reads the
  whole answer first, so the connection stays open and usable. The call
  returns no rows: a value never becomes `missing`, an empty string or a
  replacement character.
- `SmartWire.char_varchar_encoding(conn)` gives the value in use.

```julia
conn = SmartWire.connect(host="nps-host", database="DEV", user="admin",
                         password="secret", char_varchar_encoding="utf8")
```

## BOOLEAN and VARBINARY with no FROM (#667)

A query with no FROM clause gives the same value as the table path: BOOLEAN
is `"true"` or `"false"`, VARBINARY is a `String` of the raw bytes. A
VARBINARY text that is not `X'<hex>'` throws `SmartWireError`.

## TCP keepalive (#257)

`connect` turns TCP keepalive on by default: first probe after 60 s idle, then every 15 s, and the connection drops after 4 lost probes. Options: `tcp_keepalive` (default `true`; `false` turns it off), `tcp_keepalive_idle`, `tcp_keepalive_interval`, `tcp_keepalive_count` (positive integers). libuv sets only the idle time, so the driver sets the interval and the count with `setsockopt` on Linux and macOS. On Windows the interval and the count keep the system values.

## JSON, JSONB and JSONPATH encoding (#1063)

NPS 11.2 has no fixed wire encoding for JSON, JSONB and JSONPATH. In a LATIN9
database the server sends a value in LATIN9 when each of its characters exists
in LATIN9, and in UTF-8 otherwise. The wire has no encoding marker.

- `json_encoding="auto"` (the default): the driver decodes the bytes as UTF-8.
  If the bytes are not valid UTF-8, it decodes them as LATIN9. It never throws
  for these types.
- `json_encoding="utf8"`: strict UTF-8. Invalid bytes throw a `SmartWireError`
  with `sqlstate` `"22021"`. The error does not mark an open transaction as
  failed.
- `json_encoding="latin9"`: the driver always decodes as LATIN9.

Limit of the server: a LATIN9 value whose bytes are also valid UTF-8 reads as
the UTF-8 text under `auto`. Example: the LATIN9 text `Ã©` has the bytes
`c3 a9`, and the driver reads it as `é`. The bytes cannot show this case. Use
`json_encoding="latin9"` if all the JSON data of the database is LATIN9.

NCHAR and NVARCHAR stay strict UTF-8. NPS 7.2 has no JSON types.

## Session settings (#986)

The driver applies NPS session settings (time zone, client name, priority,
optimizer switches, query timeout) to each new connection, after the login.
The list of settings is data: `src/session-settings.json`, an exact copy of
the shared catalog of all SmartWire drivers.

The sources, from the lowest precedence to the highest:

1. The machine file `/etc/smartwire/session.conf`.
2. The user file `~/.smartwire/session.conf`.
3. Environment variables `SMARTWIRE_SESSION_<NAME>`.
4. The connect option `session`.

```julia
conn = SmartWire.connect(host="nps-host", database="SALES", user="admin", password="secret",
                         session=Dict("time_zone" => "Europe/Warsaw", "priority" => "LOW",
                                      "query_timeout" => 600))
SmartWire.session_settings(conn)   # [(name, value, source), ...]
```

```ini
[default]
time_zone = Europe/Warsaw
client_application_name = Finance ETL

[nps-host:5480/SALES]
priority = LOW
query_timeout = 600
```

- A name is not case-sensitive, and `-`, `.` and a blank are the same as `_`.
- An unknown name, a setting that is switched off, a bad value, a name given
  twice in one source and a refused SET statement are errors. The connect
  fails, and the driver skips nothing.
- The driver builds each SQL literal from the checked value. Raw input never
  goes into SQL.
- A time zone must be an IANA name that the client knows (`/usr/share/zoneinfo`,
  or the folder that `TZDIR` names). An offset such as `+05:30` is refused,
  because NPS uses UTC for it without an error.
- File trust on Linux and macOS: the machine file must be owned by root. The
  user file must be owned by the current user or by root. A file that is
  group-writable or world-writable, a symbolic link, and a file in a folder
  that is a symbolic link are refused. The driver checks and reads the same
  open file. The checks run at each connect.
- Windows: the Julia driver cannot read the owner and the access list of a
  file with the standard library. It refuses a session file that exists. Use
  the environment variables or the `session` option there.
- `SMARTWIRE_SESSION_MACHINE_FILE` and `SMARTWIRE_SESSION_USER_FILE` replace
  the two paths. An empty value switches the file off.
- `SMARTWIRE_SESSION_CATALOG` names a site catalog with more rows. It has the
  format of the shipped catalog and the trust rules of the machine file. A
  site row replaces the shipped row with the same name, or adds a setting,
  with no driver release.

## Query timeout and cancel (#986, #1067)

NPS has no server timeout. The driver cancels the statement itself.

```julia
SmartWire.set_query_timeout!(conn, 300)                 # default of the connection
SmartWire.query(conn, "SELECT ..."; timeout=30)         # one call
SmartWire.query(conn, "SELECT ..."; timeout=0)          # one call with no limit
```

- When a statement runs longer than its timeout, the driver sends a
  CancelRequest. The call throws a `SmartWireError` with `sqlstate` `"57014"`.
  The connection stays usable. An open transaction is failed: send ROLLBACK.
- The session setting `query_timeout` gives the default. `0` means no limit.
- If the server sent no cancel key, a statement with a timeout fails before
  the driver sends it.
- If the driver cannot send the cancel, it logs a warning, and the statement
  runs on.
- A timeout on COMMIT: the driver sends ROLLBACK, and the error says that the
  outcome of the COMMIT is not known (`08007`). Check the data.
- No cancel after the complete answer: a cancel that reaches NPS after the
  end of a statement aborts an open transaction. When the answer can be
  complete in the buffers of the client, the driver holds the cancel. It sends
  the cancel only when a read gets no byte in 5 ms, after 8 MiB or 1 s of
  reads with no end of the answer, or after 30 s. When the driver reads the
  end of the answer, it drops the cancel.
- If a cancel still arrives after the end of the answer, the server aborts
  the transaction and sends one more error. The driver reads that error,
  marks the transaction as failed and throws `57014`. A later COMMIT throws
  "rolled back, not committed" (`40000`). The connection stays open.

## Transactions, on_connect and status message

```julia
SmartWire.transaction(conn) do
    SmartWire.execute(conn, "INSERT INTO t VALUES (1)")
end                                             # COMMIT; ROLLBACK on an exception

conn = SmartWire.connect(host="nps-host", database="DEV", user="admin", password="secret",
                         on_connect = c -> SmartWire.query(c, "SET TIMEZONE TO 'UTC'"))
SmartWire.status_message(conn)                  # "SET VARIABLE"
```

- `transaction` refuses a nested block, and a call while a transaction is open
  or failed. It sends nothing then. NPS has no savepoints.
- Inside the block, a COMMIT or ROLLBACK in the SQL text throws and sends
  nothing. The block commits or rolls back at its end. The word inside a
  literal or a comment is not a statement.
- When the ROLLBACK after an error fails too, the driver logs a warning and the
  exception of the block goes on.
- `on_connect` is checked before any network I/O. When it throws, the driver
  closes the connection and the error goes to the caller. When it leaves a
  transaction open, `connect` throws and closes the connection.
- `status_message(conn)` gives the command tag of the last statement that
  completed. After a failed first statement it is `nothing`.
- The driver has no connection pool and no cursor object, so `pool.stats()`,
  `callproc` and `rownumber` do not exist here.

## Names

One rule reads a name in every named catalog function and in the bulk load. `Cat.fold_name(Cat.DOC, case, text)` is that rule.

```julia
Cat.export_ddl(conn, "admin")          # the schema ADMIN
Cat.columns(conn, "admin", "icx_straße")   # the table ICX_STRAßE
Cat.tables(conn; schema="\"MixedCase\"") # the schema MixedCase
Cat.fetch(conn, "columns"; schema="ADMIN", relation="T")   # generic call: no fold
```

- The driver reads `identifier_case` once for each connection. A plain name
  and a plain LIKE pattern fold with the section `identifier_folds` of the
  catalog file. An `identifier_case` with no row there is an error.
- The fold works on each character. A character with no single-character
  upper case stays: NPS stores `icx_straße` as `ICX_STRAßE`.
- A name in double quotes keeps its case. A name that starts with a quote must
  end with one, and every quote inside must be doubled.
- A call with only quoted names sends no `identifier_case` query.
- `Cat.fetch` takes the name as NPS stores it. A tool that lists objects and
  then asks for the DDL of each one passes the stored name in double quotes.
- `Cat.keys` of a table that does not exist throws (no such object).

## Bulk load: load_rows and load_csv

`load_rows` and `load_csv` load data with ONE external-table INSERT. The
driver writes a private temporary file and the server reads that file.

```julia
r = SmartWire.load_rows(conn, "orders", [(1, "first", 9.5), (2, "second", nothing)];
                        columns=["id", "name", "amount"])
r.inserted                                      # 2 (the row count of the server's INSERT)

r = SmartWire.load_csv(conn, "sales", "/data/sales.csv"; header=true, max_errors=5)
r.rejected, r.bad_rows                          # rows the server refused, by row and CSV line
```

- A row is a vector or a tuple (in column order), or a NamedTuple or a Dict
  (by column name). A Tables.jl table goes in as `Tables.rowtable(t)`.
- A plain name folds to the `identifier_case` of the server (`"orders"`
  loads ORDERS). A name in double quotes keeps its case. Spaces around a
  plain name are not part of the name. A plain name with a `.` is refused:
  pass `schema`, or quote the name.
- A table that does not exist is created (`create="if_missing"`). The type
  of each new column comes from the type rules of `src/bulk-load.json`, which
  read EVERY value. A `name => type` pair in `columns` gives the type. For an
  existing table, the types of the table decide.
- `max_errors=0` (the default): one bad row fails the load and nothing is
  inserted. The error is a `SmartWireError` with `sqlstate` "22000" and the
  bad rows in `e.bad_rows`. `max_errors=n` leaves out up to n bad rows; the
  result counts them.
- With no transaction open, the load runs in its own transaction. Inside
  `SmartWire.transaction(conn) do ... end` or after your own BEGIN, the load
  never commits. When the load fails after its INSERT went to the server,
  the driver marks your transaction failed: COMMIT then throws and only
  ROLLBACK runs. The ROLLBACK removes the rows and a table that the load
  created.
- `load_csv` reads UTF-8. An unquoted empty field is NULL; `""` is the empty
  string. `quotechar` is the quote character (`quote` is a reserved word in
  Julia); `quotechar=nothing` turns quoting off.
- NULL, the empty string, a backslash, the delimiter, CR, LF and the text
  `\N` all load back exactly. A character that LATIN9 cannot hold in a CHAR
  or VARCHAR column is an error that names the row and the column.
- The server may read only the load's own file. It may write its log only
  into the private work directory of the load. The driver refuses any other
  file and any unload during the load. The driver always deletes the work
  directory; a failed delete is a WARNING.
- Error messages and INFO or WARNING logs name the row, the CSV line and the
  column, with the fixed text "refused by the server". They hold no part of
  the server's reason, because that reason can hold the field value. The full
  reason is in `bad_rows` and in the DEBUG log.
- `local_data_dir` (a `connect` keyword) puts the work directory under that
  directory instead of the system temporary directory.
- On Linux and macOS the work directory has mode 0700 and the file 0600. On
  Windows the work directory is in the user's temporary directory (or in
  `local_data_dir`) and takes the ACL of that directory.

## Catalog and DDL (#1041)

`SmartWire.Catalog` lists the objects of a database and gives the CREATE text
of an object. Each catalog query and each DDL rule is data in
`src/catalog-queries.json`, an exact copy of the shared file of all SmartWire
drivers.

```julia
const Cat = SmartWire.Catalog
Cat.databases(conn)
Cat.schemas(conn)
Cat.tables(conn; schema="ADMIN", pattern="SALES%")
Cat.views(conn); Cat.procedures(conn); Cat.synonyms(conn); Cat.sequences(conn)
Cat.columns(conn, "ADMIN", "ORDERS")
Cat.keys(conn, "ADMIN", "ORDERS")              # primary_key, unique_keys, foreign_keys, referencing_keys
Cat.ddl(conn, "external_table", "ADMIN", "EXT")  # CREATE EXTERNAL TABLE and its options
for stmt in Cat.ddl(conn, "table", "ADMIN", "ORDERS")
    println(stmt)
end
Cat.ddl(conn, "procedure", "ADMIN", "P"; arguments="(INTEGER, CHARACTER VARYING(20))")
```

- Each list is a `Vector` of `NamedTuple` rows, which is a Tables.jl table:
  `DataFrame(Cat.tables(conn))` works. The column names come from the file.
- A name reads as in an SQL statement. A plain name folds to the
  `identifier_case` of the server (upper case on NPS): `Cat.export_ddl(conn,
  "admin")` exports ADMIN. A name in double quotes keeps its case
  (`"\"MixedCase\""`; `""` is one quote). See [Names](#names).
- `pattern` and `schema` of a list function are LIKE patterns (`%`, `_`).
  `Cat.like_escape(name)` gives the pattern for one exact name.
- `database` reads the catalog of another database. `system=true` also lists
  the system objects.
- `Cat.ddl` gives a `Vector{String}`: one statement for each element, each
  with its `;`. The kinds are `table`, `view`, `procedure`, `synonym` and
  `sequence`. A table gives its columns, types, NOT NULL, DEFAULT,
  constraints, `DISTRIBUTE ON` and `ORGANIZE ON`, then the COMMENT statements.
- A failed read throws. An object that does not exist throws. The result is
  never an empty list for an error.
- Values go through the literal API of the driver. A name that becomes an
  identifier is quoted. A NUL byte is refused.
- The DDL of an object holds text of its owner: a column default, a view
  definition, a procedure body. The renderer refuses a `;` outside a literal,
  a literal, name or comment that does not end, a `--` comment at the end of a
  field and `END_PROC` in a body. A NULL in a literal or name placeholder of a
  DDL rule is an error, never an empty text.
- NPS block comments nest (`/* a /* b */ c */` is one comment) and a `--`
  comment ends at `\r` or `\n`. Every statement scanner of the driver reads
  them so.

### More catalog lists and the schema export (CATALOG-AND-LOAD.md)

```julia
Cat.table_sizes(conn; schema="ADMIN")          # allocated_bytes, used_bytes, skew (missing: no storage)
Cat.sessions(conn); Cat.running_queries(conn); Cat.query_history(conn; user="ADMIN")
Cat.users(conn); Cat.groups(conn); Cat.group_members(conn; group="ANALYSTS")
Cat.functions(conn; schema="ADMIN"); Cat.aggregates(conn; schema="ADMIN")
Cat.objects(conn; pattern="SALES%", objtype="VIEW")   # a search across all object types
Cat.plain_views(conn; schema="ADMIN")          # OBJTYPE VIEW only
Cat.external_table(conn, "ADMIN", "EXT")       # one row: dataobject and each USING option
stmts = Cat.export_ddl(conn, "ADMIN")          # every object of the schema, in run order
stmts = Cat.export_ddl(conn, "ADMIN"; objects=["table", "view"])
```

- `table_sizes`, `functions`, `aggregates` and `objects` hide the system
  objects. `system=true` lists them too.
- A user without the ADMIN privilege sees only some rows of `sessions`,
  `users` and `query_history`. A short list is a valid answer, not an error.
  `query_history` lists the newest query first.
- `external_table` throws when the external table does not exist.
  `Cat.ddl(conn, "external_table", schema, name)` renders its CREATE text.
  A fixed-length or compressed external table, a table with an option that
  the rule cannot render, and a DATAOBJECT path with a single quote throw
  with the reason. The DDL never loses an option in silence.
- `export_ddl` gives the statements of one schema as a `Vector{String}`. The
  order comes from the `ddl.export` rows of the catalog file: sequence, table,
  external_table, view, procedure and synonym. It does not export functions,
  aggregates, libraries or materialized views. A schema that holds only those
  gives an empty list.
- `export_ddl` throws when the schema does not exist. The plain name `admin`
  finds ADMIN. The quoted name `"\"admin\""` looks for the lower-case schema
  and finds none.
- `objects` limits the kinds. A kind is case-insensitive. A plain string, an
  empty list and an unknown kind throw.
- A rule that refuses a listed object, or an object that is gone, throws an
  error that names the object. The export never skips an object and never
  returns a partial list.
