# smart_wire - pure-Elixir driver for IBM® Netezza®

Connect Elixir to IBM Netezza (NPS) with **zero hex dependencies** in the
core driver: the NPS wire protocol implemented on OTP's standard library
(`:gen_tcp`, `:crypto`, `:ssl`). No ODBC, no NIFs. Only the Kerberos login
needs a small helper program that you compile (see [Kerberos](#kerberos)).
The optional `DBConnection` layer (pool, transactions, streams,
typed values) needs the `db_connection` and `decimal` packages (#987).

Verified live against classic **NPS 7.2** (MD5 auth) and current
**NPS 11.2** (SHA-256 auth) from the same code path.

Requirements: Elixir 1.14 or later and Erlang/OTP 23 or later. Elixir 1.14
needs OTP 23. The TLS client offers TLS 1.3 (#134), which OTP supports from
OTP 22. We test on OTP 26 (CI and the live tests). We did not test OTP 27
or OTP 28.

## Install

There is no Hex package. Add this folder to the `deps` of your `mix.exs` as a
path dependency, then run `mix deps.get`:

```elixir
defp deps do
  [{:smart_wire, path: "/path/to/smartwire-drivers/smartwire-elixir"}]
end
```

## Quick start

```elixir
{:ok, conn} = SmartWire.connect(host: "nps-host", database: "DEVELOPMENT",
                              user: "admin", password: "secret")

{:ok, res} = SmartWire.query(conn, "SELECT id, name FROM customers")
# res.columns :: [{name, oid}] ; res.rows :: [[String | nil]]

# injection-safe '?' parameters
{:ok, res} = SmartWire.query_params(conn,
  "SELECT * FROM customers WHERE name = ?", ["O'Brien"])

{:ok, n} = SmartWire.execute(conn, "UPDATE customers SET active = false")

:ok = SmartWire.close(conn)
```

Transactions, empty SQL and several statements (#237):

- NPS does not report the transaction state, so the driver keeps it from
  the command tags. `SmartWire.transaction_status(conn)` returns `:idle`,
  `:active` or `:failed`.
- After an error inside a transaction, every later statement returns
  `{:error, "... (SQLSTATE 25P02)"}` and the driver does not send it. Send
  `ROLLBACK` to end the transaction.
- `COMMIT` of a failed transaction sends `ROLLBACK` and returns
  `{:error, "the transaction was rolled back, not committed: ... (SQLSTATE 40000)"}`.
- The outcome of a `COMMIT` sent as SQL text (#254), also when it is not the
  first statement of the text:
  - The server answers `COMMIT` with the tag `ROLLBACK`: `{:error, "the
    transaction was rolled back, not committed: ... (SQLSTATE 40000)"}`. A
    rolled-back `COMMIT` is reported even when a later statement of the text
    fails or the link then drops.
  - The server answers `COMMIT` with the tag `COMMIT` and a notice that
    contains "COMMIT ignored" (any case): the same 40000 error, with the
    notice text (#282). NPS 7.2 and 11.2 answer so when the server aborted
    the transaction and the driver did not see the failure; NPS never sends
    the tag `ROLLBACK` there. The notice counts only for its own `COMMIT`:
    before the tag `COMMIT`, or after it when no other statement follows.
  - The link drops before the answer to `COMMIT`: `{:error, "commit outcome
    unknown: ... (SQLSTATE 08007); ..."}`. The `COMMIT` may have committed.
    The driver sends nothing more on that link. Check the data.
  - The link drops after the tag `COMMIT`: the error says that this `COMMIT`
    committed.
  - A call on a connection that is already closed sends nothing and returns
    `{:error, "connection is closed"}`.
  - To find the `COMMIT` statements of a text, the driver splits it as NPS
    does: `'...'` literals (a backslash is no escape), `"..."` identifiers,
    `--` comments, nested `/* */` comments, and a `BEGIN_PROC ... END_PROC`
    body after `CREATE [OR REPLACE] PROCEDURE`. When it is not sure, it uses
    only the first statement. It can miss a 40000 then, but never invent one.
  - NPS refuses `END` and `ABORT` as syntax errors (live, NPS 7.2 and 11.2),
    so the driver gives them no `COMMIT` or `ROLLBACK` meaning.
  - A timeout whose cancel request comes after the statement completed: the
    error says that the outcome is unknown. In a transaction the changes of
    that statement stay until `COMMIT` or `ROLLBACK`.
- An empty or blank SQL text returns `{:error, "empty SQL statement: ..."}`.
  The driver sends nothing. A text with only `;` or only comments goes to
  the server and gives an empty result (`query_multi/2` gives `[]`), as in
  the C driver.
- A failure before the server is ready again:
  - At a message boundary (an external-table parser abort, an unload error
    block, a whole message of an unknown type, a complete message that the
    driver cannot decode, a row before its row descriptor), the driver sends
    the cancel request and reads to the end of the answer within the drain
    deadline (10 s). It sends the cancel once more at half the deadline. The
    connection stays open and the call returns the error.
  - When the position in the stream is unknown (a length that cannot be
    right, a message out of order inside an external-table exchange), or
    when that drain fails, the driver sends the cancel request and then
    closes the connection. The error ends with "the connection is closed",
    and later calls return `{:error, "connection is closed"}`. Open a new
    connection.
  - In both cases an open transaction becomes `:failed`, or ends with the
    closed connection. A later call never reads the answer of an older one.
- TCP keepalive (#257) is on by default: idle 60 s, interval 15 s, count 4,
  so a dead appliance is found in about 2 minutes. Options: `tcp_keepalive`,
  `tcp_keepalive_idle`, `tcp_keepalive_interval`, `tcp_keepalive_count`. A bad
  value returns `{:error, message}` before any network I/O. The timers are set
  on Linux and macOS; on Windows only `SO_KEEPALIVE` is set and the OS default
  timers apply.
- A local file that a load cannot open or read (#292): the driver sends the
  fixed 12-byte EXTAB_ERROR frame (no path, no error text), reads the server
  answer to `Z`, and keeps the connection. The error has the local reason and
  the server text. A transaction is then `:failed` or `:idle`, never `:active`.
  If the server sends no `Z`, the driver sends a cancel at half and at the
  full drain deadline, then closes.
- An unload or log file that the driver cannot open fails the statement
  when the server is ready again ("cannot open ..."). The driver reads the
  data to the end and writes it nowhere, and the connection stays open.
- An unload creates a new file (#656). When the file exists, the statement
  fails with the path and the option name, and the file keeps its content.
  Connect with `unload_overwrite: true` to replace an existing file. An
  existing FIFO is always accepted.
  With `unload_timestamp: true`, an unload to a taken name writes to `NAME.YYYYMMDD-HHMMSS`
  (local time), then `.2`, `.3`, ..., and a warning names that file.
  `unload_overwrite: true` wins when both options are set.
  Known limits: Erlang has no O_NOFOLLOW open. The driver checks the name
  before the open, and the opened handle (fstat) after it. A symbolic link
  swapped in during the open is refused before any byte is written, but the
  open can create an empty file at the target of a dangling link. A FIFO with
  no reader fails after 5 s, not at once. A log or bad file that the server names
  is never replaced, never appended to and never follows a symbolic link.
  When the name exists, the driver writes the log to the first free name of
  `NAME.2`, `NAME.3`, ..., and a warning names that file. The load succeeds.
- `SmartWire.query_multi(conn, "SELECT 1 AS a; SELECT 2 AS b")` returns
  `{:ok, [result_a, result_b]}`, one result per statement in order. An error
  in any statement returns `{:error, message}`; the statements before it ran.
  `query/2` with several statements returns the last result that has
  columns. Its `update_count`, and the count of `execute/2`, is the TOTAL of
  the INSERT, UPDATE and DELETE statements (#635): `insert 3 rows; update 2
  rows; select 1` gives 5. A text with none of them gives -1 (`execute/2`:
  0). Before #635 it was the count of the last statement that had one.

A refused login keeps the reason of the server (#273): a wrong database
gives `{:error, "authentication failed: FATAL 1:  Database \"X\" does not
exist."}`, a bad password gives the password failure. NPS sends the first
reason as a framed message and the second as bare text; the driver reads
both, never past the message, and waits at most 5 s for it.

Timeout and cancel (#188): a read waits at most `:timeout` milliseconds
(connect option, default 30 000). When a statement runs longer, the driver
does not close the socket, because NPS 7.2 restarts when a client closes
mid-query. It sends the NPS cancel request on a new connection (in
plaintext, as NPS requires; it carries only the session key), reads the
answer to its end within 10 s, rolls back a transaction that a cancelled
`BEGIN` or `COMMIT` left open, and returns `{:error, "timeout: ..."}`. Only
if that fails does it close the connection. `SmartWire.cancel(conn)` stops
a running statement from another process. If the statement has not ended
5 s after the cancel request, the driver sends it once more, because a first
cancel can be lost. The cancel request goes to the connected peer address,
not to a new DNS lookup. `SmartWire.close(conn)` from another process while
a statement runs cancels and drains that statement first.

Limit: the socket belongs to the process that called `connect/1`. If that
process, or a process that runs a statement, is killed while the statement
runs (`Task.shutdown`, a supervisor kill, a linked crash), the socket closes
under the running query, and an NPS 7.2 system restarts. Do not kill a
process that runs a statement. Call `SmartWire.cancel(conn)` or
`SmartWire.close(conn)` from another process, and let the statement end.

Forward secrecy (#134): NPS 7.2 negotiates TLS 1.2 with RSA key exchange
(`AES256-SHA256`). A recorded session of that kind can be decrypted later with
the server's RSA key. The driver logs one `Logger.warning` per such
connection. Pass `require_forward_secrecy: true` to refuse the session: the
driver closes the socket before any authentication byte and returns
`{:error, message}` with the protocol and cipher. The option also needs a TLS session. With it, `security_level:` 0 asks
for TLS as level 2 does, level 1 is refused before any network I/O, and a
server that declines TLS is refused before any authentication byte.

## API reference

All public functions are in the module `SmartWire`. The connection is the
`%SmartWire{}` struct that `connect/1` returns. Use it from one process at a
time. For transactions, timeout, cancel and unload rules, see
[Quick start](#quick-start). For streaming, see
[Streamed rows](#streamed-rows-816).

### `SmartWire.connect/1` options

`connect(opts)` takes a keyword list and returns `{:ok, %SmartWire{}}` or
`{:error, message}`. A missing `:host`, `:database`, `:user` or `:password`
raises `KeyError` (with `kerberos: true` there is no `:password`). An unknown key returns `{:error, message}` before any
network I/O, with a "did you mean" hint when a known key is close.

| Option | Type | Default | Purpose |
|---|---|---|---|
| `:host` | string | required | Netezza host name. |
| `:database` | string | required | Database name. |
| `:user` | string | required | User name. |
| `:password` | string | required | Password. Not with `kerberos: true`. |
| `:kerberos` | boolean | `false` | Log in with the Kerberos ticket of this user. See [Kerberos](#kerberos). |
| `:session` | map or keyword list | none | Session settings. See [Session settings](#session-settings-1073). |
| `:json_encoding` | string or atom | `"auto"` | Decode of JSON, JSONB and JSONPATH: `auto`, `utf8` or `latin9`. See [JSON values](#json-values-1063). |
| `:port` | integer 1..65535 | `5480` | Appliance port. |
| `:security_level` | integer 0..3 | `0` | `0` prefer unsecured, `1` only unsecured, `2` prefer TLS, `3` only TLS. |
| `:ssl_verify` | string | `"none"` | `"none"`, `"ca"` or `"full"`. |
| `:ssl_root_cert` | string | none | PEM file of the appliance certificate or its CA. |
| `:require_forward_secrecy` | boolean | `false` | Refuse a TLS session without forward secrecy. A non-boolean raises `ArgumentError`. |
| `:local_data_dir` | string | none | Confines external-table file access to this directory. It must exist. |
| `:unload_overwrite` | boolean | `false` | Replace an existing unload file. |
| `:unload_timestamp` | boolean | `false` | Write to `NAME.YYYYMMDD-HHMMSS` when the unload name is taken. |
| `:timeout` | integer, ms | `30_000` | Longest wait for the server. Then the driver cancels the statement. |
| `:drain_timeout` | integer, ms | `60_000` | Longest wait with no data when the driver drains an answer after an early end. |
| `:tcp_keepalive` | boolean | `true` | TCP keepalive. |
| `:tcp_keepalive_idle` | integer 1..32767, s | `60` | Idle time before the first probe. |
| `:tcp_keepalive_interval` | integer 1..32767, s | `15` | Time between probes. |
| `:tcp_keepalive_count` | integer 1..127 | `4` | Failed probes before the drop. |
| `:char_varchar_encoding` | string or atom | `"latin9"` | Decode of CHAR, VARCHAR and VARFIXEDCHAR: `latin9`, `latin1` or `utf8`. See [CHAR and VARCHAR encoding](#char-and-varchar-encoding-954). |

`:unload_overwrite` and `:unload_timestamp` accept only `true` or `false`.
Another value returns `{:error, message}`. `:ssl_verify` or `:ssl_root_cert`
with `security_level: 1` returns an error before any network I/O.

```elixir
{:ok, conn} = SmartWire.connect(host: "nps-host", database: "DEV",
                                user: "admin", password: "secret",
                                security_level: 2, ssl_verify: "ca",
                                ssl_root_cert: "/path/to/nps.pem")
```

### Functions

| Function | Returns | Purpose |
|---|---|---|
| `connect(opts)` | `{:ok, conn}` or `{:error, message}` | Open a connection. |
| `fetch_peer_certificate(opts)` | `{:ok, pem}` or `{:error, reason}` | Fetch the TLS certificate of the appliance without verification (trust on first use). `opts` are the options of `connect/1`. The function ignores `:ssl_verify` and `:ssl_root_cert`, and forces `security_level: 2`. |
| `close(conn)` | `:ok` | Close the connection. It cancels and drains a running statement first. |
| `query(conn, sql)` | `{:ok, %SmartWire.Result{}}` or `{:error, message}` | Run `sql`. A text with several statements gives the last result that has columns. |
| `query!(conn, sql)` | `%SmartWire.Result{}` | As `query/2`. Raises `SmartWire.Error` on failure. |
| `query_multi(conn, sql)` | `{:ok, [%SmartWire.Result{}]}` or `{:error, message}` | One result for each statement, in order. `[]` for a text with no statement. |
| `query_multi!(conn, sql)` | `[%SmartWire.Result{}]` | As `query_multi/2`. Raises `SmartWire.Error` on failure. |
| `query_params(conn, sql, params)` | `{:ok, result}` or `{:error, message}` | Run `sql` with `?` placeholders bound by client-side quoting. `nil` binds as NULL. |
| `execute(conn, sql)` | `{:ok, count}` or `{:error, message}` | Total row count of INSERT, UPDATE and DELETE (`0` when there is none). |
| `execute!(conn, sql)` | `count` | As `execute/2`. Raises `SmartWire.Error` on failure. |
| `stream(conn, sql, opts \\ [])` | `SmartWire.RowStream` (an `Enumerable`) | Run a query and give its rows lazily. |
| `transaction_status(conn)` | `:idle`, `:active` or `:failed` | The transaction state that the driver keeps. |
| `cancel(conn)` | `boolean` | Stop the statement that runs on `conn`. Call it from another process. `false` when none runs. |
| `forward_secret?(protocol, key_exchange)` | `boolean` | `true` when a TLS session with this protocol and key exchange has forward secrecy. |

Empty or blank SQL returns `{:error, "empty SQL statement: ..."}` and sends
nothing. A call on a closed connection returns `{:error, "connection is closed"}`.

`stream/3` options:

| Option | Type | Default | Purpose |
|---|---|---|---|
| `:batch_size` | integer | `1000` | Rows to read from the socket in one batch. |
| `:with_columns` | boolean | `false` | Emit `{:columns, [{name, oid}]}` before the rows of each result set. |
| `:timeout` | integer, ms | `conn.timeout` | One budget for all waits for the server. |
| `:drain_timeout` | integer, ms | `conn.drain_timeout` | Longest wait with no data when the driver drains after an early end. |

A `stream/3` failure raises `SmartWire.Error`.

```elixir
{:ok, res} = SmartWire.query_params(conn, "SELECT * FROM customers WHERE name = ?", ["O'Brien"])
SmartWire.stream(conn, "SELECT id, name FROM big", batch_size: 500)
|> Enum.take(10)
```

### Types

`SmartWire.Result` struct:

| Field | Type | Default | Meaning |
|---|---|---|---|
| `columns` | `[{name, type_oid}]` | `[]` | Column names and type OIDs. |
| `rows` | `[[String.t() \| nil]]` | `[]` | Row values as text. `nil` is SQL NULL. |
| `update_count` | integer | `-1` | Total row count of INSERT, UPDATE and DELETE. `-1` when none. |

`SmartWire.Error` exception, fields `message`, `sqlstate` and `rule`.
`sqlstate` is the code from `error-rules.json`, and `rule` is the `rule_order`
of the row that matched. Both are `nil` when no row matches.
`SmartWire.Error.map_sqlstate(text)` returns `{sqlstate, rule_order}` or
`{nil, nil}`.

`SmartWire.RowStream` is the `Enumerable` that `stream/3` returns. It has no
`count`, `member?` or `slice` shortcut.

## Streamed rows (#816)

`query/2` keeps the whole result in memory. `SmartWire.stream/3` gives the
rows as a lazy `Stream`. The driver reads rows from the socket only when the
stream asks for them, `batch_size` rows (default 1000) at a time, so the
memory stays flat for any row count. Live on NPS 11.2, 1,048,576 rows: the
stream added no measurable peak memory, `query/2` added about 138 MB.

```elixir
SmartWire.stream(conn, "SELECT id, name FROM customers", batch_size: 1000)
|> Stream.each(&IO.inspect/1)
|> Stream.run()

# with_columns: true gives {:columns, [{name, oid}]} before the rows
```

Rules:

- `timeout:` (default: the connection timeout) is one budget for all the
  waits for the server of the statement, not a new limit per read: a server
  that sends one row every 29 s with a timeout of 30 s times out at the
  second row. The time that your code spends between rows never counts.
  When the budget is used up, the driver sends a cancel request and drains
  the answer.
- When your own code raises during the stream, you get your exception. A
  failed drain after it is only logged.
- An early end (`Enum.take/2`, a halt, an exception in your code, an exit of
  your process, or `close/1` of the connection) sends NO cancel request. The
  driver reads the rest of the answer and drops it. `drain_timeout:` (ms,
  default 60000; a `connect/1` option and a `stream/3` option) is the limit
  for a wait with no data. It restarts at each message, so a slow answer
  that still comes is read to its end. When the limit passes, the driver
  closes the connection and the early end raises `SmartWire.Error`: the
  server may still run the statement, and it rolls back an open
  transaction. An exit of your process has no caller for the error: the
  driver logs it. It never closes the socket in the middle of an answer
  while data still comes: a close there restarts NPS 7.2 (#188).
- While a stream is open, every other statement on the connection returns
  `{:error, "busy: ..."}` and the driver sends nothing.
- A failure raises `SmartWire.Error` with `sqlstate`. A connection that is
  closed or lost before the end of the answer raises; it never reads as the
  end of the rows.
- A reader process reads the socket for the stream. When your process owns
  the socket (it called `connect/1`), the reader owns it while the stream is
  open, so the exit of your process cannot close the socket in the middle of
  an answer. `close/1` from another process makes the reader drain under
  the same `drain_timeout` rule, waits for it, and raises the same drain
  error only when the limit passes; it never cancels the stream.

## SQLSTATE of a server error (#817)

NPS sends no SQLSTATE. The driver maps the server text with the rows of
`lib/smart_wire/error-rules.json`, a byte-equal copy of the Python driver's
table. The first active row in `rule_order` whose `match` is in the text
(case ignored) gives the code. With no match the code is `nil`. The text
stays unchanged.

`query/2`, `query_multi/2` and `execute/2` keep `{:error, message}`. Use
`query!/2`, `query_multi!/2` or `execute!/2` to get the code: they raise
`%SmartWire.Error{message, sqlstate, rule}`.

```elixir
try do
  SmartWire.query!(conn, "SELECT 1/0")
rescue
  e in SmartWire.Error -> {e.sqlstate, e.message}   # {"22012", "ERROR:  Divide by 0"}
end
```

## Feature matrix (all live-tested on NPS 7.2 and 11.2)

| Capability | Status |
|---|---|
| Connect + authenticate (MD5 / SHA-256, negotiated) | ✅ |
| Full type decoding incl. real-table scans (dbos tuples) | ✅ |
| Injection-safe `?` parameters | ✅ |
| Affected-row counts | ✅ |
| External tables (bulk load AND unload) + .nzlog/.nzbad | ✅ |
| TLS (`security_level:` 2/3, incl. NPS 7 legacy TLS + weak certs) | ✅ |
| Multilingual correctness (€, accented, CJK, quotes) | ✅ |
| DBConnection pool, transactions, streams, typed values (#987) | ✅ |
| Kerberos authentication with mutual authentication (#1072) | ✅ Linux and macOS, with the helper program |
| Session settings, query timeout, notices (#1073) | ✅ |
| Catalog API and DDL reconstruction (#1039) | ✅ |

## BOOLEAN and VARBINARY with no FROM (#668)

A query with no FROM clause gives the same value as the table path: BOOLEAN
is `"true"` or `"false"`, VARBINARY is a binary of the raw bytes. A VARBINARY
text that is not `X'<hex>'` is an error.

## CHAR and VARCHAR encoding (#954)

NPS stores CHAR, VARCHAR and VARFIXEDCHAR in one byte per character,
normally LATIN9. Some databases hold LATIN1 or raw UTF-8 bytes in these
types. The connect option `:char_varchar_encoding` tells the driver how to
decode them.

| Value | Decode |
|---|---|
| `latin9`, `latin-9`, `iso-8859-15` (default) | ISO-8859-15 |
| `latin1`, `latin`, `iso-8859-1` | ISO-8859-1 |
| `utf8`, `utf-8` | UTF-8 |

- The value is a string or an atom, case ignored (`"UTF-8"`, `:utf8`).
- Any other value returns `{:error, message}` before any network I/O. The
  driver never falls back to LATIN9.
- An untyped literal (DBOS type 18) decodes as VARCHAR, with this option.
- NCHAR and NVARCHAR are always UTF-8 (#1003). JSON, JSONB and JSONPATH
  follow `json_encoding` (see [JSON values](#json-values-1063)).
- A query with no FROM sends its rows as text in the session encoding
  (UTF-8). The option does not apply to these rows.
- Bytes that are not valid UTF-8 in a value that must be UTF-8 (NCHAR,
  NVARCHAR, every value of a row with no FROM that is not a JSON type), in
  a JSON value under `json_encoding: "utf8"`, or in a CHAR or VARCHAR value
  under `utf8`, make the call return
  `{:error, message}`. The message names the column, and
  `query!/2` raises `SmartWire.Error` with `sqlstate` `"22021"`. The
  driver first reads the rest of the answer and sends no cancel request,
  so the connection stays open. The value never becomes `nil`, an empty
  string or a replacement character.
- The server ran the whole SQL text. The decode error does not fail an
  open transaction.
- When the server also sends an error in the rest of the answer, the error
  has the server text and its SQLSTATE, and the transaction is failed.
- In `stream/3`, the rows before the bad value come first. The error comes
  when the caller asks for the bad row. A caller that stops before the bad
  row gets no error.

```elixir
{:ok, conn} = SmartWire.connect(host: "nps-host", database: "DEV",
                                user: "admin", password: "secret",
                                char_varchar_encoding: "utf8")
conn.char_varchar_encoding  # :utf8
```

## Session start (#1024)

After the login the driver sends these statements, in this order:
`set client_version = 'Release 12.0.5.0'` (the same value in every
SmartWire driver: NPS 11.2 then gives JSON, JSONB and JSONPATH values with
their real types), `set nz_encoding to 'utf8'` and
`set DateStyle to 'ISO'`. A refused statement fails the connect.

## DBConnection: pool, transactions, streams, typed values (#987)

Add the two optional packages next to the driver:

```elixir
defp deps do
  [{:smart_wire, path: "/path/to/smartwire-drivers/smartwire-elixir"},
   {:db_connection, "~> 2.7"},
   {:decimal, ">= 3.2.1 and < 4.0.0"}]
end
```

```elixir
{:ok, pool} = SmartWire.DB.start_link(host: "nps-host", database: "SALES",
                                      user: "u", password: "p", pool_size: 5)
{:ok, r} = SmartWire.DB.query(pool, "SELECT id, amount FROM t WHERE id = ?", [7])
r.rows  # [[7, Decimal.new("12.50")]]

{:ok, n} = SmartWire.DB.transaction(pool, fn conn ->
  SmartWire.DB.query!(conn, "INSERT INTO t VALUES (?, ?)", [8, Decimal.new("1.50")]).num_rows
end)

{:ok, ids} = SmartWire.DB.transaction(pool, fn conn ->
  SmartWire.DB.stream(conn, "SELECT id FROM t", [], max_rows: 500)
  |> Enum.flat_map(& &1.rows)
end)
```

`SmartWire.Protocol` implements the `DBConnection` behaviour and
`SmartWire.Query` the `DBConnection.Query` protocol, so a library that
takes a `DBConnection` module can use it directly.

Options: every option of `SmartWire.connect/1` except `:timeout`, every
`DBConnection` start option, `:statement_timeout` (ms, default 30000: after
it the driver cancels the statement and drains the answer) and `:types`
(`:elixir`, the default, or `:text`). An unknown option raises
`ArgumentError`. `DBConnection`'s own `:timeout` (default 15000 ms) bounds
the whole call: set it above `:statement_timeout` plus 20 s.

Typed values (`SmartWire.Types`):

| NPS type | Elixir term |
|---|---|
| BYTEINT, SMALLINT, INTEGER, BIGINT | integer |
| REAL, DOUBLE PRECISION | float, or `:NaN`, `:inf`, `:"-inf"` |
| NUMERIC | `Decimal` |
| BOOLEAN | `true` / `false` |
| DATE | `Date` (1 BC is year 0) |
| TIME | `Time` |
| TIMESTAMP | `NaiveDateTime` |
| TIME WITH TIME ZONE | `{Time, offset_seconds}` |
| INTERVAL | `%SmartWire.Interval{months, microseconds}` |
| VARBINARY, ST_GEOMETRY | binary |
| every text type | `String.t()` |

Rules of the pool:

- Use `SmartWire.DB.transaction/3`. A BEGIN, COMMIT, ROLLBACK, START, END or
  ABORT statement in a query is refused, and nothing is sent. A query that
  still leaves a transaction open outside `transaction/3` is rolled back
  and returns an error (SQLSTATE 25000). A failed statement in a
  transaction makes the transaction return `{:error, :rollback}`: the
  driver never sends COMMIT for it.
- A statement that can change the session (SET, RESET, ALTER SESSION, CALL,
  EXEC, EXECUTE, CREATE TEMP, SELECT ... INTO TEMP, or a keyword that the
  driver does not know) closes that session after the statement, or at the
  end of its transaction. The pool opens a new session, so the next borrower
  never gets a changed one. Put session settings in `:after_connect`: its
  statements do not close the session. A procedure called inside a SELECT
  is not seen.
- Each statement runs in a process of its own. When the caller exits during
  a statement, that process reads the answer to its end, and the pool
  cancels the statement and waits for its end before it closes the socket
  (a close under a running query restarts NPS 7.2, #188).
- A stream must run inside `transaction/3` or `DBConnection.run/3`. An early
  end reads the rest of the answer and drops it, with no cancel (#816). A
  statement that changes the session cannot run as a stream.

## JSON values (#1063)

NPS sends a JSON, JSONB or JSONPATH value as LATIN9 bytes when each
character of the value fits LATIN9, and as UTF-8 bytes when one does not.
The connect option `json_encoding` selects the decode:

| Value | Decode |
|---|---|
| `auto` (default) | UTF-8 when the bytes are valid UTF-8, else LATIN9. Never an error. |
| `utf8`, `utf-8` | UTF-8 only. Other bytes are SQLSTATE 22021, with the rules of [CHAR and VARCHAR encoding](#char-and-varchar-encoding-954). |
| `latin9`, `latin-9`, `iso-8859-15` | LATIN9 only. |

- The value is a string or an atom, case ignored. Any other value returns
  `{:error, message}` before any network I/O.
- The limit of `auto`: LATIN9 bytes that are also valid UTF-8 read as
  UTF-8. The two bytes `C3 A9` read as `é`, not as `Ã©`. Such a value is
  rare in JSON text. Use `latin9` when your data has it.
- NPS 7.2 has no JSON types.

## Session settings (#1073)

The driver applies session settings after the login, one statement for
each setting, in the order of the settings catalog. The catalog is the
file `priv/session-settings.json`, a copy of the file that all SmartWire
drivers share. The contract is `docs/session-settings.md` of the
repository.

Sources, lowest priority first:

1. The machine file `/etc/smartwire/session.conf`
   (`SMARTWIRE_SESSION_MACHINE_FILE` names another file; an empty value
   switches the file off).
2. The user file `~/.smartwire/session.conf`
   (`SMARTWIRE_SESSION_USER_FILE`, with the same rules).
3. The environment: `SMARTWIRE_SESSION_<NAME>`, for example
   `SMARTWIRE_SESSION_TIME_ZONE=Europe/Warsaw`.
4. The connect option: `session: %{time_zone: "UTC", priority: "LOW"}`.

```elixir
{:ok, conn} = SmartWire.connect(host: "nps-host", database: "DEV", user: "admin", password: "secret",
                                session: %{time_zone: "Europe/Warsaw", query_timeout: 600})
```

- A file has the sections `[default]` and `[host:port/database]`. The
  driver refuses a file that is a symbolic link, that the group or the
  world can write, or that another user owns. The machine file must belong
  to root. On Windows the driver cannot read the owner and the access list
  of a file, so it refuses a session file that exists there: use the
  environment or the connect option.
- A name that the catalog does not have, a value of the wrong type, a
  value out of range, and a setting given twice in one source are errors
  before any network I/O. The message names the source.
- A value never reaches the SQL text as it is: the driver makes a literal
  by the type of the catalog row. `time_zone` takes only a zone name that
  this computer knows, never an offset.
- A setting that the server refuses fails `connect/1`. The message names
  the setting and its source, and the driver closes the connection.
- `SMARTWIRE_SESSION_CATALOG` names a site catalog that replaces the
  shipped one. It has the same trust rules as the machine file.

### Query timeout

`query_timeout` is a client setting, in seconds; 0 means no limit. When a
statement runs longer, the driver sends the NPS cancel request and the
call returns `{:error, "timeout: the query timeout expired ..."}`. The
connection stays open.

```elixir
SmartWire.query(SmartWire.put_query_timeout(conn, 5), "SELECT ...")   # 5 s for this call
SmartWire.cancel(conn)                                                # from another process
```

- `put_query_timeout/2` returns the connection with another value; the
  session setting gives the default.
- In `stream/3` the query timeout bounds each wait of the reader.
- A connection through a proxy that gives no cancel key cannot cancel.
  There, a statement with a query timeout fails before the driver sends
  it, and `cancel/1` raises `SmartWire.Error` while a statement runs.
- The driver sends no cancel request after it has read the complete
  answer of the statement (#1068): such a request would abort the NEXT
  statement or an open transaction. `cancel/1` then returns `false`.
- When a cancel request and the end of the statement cross inside a
  transaction, the server can abort the transaction after the answer. The
  driver finds that late error before the next statement, marks the
  transaction failed, and a COMMIT returns SQLSTATE 40000: it never
  reports a commit that did not happen.

### Notices

A `%SmartWire.Result{}` has the field `notices`: the NOTICE texts that the
server sent for the statement, oldest first, at most the last 100. `SHOW`
answers with a notice.

## Catalog API and DDL (#1039)

`SmartWire.Catalog` lists the objects of a database and gives the DDL of
an object. Every query and every DDL rule comes from the file
`priv/catalog-queries.json`, a copy of the file that all SmartWire drivers
share; the module holds no catalog SQL.

```elixir
alias SmartWire.Catalog
Catalog.databases(conn)
Catalog.schemas(conn)
Catalog.tables(conn, schema_pattern: "ADMIN", table_pattern: "ORD%")
Catalog.views(conn, schema_pattern: "ADMIN")
Catalog.columns(conn, schema: "ADMIN", relation: "ORDERS")
Catalog.keys(conn, schema: "ADMIN", relation: "ORDERS")      # primary, unique, foreign, referencing
Catalog.procedures(conn); Catalog.synonyms(conn); Catalog.sequences(conn)
Catalog.ddl(conn, :table, schema: "ADMIN", relation: "ORDERS")   # a list of statements
Catalog.ddl_text(conn, :view, schema: "ADMIN", view: "V1")
Catalog.ddl(conn, :procedure, schema: "ADMIN", procedure: "P1", arguments: "(INTEGER)")
Catalog.ddl(conn, :sequence, database: "DEV", schema: "ADMIN", sequence: "SEQ1")
Catalog.ddl(conn, :synonym, schema: "ADMIN", synonym: "S1")
Catalog.ddl(conn, :external_table, schema: "ADMIN", relation: "EXT1")
```

More lists, each with one example:

```elixir
Catalog.table_sizes(conn, schema_pattern: "ADMIN")       # allocated_bytes, used_bytes, skew; nil = no storage
Catalog.sessions(conn)                                    # a user without ADMIN sees only its own sessions
Catalog.running_queries(conn)                             # [] is a valid answer
Catalog.query_history(conn, user_pattern: "ADMIN")        # newest first
Catalog.users(conn); Catalog.groups(conn)
Catalog.group_members(conn, group_pattern: "ANALYSTS")
Catalog.functions(conn, schema_pattern: "ADMIN")          # user-defined; min_objid: 0 adds built-in
Catalog.aggregates(conn, schema_pattern: "ADMIN")
Catalog.objects(conn, object_pattern: "ORD%", objtype_pattern: "VIEW")
Catalog.plain_views(conn, schema_pattern: "ADMIN")        # no materialized or system view
Catalog.external_table(conn, schema: "ADMIN", relation: "EXT1")   # one row: dataobject and each option
```

`Catalog.export_ddl/3` gives the DDL of a whole schema as a list of
statements, in the order in which they must run. The order is data: the
`ddl.export` section of the file.

```elixir
Catalog.export_ddl(conn, "ADMIN")
Catalog.export_ddl(conn, "ADMIN", database: "SALES", objects: [:table, :view])
```

- The export holds six kinds: sequence, table, external_table, view,
  procedure and synonym. It does not export functions, aggregates,
  libraries or materialized views. A schema that holds them is not an error.
- A schema that does not exist raises `SmartWire.Error`. The schema is a
  name as SQL reads it (see the rule of names below): `"admin"` exports
  `ADMIN`, and the quoted `~s("admin")` finds no schema on an UPPERCASE
  system.
- `objects:` is a list of kinds. A plain text, an empty list and an unknown
  kind raise.
- A rule that refuses an object (for example a fixed-length external table)
  stops the export with an error that names the object. The call never
  returns a partial list.

- A row is a map from the column name in lower case to the text of the
  value; `nil` is SQL NULL.
- A failed read raises `SmartWire.Error`. It never returns an empty list.
  A lookup of one object that does not exist raises too.
- Names (the rule of the named functions). A named function (a list, `columns`,
  `keys`, `external_table`, `ddl`, `export_ddl`) reads a name and a LIKE
  pattern as an SQL statement reads it. The driver reads the
  `identifier_case` of the server once for each connection (`UPPERCASE` on
  NPS) and folds a plain name with it: `admin` finds `ADMIN`, and
  `"icx_straße"` finds `ICX_STRAßE` (the fold works on each character). A
  name in double quotes keeps its case: `~s("MixedCase")` finds `MixedCase`,
  `""` is one quote, and `~s("O'Brien")` is `O'Brien`. A quote that is not
  closed, and a lone quote inside a quoted name, raise. A call with only
  quoted names reads no `identifier_case`. `Catalog.fetch/3` (the generic
  call) does not fold: it takes a name as NPS stores it. A tool that lists
  objects and then asks for the DDL of each one passes the stored name in
  double quotes. `Catalog.fold_name/2` is the one fold function (for a
  connection and a name); the bulk load uses it too.
- `Catalog.keys/2` of a table that does not exist raises: "no keys" never
  hides a wrong name.
- The DDL render does not trust catalog text. A column default, a view
  definition, a type text or a procedure body can be written by another user.
  The driver refuses a `;` outside a literal, a quoted name or a comment
  (a view definition may end with one), a literal, quoted name or block
  comment that does not end, a `--` comment that runs to the end of the text,
  a NUL, and `END_PROC` inside a procedure body. A NULL value in a literal or
  name placeholder of a DDL rule is an error, never empty text. NPS nests
  `/* */` comments and ends a `--` comment at `\r` or `\n`; every scanner of
  the driver follows both rules.
- A `*_pattern` parameter is a LIKE pattern. `Catalog.like_escape/1` makes
  a pattern that matches one name as it is (`_` and `%` are wildcards).
- `database:` reads the catalog of another database.
  `Catalog.all_databases(conn, "tables", ...)` reads all databases and
  names each database that the server refused to this user.
- The table DDL has the columns, the types, NOT NULL, DEFAULT, the
  constraints, DISTRIBUTE ON, ORGANIZE ON and the comments. It covers a
  permanent table. The `:external_table` DDL has the columns and the USING
  options. A fixed-length, compressed or cloud external table raises, because
  the file does not rebuild it.

## Bulk load (section 7)

`SmartWire.load_rows/4` loads rows from memory, and `SmartWire.load_csv/4`
loads a CSV file. Both send ONE external-table statement. The rules (types,
escapes, encodings, USING options) are data in `priv/bulk-load.json`, a
copy of the file that all SmartWire drivers share.

```elixir
{:ok, r} = SmartWire.load_rows(conn, "orders", [[1, "a"], [2, nil]], columns: ["id", "name"])
r.inserted   # 2, from the command tag of the server

{:ok, r} = SmartWire.load_csv(conn, "orders", "/data/orders.csv", max_errors: 10)
r.rejected   # the rows that the server left out
r.bad_rows   # [%{row: 7, line: 8, column: "AMOUNT", column_type: "NUMERIC(10,2)", reason: "..."}]
```

- The result is `%SmartWire.LoadResult{table, sent, inserted, rejected,
  created, bad_rows}`. `load_rows/4` and `load_csv/4` never raise: every
  failure is `{:error, exception}`. `load_rows!/4` and `load_csv!/4` return
  the result and raise.
- `max_errors:` is 0 by default: one bad row fails the whole load, and
  nothing stays. The error message names each bad row by its row, CSV
  line, column and column type, with the fixed text "refused by the
  server". It holds no part of the server reason, because that text can
  hold a field value. Its `sqlstate` is "22000". The `bad_rows` field holds
  the full server reason. Only a DEBUG log line shows it.
- A new table gets the types from the `type_rules` of the file. The load
  reads EVERY value before it decides, never a sample. `columns:` with
  `{name, type}` pairs gives the types yourself.
- An existing table keeps its types. VARCHAR gets LATIN9 and NVARCHAR gets
  UTF-8. A value that the column encoding cannot hold fails before the
  load starts.
- Elixir has one type for text and bytes. A binary that is valid UTF-8 is
  text; a binary that is not is bytes. A new column that gets both raises:
  give its type in `columns:`, for example `{"raw", "VARBINARY(100)"}`.
- NULL, the empty string, a backslash, the delimiter, CR, LF and the text of
  the NULL marker load back exactly.
- Names follow the SQL rules: `orders` loads `ORDERS`, `~s("orders")` loads
  `orders`, and `straße` loads `STRAßE`. A plain name with a `.` is refused:
  give `schema:` or quote the name.
- Under autocommit the load runs CREATE TABLE and INSERT in one transaction
  of its own. In an open transaction it never commits, and a table that it
  created does not stay after a failure.
- The data file is in a new private directory (mode 0700, file mode 0600)
  in the temporary directory or in `local_data_dir`. The driver always
  deletes the directory. During the load statement the driver serves only
  that file to the server and accepts logs only for that directory. A
  request for another file fails the load.
- The driver checks that the bytes it sends have the size and the SHA-256
  of the bytes that the load wrote. On a mismatch it fails the statement,
  and nothing is loaded. On Windows Erlang gives inode 0 for every file, so
  this check is the proof there. It proves what the server got. It does not
  prove from which file name the bytes came.
- `load_csv/4`: the file is UTF-8 (a BOM is removed); `header:` (default
  true), `delimiter:` (default `,`), `quote:` (default `"`). An unquoted
  empty field is NULL; a quoted empty field is the empty string.
- The DBConnection layer has no load call. Use a `SmartWire` connection.

## Transactions, on_connect and the command tag (section 6)

```elixir
{:ok, n} = SmartWire.transaction(conn, fn c ->
  SmartWire.execute!(c, "INSERT INTO t VALUES (1)")
  SmartWire.execute!(c, "INSERT INTO t VALUES (2)")
end)

{:ok, conn} = SmartWire.connect(host: "nps-host", database: "DEV", user: "u", password: "p",
                                on_connect: fn c -> SmartWire.execute!(c, "SET ...") end)

{:ok, res} = SmartWire.query(conn, "INSERT INTO t VALUES (3)")
res.command_tag    # "INSERT 0 1"
{:ok, _} = SmartWire.callproc(conn, "ADMIN.MY_PROC", [1, "text"])
```

- `transaction/2` sends `BEGIN`, calls the function, and sends `COMMIT`. It
  returns `{:ok, result}`. An exception, throw or exit in the function
  sends `ROLLBACK` and goes on unchanged; a failed `ROLLBACK` is a warning
  and never hides that error. When a statement failed and the function
  caught the error, the end raises `SmartWire.Error` (SQLSTATE 40000) and
  never reports success. NPS has no savepoints: a nested block and a block
  inside an open or failed transaction raise and send nothing. `BEGIN`,
  `START`, `COMMIT`, `END`, `ROLLBACK` and `ABORT` as SQL text inside the
  block return an error and send nothing. For a pool, use
  `SmartWire.DB.transaction/3`.
- `:on_connect` is a function of one argument, the new connection. It runs
  after the login and before `connect/1` returns. It raises: the driver
  closes the connection and raises again. It returns `{:error, reason}`
  (for example the result of a failed `query/2`): the driver closes the
  connection and `connect/1` returns `{:error, message}`. It leaves a
  transaction open: the driver closes the connection and returns an error.
  A value that is no one-argument function returns an error before any
  network I/O. A `SmartWire.DB` pool passes it on to each connection.
- `%SmartWire.Result{}.command_tag` is the tag of the statement (`"INSERT 0
  5"`, `"SELECT"`, ...), or `nil`. For `query/2` of several statements it is
  the tag of the last one.
- `callproc/3` runs `CALL name(?, ...)` with the values bound. `name` is
  `NAME`, `SCHEMA.NAME` or a quoted part; another text returns an error and
  sends nothing.
- There is no cursor row number (results are lists or streams) and no pool
  of its own to give statistics: the pool is `DBConnection`.

## Kerberos

`kerberos: true` logs in with the Kerberos ticket of the user (#1072):

```elixir
{:ok, conn} = SmartWire.connect(host: "nps-host.example.com", database: "DEV",
                                user: "adam", kerberos: true, security_level: 3)
```

- The driver requires mutual authentication: the server must prove its
  identity with its Kerberos key. A server that does not is refused.
- With `kerberos: true` the driver never sends a password. A server that
  asks for a password, or that lets the client in with no Kerberos
  exchange, is refused. `kerberos: true` together with `:password` is an
  error before any network I/O.
- Without `kerberos: true` the driver never starts Kerberos by itself.
- `:host` must be the name of the server principal
  (`netezza/<host>@REALM`), as a rule the full host name.
- The user needs a ticket (`kinit`). The ticket cache is the one of the
  process (`KRB5CCNAME`).

The BEAM cannot call the system GSSAPI library, so the driver starts a
small helper program for the login and stops it after the login. The
helper loads the GSSAPI library of the system (MIT Kerberos or Heimdal,
`libgssapi_krb5`). Build it once:

```sh
mix smart_wire.gss_helper      # writes priv/smartwire-gss-helper
# or, with no mix:
cc -O2 -o smartwire-gss-helper c_src/smartwire_gss_helper.c -ldl
```

The driver looks for the helper in this order: the application setting
`config :smart_wire, gss_helper: "/abs/path/smartwire-gss-helper"`, the
environment variable `SMARTWIRE_GSS_HELPER`, the `priv` folder of the
application, `/usr/local/libexec/smartwire/` and `/usr/libexec/smartwire/`.
No connect option and no session file names the helper, and the driver
never searches `PATH`: a connection text cannot make the driver run a
program.

Limits: Linux and macOS only. On Windows there is no helper (it would need
SSPI). The driver supports the Kerberos 5 login of NPS (authentication
code 2). It refuses the GSS login (code 7): NPS gives no proof of its
identity there.

External tables (`REMOTESOURCE 'odbc'`):

```elixir
{:ok, _} = SmartWire.execute(conn,
  "CREATE EXTERNAL TABLE '/data/out.dat' " <>
  "USING (REMOTESOURCE 'odbc' DELIMITER '|') AS SELECT * FROM t")
```

The connection struct is used from one process at a time (the protocol is
strictly request/response) - wrap it in a GenServer or pool for sharing.
hex.pm publication coming soon; until then add this repo as a `:path` dep.

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. Part of our native-drivers programme.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
