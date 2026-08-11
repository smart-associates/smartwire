# smartwire - Smart Associates pure-Rust driver for IBM® Netezza®

Talk to an IBM Netezza (NPS) appliance from Rust with **zero dependencies**:
no ODBC, no C client libraries, no build scripts. The crate implements the
NPS wire protocol directly over a `TcpStream` - including the handshake
hashes - so it builds fully offline and links into static (musl) binaries
that run in scratch containers.

Verified live against both appliance generations: classic **NPS 7.2** (MD5
auth) and current **NPS 11.2** (SHA-256 auth), from the same code path.

## Quick start

```toml
[dependencies]
smartwire = "0.1"            # crates.io publication coming soon; until then:
# smartwire = { path = "../smartwire-rust" }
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

// DDL/DML - returns the affected-row count
let n = conn.execute("UPDATE customers SET active = false WHERE id = 42")?;
```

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
