# smartwire - Smart Associates pure-Rust driver for IBM® Netezza®

Talk to an IBM Netezza (NPS) appliance from Rust with **zero dependencies**:
no ODBC, no C client libraries, no build scripts. The crate implements the
NPS wire protocol directly over a `TcpStream` - including the handshake
hashes - so it builds fully offline and links into static (musl) binaries
that run in scratch containers.

Verified live against both appliance generations: classic **NPS 7.2** (MD5
auth) and current **NPS 11.2** (SHA-256 auth), from the same code path.

## Quick start

The crate is not on crates.io. Use a path dependency on this folder. The
package name is `smartwire`; the library name, which you import in Rust, is
`smartwire_rs`. A path dependency takes the version from `Cargo.toml`, so it
needs no version number here.

```toml
[dependencies]
smartwire = { path = "/path/to/smartwire-drivers/smartwire-rust" }
```

```rust
use smartwire_rs::{Connection, ConnectOpts, Value};

let mut conn = Connection::connect(&ConnectOpts::new(
    "nps-host", "DEVELOPMENT", "admin", "password"))?;

// Query - values are Option<String> (None = SQL NULL)
let rows = conn.query("SELECT id, name FROM customers")?.unwrap();
for row in &rows.rows {
    println!("{:?} {:?}", row[0], row[1]);
}

// Injection-safe parameters
let rows = conn.query_params(
    "SELECT * FROM customers WHERE name = ?",
    &[Value::Text("O'Brien".into())])?.unwrap();

// DDL/DML - returns the affected-row count. For SQL text with several
// statements it is the TOTAL of the INSERT, UPDATE and DELETE statements
// (3 inserted + 2 updated + a SELECT gives 5); a text with none of them
// gives the count of the last statement (#635). `last_update_count` has
// the same value; every `StatementResult` of query_all() has its own count.
let n = conn.execute("UPDATE customers SET active = false WHERE id = 42")?;
```

## Transactions, notices and multi-statement SQL (#158)

```rust
// Transactions: the guard rolls back when it is dropped without commit().
let mut tx = conn.transaction()?;
tx.execute("INSERT INTO t VALUES (1)")?;
tx.commit()?;
// Or: conn.begin()?; ...; conn.commit()?; / conn.rollback()?;

// EXPLAIN and SHOW answer with notices.
conn.query("EXPLAIN SELECT 1")?;
for n in conn.notices() { println!("{n}"); }

// Every result of multi-statement SQL, in order.
for r in conn.query_all("INSERT INTO t VALUES (2); SELECT * FROM t")? {
    println!("{} {} {:?}", r.tag, r.update_count, r.rows.map(|x| x.rows.len()));
}
```

- After an error inside a transaction, NPS ignores every later statement and
  turns COMMIT into a rollback. The driver follows the state from the command
  tags. It refuses every statement except ROLLBACK with SQLSTATE `25P02` and
  sends nothing. A COMMIT (the API or SQL text) of a failed transaction sends
  ROLLBACK and fails with `40000`. Read the code with `Error::sqlstate()`.
- A COMMIT (the API, or COMMIT and COMMIT WORK as SQL text) also fails with
  `40000` "rolled back, not committed" when the server answers it with the
  tag ROLLBACK, or with the notice "transaction is aborted, COMMIT ignored"
  (NPS 7.2 and 11.2 send this notice when the server aborted the
  transaction). The error keeps the notice text.
- When the connection is lost during COMMIT, before its answer arrives, the
  error is `08007` "commit outcome unknown": the COMMIT may have landed.
  Check the data before you run the transaction again. The driver sends no
  ROLLBACK on the dead socket. When the COMMIT tag arrived before the loss,
  the server committed and the call succeeds.
- `query()` returns one result set. For SQL that gives more than one, it
  fails and names `query_all()`. The driver can count the result sets only
  after the server ran the SQL, so the statements DID run. Read their
  results with `take_partial_results()`.
- After an error in statement k, `take_partial_results()` gives the results
  of the statements before it.
- Measured on NPS 7.2 and 11.2: the server stops at the first failed
  statement and runs none after it. Outside a transaction, each statement
  commits on its own: `INSERT ...; SELECT 1/0` keeps the row. Inside a
  transaction, the error fails it, and the rollback drops the changes.
- `notices()` holds the notices of the last call, for all its statements, at
  most 100 notices and 1 MiB. The oldest drop first.
- Empty or blank SQL, and SQL with a NUL byte, fail on the client and send
  nothing. They do not fail an open transaction.
- An error before the end of the server answer (an I/O error, an unknown
  message, a server cancel) closes the connection. The server then rolls
  back an open transaction.

## Streaming rows (#816)

`query()` reads the whole result into memory. `query_iter()` reads the rows
from the socket one at a time, as you iterate, so memory stays flat for any
count of rows. Measured on NPS 11.2 with 1,000,000 one-column rows: `query()`
raised the peak memory by about 86 MB; `query_iter()` did not raise it.

```rust
let mut rows = conn.query_iter("SELECT id, name FROM big_table")?;
println!("{} columns", rows.columns().len());
for row in rows.by_ref().take(10) {
    let row = row?;               // Vec<Option<String>>, None = SQL NULL
    println!("{:?}", row[0]);
}
rows.finish()?;                   // or drop(rows)
```

- The iterator borrows the connection mutably. The compiler refuses a second
  statement on the connection while the iterator lives.
- A server error ends the iteration with an `Err` item. Then the iterator
  gives `None`, and the connection stays usable.
- A drop (or `finish()`) before the last row reads the rest of the answer and
  drops it. The driver never closes the socket in the middle of an answer:
  on NPS 7.2 that restarts the system (#188). To stop a long answer fast,
  call `rows.cancel_handle()` and `cancel()` before the drop.
- An early end never sends a cancel. The driver only reads the rest.
- `ConnectOpts::drain_timeout` (default 60 s; `Connection::set_drain_timeout`
  changes it) limits that read. The limit starts again at each message from
  the server, so a slow but live answer does not fail. When the server sends
  nothing for this time, the driver closes the connection with an error. The
  server may still run the statement, and it rolls back an open transaction.
- `finish()` gives the outcome of the rest of the answer. A drop cannot.
- The iterator streams ONE result set. SQL with two or more gives an error
  item after the rows of the first. All statements ran. Use `query_all()`.
- The query timeout counts only the time that the driver waits for the
  server (#822). The clock stops while your code holds a row, so a slow
  consumer gets every row. A server that stalls still times out.

## SQLSTATE of an error (#817)

`Error::sqlstate()` gives the SQLSTATE, and `Error::message()` gives the text.
NPS sends no SQLSTATE, so the driver maps the server text with the rows of
`src/error-rules.json`. That file is the same table as the sync Python driver
(#337), and a test fails when the two differ. For example, "relation does not
exist" gives `42P01` and "Divide by 0" gives `22012`. A text that no row
matches gives `None`. The text stays exactly as the server sent it: the code
is not added to it. Driver codes (for example `[25P02] ...`) stay in the text,
as before.

**Breaking change in 0.2.9:** `Error` was the tuple struct `Error(pub String)`.
It is now a struct with private fields. Replace `Error(text)` with
`Error::new(text)`, and `e.0` with `e.message()` (or `e.to_string()`).
`Display` prints the same text as before.

## BOOLEAN with no FROM (#670)

A query with no FROM clause gives BOOLEAN as `"true"` or `"false"`, as the
table path does. VARBINARY is the text `X'00FF'` on both paths (#482); read
the bytes with `Rows::get_bytes`.

## Feature matrix (all live-tested on NPS 7.2 and 11.2)

| Capability | Status |
|---|---|
| Connect + authenticate (MD5 / SHA-256, negotiated) | ✅ |
| Full type decoding, real-table scans (dbos tuples) | ✅ int1/2/4/8, float4/8, numeric ≤38 digits, bool, date/time/timestamp/interval/timetz, char/varchar (LATIN9), nchar/nvarchar/json (UTF-8) |
| Injection-safe `?` parameters | ✅ |
| Affected-row counts | ✅ |
| External tables (bulk load AND unload, `REMOTESOURCE 'odbc'`) + .nzlog/.nzbad | ✅ |
| TLS (`security_level` 2/3) | ✅ with `--features tls` (system OpenSSL) |
| Multilingual correctness (€, accented, CJK, quotes) | ✅ |

## External tables (bulk load/unload)

```rust
// Unload a query result to a local file at wire speed:
conn.execute("CREATE EXTERNAL TABLE '/data/out.dat' \
    USING (REMOTESOURCE 'odbc' DELIMITER '|') AS SELECT * FROM big_table")?;

// Load a local file into a table:
conn.execute("INSERT INTO big_table SELECT * FROM EXTERNAL '/data/in.dat' \
    (id int, name varchar(100)) USING (REMOTESOURCE 'odbc' DELIMITER '|')")?;
```

An unload refuses to replace a local file that exists (#656). The statement
fails with an error that names the file, and the file keeps its content. Set
`ConnectOpts::unload_overwrite = true` to replace the file. An existing FIFO
still receives the rows. Set `ConnectOpts::unload_timestamp = true` to write a
taken name to `NAME.YYYYMMDD-HHMMSS` (local time, then `.2`, `.3`) with a
WARNING; `unload_overwrite` wins when both are set. The same rule applies to the server's load log
files: an existing name is kept, and the new log goes to a fresh name
(job.nzlog.2). A WARNING names the new file.

## TLS

```rust
let mut opts = ConnectOpts::new("nps-host", "DB", "user", "pass");
opts.security_level = 3;   // 2 = prefer TLS, 3 = require TLS
```

Build with `--features tls`. This links the system OpenSSL (present on every
mainstream Linux). The appliance's self-signed certificate is accepted
without chain verification - the goal is wire encryption, matching every
reference Netezza client. Without the feature the driver refuses a TLS
request honestly instead of silently downgrading.

### TLS 1.2 floor (#179)

The driver offers TLS 1.2 and TLS 1.3 only, with OpenSSL security level 1
(never 0). NPS 7.2 and NPS 11.2 both negotiate TLS 1.2 (measured). A stock
NPS 7.x certificate (RSA 1024, MD5) still connects with `ssl_verify` none.

An NPS 7.x rack that sets only `ssl = true` in `postgresql.conf` offers only
SSLv3 and TLS 1.0, so a TLS connection to it fails with this error:
"... Fix: set enable_tls_v12 = true in postgresql.conf (NPS 7.x) and
restart". To fix the rack:

1. Set `enable_tls_v12 = true` in `$NZ_DATA_DIR/postgresql.conf`.
2. Restart the NPS system.

## TCP keepalive (#257)

NPS sends no signal when a connection dies. The driver turns TCP keepalive on by default, so the OS finds a dead peer without a statement: `tcp_keepalive` (true), `tcp_keepalive_idle` (60 s), `tcp_keepalive_interval` (15 s) and `tcp_keepalive_count` (4). A dead peer is found in about 2 minutes. Set `tcp_keepalive = false` to turn it off. A statement in flight then fails with an I/O error and the driver closes the connection. A COMMIT in flight reports "commit outcome unknown". Linux, macOS and Windows 10 1709 and later set all three timers. An older Windows and other Unix systems keep SO_KEEPALIVE with the OS timers, and the driver prints a warning.

## Query timeout and cancel (#188)

```rust
conn.set_query_timeout(Some(std::time::Duration::from_secs(30)));
let handle = conn.cancel_handle().unwrap();   // Send + Clone, for another thread
std::thread::spawn(move || { let _ = handle.cancel(); });
```

On NPS 7.2 a socket that closes under a running query aborts the backend,
and the whole system restarts (measured). So the driver never closes the
socket first:

1. It sends the CancelRequest (pid and key from the login) on a new socket
   and waits up to 5 s until the server confirms it.
2. It reads the answer of the cancelled query to its end, within one 10 s
   deadline. A cancel can be lost, so when the answer has not ended after
   5 s, the driver sends the CancelRequest once more.
3. Only when that drain does not end in time does it close the connection.

The cancel goes to the connected peer address, not to a new DNS lookup of
the host name. Only a cancel request that was really sent counts. A close
or drop cannot cut a running query: a call holds `&mut Connection`, and
`Connection` is not `Send`.

A timed-out call fails with SQLSTATE `57014`, and the connection stays
usable. A call stopped by a `CancelHandle` fails with `57014` too. The
error text says that the query was cancelled and gives the transaction
state; the server text follows only as a detail. When the cancel lands after a BEGIN of the same call, or on a
COMMIT, the driver rolls the open transaction back. The ROLLBACK must end
by the same 10 s drain deadline, so a call ends at the latest after the
timeout + 5 s + 10 s. The crate is synchronous: a running call cannot be
dropped half-way, so cancel it from another thread with the `CancelHandle`.

`CancelHandle::cancel()` returns `Ok(false)` and sends nothing when no
statement runs. The end of each call waits for a cancel request in flight,
so a cancel never stops the next statement.

### Forward secrecy (#134)

After the TLS handshake the driver reads the negotiated protocol and cipher.
`Connection::tls_info()` gives them, with `forward_secret`.

- TLS 1.3 and TLS 1.2 with ECDHE or DHE are forward secret. NPS 11.2
  negotiates `ECDHE-RSA-AES256-GCM-SHA384`.
- TLS 1.2 with RSA key exchange is not forward secret: whoever records the
  session and later gets the server's RSA key can decrypt it. NPS 7.2
  negotiates `AES256-SHA256`. The driver connects and writes one warning
  per connection to stderr.
- Set `opts.require_forward_secrecy = true` to refuse such a session. The
  driver closes the socket after the TLS handshake, before any
  authentication message. The error names the protocol and the cipher.
  The option demands TLS. With `security_level` 0 (prefer unsecured, the
  default) the driver asks for TLS as level 2 does. When the server declines
  TLS, the driver refuses before any login byte. With `security_level` 1
  (only unsecured) it refuses before any network I/O. Each refusal closes
  the socket.

## Why not ODBC?

IBM's ODBC driver works, but it means installing and configuring native
client libraries on every machine and in every container image. This crate
is one `cargo add` - a static binary you can drop into a scratch container -
which is where Rust services actually live.

---

Built and maintained by [Smart Associates](https://smart-associates.biz) -
two decades of IBM Netezza engineering. Part of our native-drivers programme
(Python, Go, Java/JDBC, Rust, and more).

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
