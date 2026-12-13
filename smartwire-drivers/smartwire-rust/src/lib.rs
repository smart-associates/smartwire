//! # smartwire — Smart Associates pure-Rust driver for IBM Netezza (NPS)
//!
//! Talks the NPS wire protocol directly over a `TcpStream`: no ODBC, no C
//! client libraries, no environment setup. Zero runtime dependencies — the
//! handshake hashes (MD5/SHA-256) are implemented in-crate — so it builds
//! anywhere Rust builds, including fully offline environments and static
//! (musl) binaries for scratch containers.
//!
//! Verified live against both appliance generations: classic NPS 7.2
//! (CP_VERSION 3, MD5 auth) and current NPS 11.2 (CP_VERSION 5, SHA-256).
//! One code path for both — at connect time the driver announces itself as a
//! "blessed" client type (see `conn.rs`), which is what makes external
//! tables and consistent result decoding work on every generation.
//!
//! ## Example
//!
//! ```no_run
//! use smartwire_rs::{Connection, ConnectOpts, Value};
//!
//! let mut conn = Connection::connect(&ConnectOpts::new(
//!     "nps-host", "DEVELOPMENT", "admin", "password")).unwrap();
//!
//! // Simple query — values arrive as Option<String> (None = SQL NULL).
//! let rows = conn.query("SELECT id, name FROM customers").unwrap().unwrap();
//! for row in &rows.rows {
//!     println!("{:?} {:?}", row[0], row[1]);
//! }
//!
//! // Injection-safe parameters ('?' placeholders, client-side bound).
//! let rows = conn.query_params(
//!     "SELECT * FROM customers WHERE name = ? AND active = ?",
//!     &[Value::Text("O'Brien".into()), Value::Bool(true)],
//! ).unwrap().unwrap();
//! # let _ = rows;
//! ```
//!
//! ## External tables (bulk load/unload)
//!
//! Write the statement the normal way with `REMOTESOURCE 'odbc'`; the driver
//! speaks the data channel in both directions, including `.nzlog`/`.nzbad`
//! retrieval:
//!
//! ```no_run
//! # use smartwire_rs::{Connection, ConnectOpts};
//! # let mut conn = Connection::connect(&ConnectOpts::new("h","d","u","p")).unwrap();
//! conn.execute("CREATE EXTERNAL TABLE '/tmp/out.dat' \
//!     USING (REMOTESOURCE 'odbc' DELIMITER '|') AS SELECT * FROM t").unwrap();
//! ```
//!
//! ## TLS
//!
//! `ConnectOpts.security_level`: 0 prefer unsecured (default), 1 only
//! unsecured, 2 prefer secured, 3 only secured. Levels 2/3 need the `tls`
//! cargo feature (links the system OpenSSL); without it the driver refuses
//! honestly instead of silently downgrading.

mod cancel;
pub mod catalog;
mod conn;
mod extopen;
mod hash;
mod keepalive;
mod kerberos;
mod latin9;
pub mod pool;
#[cfg(feature = "tokio")]
pub mod aio;
mod session;
mod sqllex;
mod minire;
// (#1054) The verdict is tested on every system; only Windows calls it.
#[cfg_attr(not(windows), allow(dead_code))]
mod winsec;
mod types;
mod sqlstate;
#[cfg(feature = "tls")]
mod tls;
#[cfg(test)]
mod testsrv;

pub use cancel::{CancelHandle, DEFAULT_DRAIN_TIMEOUT};
pub use catalog::{Catalog, CatalogRow, CatalogRows, Keys};
pub use types::{ColumnIndex, Date, FromSql, Interval, Numeric, Row, Time, TimeTz, Timestamp};

/// (#980) A parameter list for [`Connection::query_params`] from plain
/// Rust values: `params![42, "O'Brien", None::<i64>, Numeric::from_str("1.5")?]`.
/// Each value goes through `Value::from`.
#[macro_export]
macro_rules! params {
    () => { &[] as &[$crate::Value] };
    ($($v:expr),+ $(,)?) => { &[$($crate::Value::from($v)),+] as &[$crate::Value] };
}
pub use conn::{Column, CLIENT_VERSION, ConnectOpts, Connection, Error, QueryIter, Result, Rows, StatementResult, TlsInfo, Transaction, Value, MAX_NOTICES, MAX_NOTICE_BYTES, OnConnect};
/// (CATALOG-AND-LOAD.md 7) The types of the bulk load; see [`Connection::load_rows`].
pub use conn::load::{BadRow, Create, CsvFormat, LoadColumn, LoadOptions, LoadResult};
#[cfg(feature = "tokio")]
pub use aio::{AsyncConnection, RowStream, STREAM_BUFFER_ROWS};
