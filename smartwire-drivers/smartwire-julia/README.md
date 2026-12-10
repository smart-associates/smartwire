# SmartWire.jl - pure-Julia driver for IBM® Netezza®

Query IBM Netezza (NPS) from Julia with **zero registry packages**: the NPS
wire protocol implemented on Julia's standard library (Sockets, SHA,
Base64), TLS via a direct `ccall` into the system libssl. No ODBC, no
build step, installs where `Pkg.add` cannot reach.

Verified live against classic **NPS 7.2** (MD5 auth) and current
**NPS 11.2** (SHA-256 auth) from the same code path.

## Install

There is no registry package, and `Pkg.add` and `Pkg.develop` do not work for
this folder. Load the source file with `include`, and give the full path to it
when your script is in another folder:

```julia
include("/path/to/smartwire-drivers/smartwire-julia/src/SmartWire.jl")
using .SmartWire
```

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

Registry publication coming soon. Until then: `include` the single source
file, or `Pkg.develop(path=...)` this directory.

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

## BOOLEAN and VARBINARY with no FROM (#667)

A query with no FROM clause gives the same value as the table path: BOOLEAN
is `"true"` or `"false"`, VARBINARY is a `String` of the raw bytes. A
VARBINARY text that is not `X'<hex>'` throws `SmartWireError`.

## TCP keepalive (#257)

`connect` turns TCP keepalive on by default: first probe after 60 s idle, then every 15 s, and the connection drops after 4 lost probes. Options: `tcp_keepalive` (default `true`; `false` turns it off), `tcp_keepalive_idle`, `tcp_keepalive_interval`, `tcp_keepalive_count` (positive integers). libuv sets only the idle time, so the driver sets the interval and the count with `setsockopt` on Linux and macOS. On Windows the interval and the count keep the system values.
