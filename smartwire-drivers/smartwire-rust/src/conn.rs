//! The NPS wire protocol: handshake, authentication, query channel, dbos
//! tuple decoding, and external tables — over a plain `TcpStream` (or a TLS
//! stream when the `tls` feature upgrades it).
//!
//! Ported from Smart Associates' fully-debugged JDBC/nzgo implementations and
//! verified live against NPS 7.2 (CP_VERSION 3, MD5 auth) and NPS 11.2
//! (CP_VERSION 5, SHA-256 auth). Every framing rule here was confirmed by
//! raw wire capture — see the program's PROTOCOL.md for the byte-level spec.

use std::io::{Read, Write};
use std::net::TcpStream;

use crate::cancel::{self, CancelHandle, CancelTarget};
use crate::extopen::{self, OpenFail};
use crate::hash;
use crate::kerberos;
use crate::keepalive;
use crate::latin9;
use crate::session;
use crate::sqllex;

/// (CATALOG-AND-LOAD.md 7) The bulk load: load_rows, load_maps, load_csv.
pub mod load;
use crate::types::{ColumnIndex, Date, FromSql, Interval, Numeric, Row, Time, TimeTz, Timestamp};

// ---- wire constants (HSV2 handshake opcodes, auth codes, client types) ----

const HSV2_CLIENT_BEGIN: u16 = 1;
const HSV2_DB: u16 = 2;
const HSV2_USER: u16 = 3;
const HSV2_REMOTE_PID: u16 = 6;
const HSV2_CLIENT_TYPE: u16 = 8;
const HSV2_PROTOCOL: u16 = 9;
const HSV2_SSL_NEGOTIATE: u16 = 11;
const HSV2_SSL_CONNECT: u16 = 12;
const HSV2_64BIT_VARLENA: u16 = 17;
const HSV2_CLIENT_DONE: u16 = 1000;

const CP_VERSION_5: u16 = 5;

/// THE MASTER KEY (verified live on NPS 7.2 + 11.2): announce as a "blessed"
/// client type and the appliance treats us as a trusted client on EVERY
/// generation — external tables, prepared-statement describes and result
/// decoding all work through one code path. This is one integer in the
/// handshake, not the ODBC product stack; there is no wire or performance
/// difference. This driver announces ODBC (2) and uses `REMOTESOURCE 'odbc'`.
const CLIENT_TYPE_ODBC: u16 = 2;

/// (#1024, owner decision 2026-12-11) The client version that every
/// SmartWire driver announces. NPS 11.2 decides from this version which
/// data types the client can read: below 11.0.10 it refuses JSON ("Client
/// does not support JSON datatype"), JSONB needs 11.1 and JSONPATH 11.2.
/// NPS 7.2 accepts the statement. All drivers send the same value.
pub const CLIENT_VERSION: &str = "Release 12.0.5.0";

const AUTH_REQ_OK: i32 = 0;
const AUTH_REQ_PASSWORD: i32 = 3;
const AUTH_REQ_MD5: i32 = 5;
const AUTH_REQ_SHA256: i32 = 6;
// Kerberos: the appliance picks ONE of these two depending on the announced
// CLIENT_TYPE (see PROTOCOL.md §4's live client-type sweep). Because this
// driver announces CLIENT_TYPE_ODBC (2), the live matrix on NPS 7.2 puts it
// on AUTH_REQ_KRB5 (2) — only client types 3 and 11 get AUTH_REQ_GSS (7).
// AUTH_REQ_GSS is still implemented so the driver keeps working if a future
// appliance/hba combination offers it instead.
const AUTH_REQ_KRB5: i32 = 2;
const AUTH_REQ_GSS: i32 = 7;
const AUTH_REQ_GSS_CONTINUE: i32 = 8;

// dbos field type codes (the DBOS engine enum, not PG OIDs)
const NZ_DOUBLE: i32 = 2;
const NZ_INT: i32 = 3;
const NZ_FLOAT: i32 = 4;
const NZ_DATE: i32 = 6;
const NZ_NUMERIC: i32 = 7;
const NZ_TIME: i32 = 8;
const NZ_TIMESTAMP: i32 = 9;
const NZ_INTERVAL: i32 = 10;
const NZ_TIMETZ: i32 = 11;
const NZ_BOOL: i32 = 12;
const NZ_INT1: i32 = 13;
const NZ_BINARY: i32 = 14;
const NZ_CHAR: i32 = 15;
const NZ_VARCHAR: i32 = 16;
const NZ_UNKNOWN: i32 = 18;
const NZ_INT2: i32 = 19;
const NZ_INT8: i32 = 20;
const NZ_VARFIXEDCHAR: i32 = 21;
const NZ_GEOMETRY: i32 = 22;
const NZ_VARBINARY: i32 = 23;
const NZ_NCHAR: i32 = 25;
const NZ_NVARCHAR: i32 = 26;
const NZ_JSON: i32 = 30;
const NZ_JSONB: i32 = 31;
const NZ_JSONPATH: i32 = 32;
/// (#1063) The type OIDs of the JSON types in a row description ('T').
const OID_JSON: i32 = 2652;
const OID_JSONB: i32 = 2653;
const OID_JSONPATH: i32 = 2654;

// external-table block protocol statuses
const EXTAB_SOCK_DATA: i32 = 1;
const EXTAB_SOCK_ERROR: i32 = 2;
const EXTAB_SOCK_DONE: i32 = 3;
/// (#292) The whole EXTAB_ERROR frame of a failed load. Measured live on
/// NPS 11.2 and 7.2: after the int32 status the server reads exactly 8 more
/// bytes, whatever the two int16 lengths say. A longer frame (the old
/// message and file name) made the server read byte 13 as a new command
/// ("Socket command type g unknown") and end the session. These 12 bytes are
/// the status, int16 2, "ER", int16 2, "OR". The frame carries no path and
/// no error text (#51); the local reason stays in the local error.
const EXTAB_ERROR_FRAME: [u8; 12] = [0, 0, 0, 2, 0, 2, b'E', b'R', 0, 2, b'O', b'R'];

/// (#862) A file that an unload created: the directory that holds it (opened
/// from the kernel path of the opened file, so a path swapped later cannot
/// redirect the removal), its name there, and device and inode of the file.
struct UnlCreated {
    /// The directory handle; None where the platform gives none (not Linux).
    dir: Option<std::fs::File>,
    /// The directory as a path, used where there is no /proc to look up through the handle.
    dirpath: String,
    name: String,
    dev: u64,
    ino: u64,
}

/// (CATALOG-AND-LOAD.md 7) The guard of one bulk-load statement: the
/// canonical path of the helper's own data file, its canonical directory,
/// and whether the server read the file to its end.
#[derive(Debug)]
pub(crate) struct LoadExpect {
    pub(crate) file: std::path::PathBuf,
    pub(crate) dir: std::path::PathBuf,
    pub(crate) served: bool,
    /// Log files that the driver could not write. They are WARNINGS of the
    /// load, never errors (#513): the helper reports them when the call ends.
    pub(crate) warnings: Vec<String>,
    /// (GH #122, Windows) The open work directory, with `local_data_dir`
    /// set: the server's log is created relative to it (extopen::WorkDir).
    #[cfg(windows)]
    pub(crate) work: Option<extopen::WorkDir>,
    /// (LOCAL_DATA_DIR LOGS OFF LINUX, review of jdbc #1117) The logs of the
    /// load, by file name, when the platform has no safe descriptor walk
    /// for a write below local_data_dir: they stay in memory, so the bad
    /// rows are still named.
    pub(crate) memory_logs: Vec<(String, Vec<u8>)>,
}

/// The most bytes of one load log that the driver keeps in memory
/// (`LoadExpect::memory_logs`). More bytes go nowhere with a WARNING: the
/// bad rows in them are not named, and the counts still come from the
/// INSERT tag, so no row is lost in silence.
#[cfg(not(test))]
const MEMORY_LOG_LIMIT: usize = 64 << 20;
/// The tests reach the limit with a few hundred bad rows.
#[cfg(test)]
const MEMORY_LOG_LIMIT: usize = 4096;

/// Driver error: the message and, when known, the SQLSTATE.
///
/// (#817) The message is the text as before: the server text unchanged, or
/// the driver text. A driver code stays in the text in brackets
/// (`"[25P02] ..."`), as before. A server code is NOT added to the text: it
/// is in [`Error::sqlstate`] only, the model of the sync Python driver.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Error {
    message: String,
    sqlstate: Option<String>,
    /// (CATALOG-AND-LOAD.md 7) The rows that the server refused in a failed
    /// bulk load; empty for every other error.
    bad_rows: Vec<load::BadRow>,
}
impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result { write!(f, "{}", self.message) }
}
impl std::error::Error for Error {}
impl Error {
    /// An error with this message. A message that starts with a code in
    /// brackets (`"[57014] ..."`) gets that code as its SQLSTATE.
    pub fn new(message: impl Into<String>) -> Error {
        let message = message.into();
        let sqlstate = bracket_code(&message).map(str::to_string);
        Error { message, sqlstate, bad_rows: Vec::new() }
    }
    /// (#817) An error with a SQLSTATE that is not in the text.
    pub(crate) fn with_sqlstate(message: impl Into<String>, sqlstate: Option<&str>) -> Error {
        let mut e = Error::new(message);
        if e.sqlstate.is_none() { e.sqlstate = sqlstate.map(str::to_string); }
        e
    }
    /// The text of the error, as `Display` prints it.
    pub fn message(&self) -> &str { &self.message }
    /// (#158, #817) The SQLSTATE, for example `"25P02"` (statement refused
    /// in an aborted transaction), `"40000"` (COMMIT of a failed transaction
    /// rolled back) or `"42P01"` (the server said "relation does not
    /// exist"). NPS sends no SQLSTATE: the driver maps the server text with
    /// the rows of `src/error-rules.json` (the table of the sync Python
    /// driver). `None` when no code is known.
    pub fn sqlstate(&self) -> Option<&str> { self.sqlstate.as_deref() }
    /// (CATALOG-AND-LOAD.md 7) The rows that the server refused when a bulk
    /// load ([`Connection::load_rows`], [`Connection::load_csv`]) failed
    /// because of bad rows; empty for every other error.
    pub fn bad_rows(&self) -> &[load::BadRow] { &self.bad_rows }
}
fn bracket_code(m: &str) -> Option<&str> {
    let s = m.strip_prefix('[')?;
    let code = s.get(..5)?;
    (s[5..].starts_with("] ") && code.bytes().all(|b| b.is_ascii_alphanumeric())).then_some(code)
}
impl From<std::io::Error> for Error {
    fn from(e: std::io::Error) -> Self { Error::new(format!("io: {e}")) }
}
pub type Result<T> = std::result::Result<T, Error>;

/// A column of a result set: name + PG-style type OID from the 'T' message.
#[derive(Debug, Clone)]
pub struct Column {
    pub name: String,
    pub oid: i32,
}

/// A decoded result set. Values arrive from the appliance as text (or are
/// rendered to text by the dbos decoder) — `None` is SQL NULL. Use the typed
/// accessors on [`Rows::get`]-returned values or parse as needed.
#[derive(Debug, Default)]
pub struct Rows {
    pub columns: Vec<Column>,
    pub rows: Vec<Vec<Option<String>>>,
}

impl Rows {
    /// (#482) The bytes of a BINARY or VARBINARY value. The text of such a
    /// column is `X'C3A9FF00'` on the table path and on the expression path.
    /// `Ok(None)` is SQL NULL. A value that is not in that form is an error.
    pub fn get_bytes(&self, row: usize, col: usize) -> Result<Option<Vec<u8>>> {
        let cell = self.rows.get(row).and_then(|r| r.get(col))
            .ok_or_else(|| Error::new(format!("no value at row {row}, column {col}")))?;
        match cell { None => Ok(None), Some(t) => parse_binary(t).map(Some) }
    }

    /// Column index by case-insensitive name (unquoted identifiers fold to
    /// upper case on NPS, so case-insensitive lookup is what users expect).
    /// (#1054) When two columns have the name, this gives the first;
    /// [`Rows::get`] refuses such a name.
    pub fn column_index(&self, name: &str) -> Option<usize> {
        self.columns.iter().position(|c| c.name.eq_ignore_ascii_case(name))
    }

    /// (#980) The value at `row` and `col` (a position or a name) as `T`,
    /// for example `rows.get::<i64, _>(0, "ID")`. SQL NULL needs
    /// `Option<T>`. A value that does not fit `T` is an error, never a
    /// default.
    pub fn get<T: FromSql, I: ColumnIndex>(&self, row: usize, col: I) -> Result<T> {
        self.row(row).ok_or_else(|| Error::new(format!("no row {row} ({} rows)", self.rows.len())))?.get(col)
    }

    /// (#980) One row, for typed reads; `None` past the last row.
    pub fn row(&self, row: usize) -> Option<Row<'_>> {
        self.rows.get(row).map(|v| Row::new(&self.columns, v))
    }

    /// (#980) The rows, for typed reads:
    /// `for r in rows.iter() { let id: i64 = r.get("ID")?; }`.
    pub fn iter(&self) -> impl Iterator<Item = Row<'_>> + '_ {
        self.rows.iter().map(move |v| Row::new(&self.columns, v))
    }
}

/// (#134) The negotiated TLS session of a connection; see
/// [`Connection::tls_info`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TlsInfo {
    /// The protocol as OpenSSL names it, for example `"TLSv1.2"`.
    pub protocol: String,
    /// The cipher suite as OpenSSL names it, for example `"AES256-SHA256"`.
    pub cipher: String,
    /// False when the key exchange is RSA (TLS 1.2 suites without ECDHE or
    /// DHE): a recorded session can then be decrypted later with the
    /// server's RSA key. TLS 1.3 is always forward secret.
    pub forward_secret: bool,
}

/// (#816) The state of one call between `run_begin` and `run_end`.
struct RunCall {
    was_closed: bool,
    call: u64,
    timer: Option<cancel::SharedTimer>,
}

/// (#816) The read state of one answer, kept between messages so that a
/// row iterator can stop after each row and go on later.
struct ReadState {
    /// The result set of the statement being read ('T' seen, 'C' not yet).
    rows: Option<Rows>,
    dml_total: Option<i64>,
    unload_file: Option<std::fs::File>,
    answers_commit: bool,
    last_tag_commit: bool,
    /// Give the rows of the first result set to the caller, one at a time.
    stream: bool,
    /// Drop the rows (the drain after the caller stopped early).
    discard: bool,
    /// The count of result sets ('T' messages) so far.
    sets: usize,
}

impl ReadState {
    /// In stream mode only the first result set goes to the caller. The
    /// rows of a later set, and all rows of a drain, are dropped and not
    /// kept, so memory stays flat.
    fn yield_row(&self, row: Vec<Option<String>>) -> Step {
        if self.sets == 1 && !self.discard { Step::Row(row) } else { Step::More }
    }
}

/// (#816) What one message of the answer gave.
enum Step { More, Header, Row(Vec<Option<String>>), Done }

/// (#816) The rows of one query, read from the socket as the caller
/// iterates; see [`Connection::query_iter`]. Each item is one row, `None`
/// for SQL NULL, in the same text form as [`Rows::rows`].
pub struct QueryIter<'a> {
    conn: &'a mut Connection,
    sql: String,
    call: Option<RunCall>,
    st: Option<ReadState>,
    columns: Vec<Column>,
    done: bool,
}

impl QueryIter<'_> {
    /// The columns of the result set; empty for a statement with no rows.
    pub fn columns(&self) -> &[Column] { &self.columns }

    /// A handle that cancels this query, also from another thread; see
    /// [`CancelHandle`]. Cancel, then drop the iterator, to stop a long
    /// answer without a read of all its rows.
    pub fn cancel_handle(&self) -> Option<CancelHandle> { self.conn.cancel_handle() }

    /// Read the rest of the answer, drop its rows, and give the outcome:
    /// the error of the statement, if the rest had one. A drop does the
    /// same work but cannot report the outcome.
    pub fn finish(mut self) -> Result<()> {
        let mut last = Ok(());
        while let Some(item) = self.next_inner(true) {
            if let Err(e) = item { last = Err(e); }
        }
        last
    }

    /// The end of the call: tags, transaction state, timer, and the check
    /// for a second result set. Runs once.
    fn complete(&mut self, r: Result<()>) -> Result<()> {
        self.done = true;
        let Some(call) = self.call.take() else { return r; };
        let sets = self.st.as_ref().map_or(0, |s| s.sets);
        let r = self.conn.finish_answer(r);
        let r = self.conn.run_end(call, &self.sql, r);
        self.st = None;
        match r {
            Ok(results) if sets > 1 => {
                self.conn.results = results;
                Err(Error::new(format!(
                    "query_iter: the SQL returned {sets} result sets and query_iter() streams one; all \
                     its statements were executed (their changes took effect as usual). Read the \
                     other results with take_partial_results() (without their rows), and use \
                     query_all() for such SQL")))
            }
            Ok(_) => Ok(()),
            Err(e) => Err(e),
        }
    }

    fn next_inner(&mut self, discard: bool) -> Option<Result<Vec<Option<String>>>> {
        if self.done { return None; }
        // (#822) The driver waits for the server again: the clock runs.
        if let Some(t) = &self.conn.timer { t.borrow_mut().resume(); }
        loop {
            let st = self.st.as_mut()?;
            st.discard |= discard;
            // (#816) In the drain after an early end, the no-data limit
            // (drain_timeout) starts again at each message.
            if st.discard {
                if let Some(t) = &self.conn.timer { t.borrow_mut().idle_restart(); }
            }
            match self.conn.read_step(st) {
                Ok(Step::Row(row)) => {
                    // (#822) The caller holds control until the next call:
                    // its time between rows is not query time.
                    if let Some(t) = &self.conn.timer { t.borrow_mut().pause(); }
                    return Some(Ok(row));
                }
                Ok(Step::More) | Ok(Step::Header) => {}
                Ok(Step::Done) => return self.complete(Ok(())).err().map(Err),
                Err(e) => return self.complete(Err(e)).err().map(Err),
            }
        }
    }
}

impl Iterator for QueryIter<'_> {
    type Item = Result<Vec<Option<String>>>;
    fn next(&mut self) -> Option<Self::Item> { self.next_inner(false) }
}

impl std::iter::FusedIterator for QueryIter<'_> {}

impl Drop for QueryIter<'_> {
    /// (#188, #816) Read the answer to its end. Never close the socket in
    /// the middle of an answer: NPS 7.2 restarts. A failed drain leaves the
    /// state that `query` leaves: a lost stream closes the connection, and
    /// a server error in an open transaction marks it failed.
    fn drop(&mut self) {
        while self.next_inner(true).is_some() {}
    }
}

/// (#158) The result of ONE statement of the SQL text that
/// [`Connection::query_all`] ran, in statement order.
#[derive(Debug, Default)]
pub struct StatementResult {
    /// The result set, for a row-returning statement; `None` otherwise.
    pub rows: Option<Rows>,
    /// The command tag, for example `"INSERT 0 5"`, `"SELECT"` or `"CREATE TABLE"`.
    /// Empty when the server sent rows but no tag.
    pub tag: String,
    /// The affected-row count from the tag (INSERT, UPDATE, DELETE); -1 when
    /// the tag has no count.
    pub update_count: i64,
}

/// (#158) An open transaction, from [`Connection::transaction`]. It
/// dereferences to the [`Connection`], so run statements through it. Drop
/// without [`Transaction::commit`] rolls back. If that ROLLBACK fails, the
/// drop closes the connection, so no later statement runs in a transaction
/// of unknown state; every later call then fails with "connection closed".
pub struct Transaction<'a> {
    conn: &'a mut Connection,
    done: bool,
}

impl Transaction<'_> {
    /// Commit; see [`Connection::commit`] for the failed-transaction case.
    pub fn commit(mut self) -> Result<()> {
        self.done = true;
        self.conn.tx_guard = false;
        self.conn.commit()
    }
    /// Roll back.
    pub fn rollback(mut self) -> Result<()> {
        self.done = true;
        self.conn.tx_guard = false;
        self.conn.rollback()
    }
}

impl std::ops::Deref for Transaction<'_> {
    type Target = Connection;
    fn deref(&self) -> &Connection { self.conn }
}
impl std::ops::DerefMut for Transaction<'_> {
    fn deref_mut(&mut self) -> &mut Connection { self.conn }
}

impl Drop for Transaction<'_> {
    fn drop(&mut self) {
        self.conn.tx_guard = false;
        if self.done || !self.conn.in_tx || self.conn.closed { return; }
        if self.conn.rollback().is_err() {
            self.conn.close_stream();
        }
    }
}

/// A parameter value for [`Connection::query_params`]. Rendering to a SQL
/// literal is the injection-safety boundary — see `Value::literal`.
///
/// (#980) Every variant has a `From` conversion, so `5.into()`,
/// `"x".into()`, `None::<i64>.into()` or the [`crate::params!`] macro build
/// the list. The typed variants render only from checked values: digits,
/// `-`, `:`, `.`, `+`, a space and `BC`, so no text of the caller reaches
/// the SQL.
///
/// (#1054) The enum is `#[non_exhaustive]`: a later release can add a
/// variant, so a `match` on `Value` outside the crate needs a `_` arm:
///
/// ```compile_fail,E0004
/// # use smartwire_rs::Value;
/// fn kind(v: &Value) -> &str {
///     match v {
///         Value::Null => "null", Value::Bool(_) => "bool", Value::Int(_) => "int",
///         Value::Float(_) => "float", Value::Text(_) => "text", Value::Numeric(_) => "numeric",
///         Value::Date(_) => "date", Value::Time(_) => "time", Value::Timestamp(_) => "timestamp",
///         Value::TimeTz(_) => "timetz", Value::Interval(_) => "interval", Value::Bytes(_) => "bytes",
///     }
/// }
/// ```
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub enum Value {
    Null,
    Bool(bool),
    Int(i64),
    Float(f64),
    Text(String),
    /// An exact NUMERIC, sent as a bare decimal (the server reads it as
    /// NUMERIC with all its digits; trailing zeros of the scale may go).
    Numeric(Numeric),
    /// `CAST('2024-02-29' AS DATE)`; a BC date keeps its " BC".
    Date(Date),
    /// `CAST('12:34:56.5' AS TIME)`.
    Time(Time),
    /// `CAST('2024-01-02 03:04:05.123456' AS TIMESTAMP)`.
    Timestamp(Timestamp),
    /// `CAST('12:00:00-05:30' AS TIME WITH TIME ZONE)`.
    TimeTz(TimeTz),
    /// `CAST('1 year 2 mons 3 days 04:05:06' AS INTERVAL)`.
    Interval(Interval),
    /// BINARY or VARBINARY: `hex_to_binary('C3A9')`, which works on NPS
    /// 7.2 and 11.2.
    Bytes(Vec<u8>),
}

macro_rules! value_from {
    ($($t:ty => $v:ident $(as $cast:ty)?),* $(,)?) => {$(
        impl From<$t> for Value { fn from(x: $t) -> Value { Value::$v((x $(as $cast)?).into()) } }
    )*};
}
value_from!(bool => Bool, i8 => Int as i64, i16 => Int as i64, i32 => Int as i64, i64 => Int, u8 => Int as i64,
            u16 => Int as i64, u32 => Int as i64, f32 => Float as f64, f64 => Float, String => Text, &str => Text,
            Numeric => Numeric, Date => Date, Time => Time, Timestamp => Timestamp, TimeTz => TimeTz,
            Interval => Interval, Vec<u8> => Bytes, &[u8] => Bytes);
impl<T: Into<Value>> From<Option<T>> for Value {
    fn from(x: Option<T>) -> Value { x.map_or(Value::Null, Into::into) }
}

impl Value {
    /// Render as a SQL literal. Strings are single-quoted with every quote
    /// doubled — the complete injection defence on NPS, where a backslash in
    /// a string is a literal backslash (escaping it would corrupt data).
    ///
    /// Rejects embedded NUL bytes: the simple-query wire message is the SQL
    /// text followed by a single trailing NUL (see `query`'s `'P'` frame), so
    /// the appliance reads the query as a NUL-terminated string. A parameter
    /// value containing '\0' would truncate the rendered SQL at that byte —
    /// silently dropping everything after it, including the closing quote
    /// and any trailing predicate an application relies on for authorization
    /// (e.g. `... AND owner_id = '<param>' AND deleted = false`). This is a
    /// NUL-truncation injection vector, not merely a data-corruption bug, so
    /// it is refused rather than passed through.
    fn literal(&self) -> Result<String> {
        match self {
            Value::Null => Ok("NULL".into()),
            Value::Bool(b) => Ok(if *b { "true".into() } else { "false".into() }),
            // (#46) Numbers get a leading space so that the leading '-'
            // of a negative value cannot join a '-' in the template and form
            // a '--' line comment (e.g. `100-?` with -1 gives `100- -1`).
            Value::Int(i) => Ok(format!(" {i}")),
            // (#93) NaN and infinity have no SQL literal: format! gives
            // NaN / inf / -inf, which the server reads as identifiers.
            Value::Float(f) if !f.is_finite() => Err(Error::new(format!(
                "parameter value {f} is not a finite number; NaN and infinity have no SQL literal"))),
            // (#677) NPS reads a bare number as NUMERIC first. Rust prints an
            // f64 in plain decimal, so f64::MAX has 309 digits and a 17-digit
            // double with a large or small exponent fails with "make_const:
            // numeric value out of range". The cast sends the shortest
            // round-trip text ({:e}) to the float8 input, which reads it back
            // bit for bit. JDBC does the same (#268/#358).
            Value::Float(f) => Ok(format!(" CAST('{f:e}' AS DOUBLE PRECISION)")),
            Value::Text(s) => {
                if s.contains('\0') {
                    return Err(Error::new("parameter value contains a NUL byte, which would truncate the query on the wire"));
                }
                Ok(format!("'{}'", s.replace('\'', "''")))
            }
            // (#980) The typed values print only digits, signs, ':', '.',
            // ' ' and "BC" (see their Display), so no quote can appear.
            // The leading space keeps a '-' away from a '-' of the SQL (#46).
            // (#1054) A scale-0 value ends with '.', because NPS reads a
            // bare "5" as INTEGER (so "? / 2" gave 2) and "5." as NUMERIC
            // (2.500000; measured on NPS 7.2 and 11.2).
            Value::Numeric(n) => {
                let t = n.to_string();
                Ok(if t.contains('.') { format!(" {t}") } else { format!(" {t}.") })
            }
            Value::Date(d) => Ok(format!(" CAST('{d}' AS DATE)")),
            Value::Time(t) => Ok(format!(" CAST('{t}' AS TIME)")),
            Value::Timestamp(t) => Ok(format!(" CAST('{t}' AS TIMESTAMP)")),
            Value::TimeTz(t) => Ok(format!(" CAST('{t}' AS TIME WITH TIME ZONE)")),
            Value::Interval(i) => Ok(format!(" CAST('{i}' AS INTERVAL)")),
            Value::Bytes(b) => {
                let mut h = String::with_capacity(b.len() * 2 + 18);
                h.push_str(" hex_to_binary('");
                for x in b { h.push_str(&format!("{x:02X}")); }
                h.push_str("')");
                Ok(h)
            }
        }
    }
}

/// (#42) The GSS steps the Kerberos exchanges need. `GssContext` implements
/// it; the offline tests use a fake, because no KDC exists there.
trait KrbCtx {
    fn step(&mut self, input: &[u8]) -> Result<(Vec<u8>, bool)>;
    fn mutual_authenticated(&self, complete: bool) -> bool;
}
impl KrbCtx for kerberos::GssContext {
    fn step(&mut self, input: &[u8]) -> Result<(Vec<u8>, bool)> {
        kerberos::GssContext::step(self, input)
    }
    fn mutual_authenticated(&self, complete: bool) -> bool {
        kerberos::GssContext::mutual_authenticated(self, complete)
    }
}

/// The stream the protocol runs over: plain TCP, or TLS when upgraded.
trait Stream: Read + Write + Send {}
impl<T: Read + Write + Send> Stream for T {}

/// Connection options. `security_level`: 0 prefer unsecured (default),
/// 1 only unsecured, 2 prefer secured (TLS), 3 only secured (TLS). (#234)
/// [`Connection::connect`] refuses any other value before any network I/O.
///
/// (#1054) The struct is `#[non_exhaustive]`: a later release can add a
/// field and your code still compiles. Start from [`ConnectOpts::new`],
/// [`ConnectOpts::new_kerberos`] or `Default`, then set the fields:
///
/// ```
/// # use smartwire_rs::ConnectOpts;
/// let mut o = ConnectOpts::new("nps-host", "DEV", "admin", "pw");
/// o.port = 5481;
/// o.drain_timeout = std::time::Duration::from_secs(5);
/// ```
///
/// A struct literal does not compile outside the crate:
///
/// ```compile_fail,E0639
/// # use smartwire_rs::ConnectOpts;
/// let o = ConnectOpts { port: 5481, ..Default::default() };
/// ```
#[derive(Clone)]
#[non_exhaustive]
pub struct ConnectOpts {
    pub host: String,
    pub port: u16,
    pub database: String,
    pub user: String,
    pub password: String,
    pub security_level: i32,
    /// TLS certificate verification (GH #3): "none" (default), "ca" or "full".
    /// Default is none for COMPATIBILITY, not preference: appliances ship
    /// certificates no trust store contains, so verifying by default would break
    /// every working securityLevel 2/3 connection on upgrade.
    pub ssl_verify: String,
    /// PEM file holding the appliance certificate or its CA. Setting it implies
    /// `ssl_verify = "ca"` (never "full").
    pub ssl_root_cert: Option<String>,
    /// GH #5: confine external-table local file I/O to this directory. `None`
    /// (the default) leaves behaviour unchanged.
    ///
    /// Honest threat model: the path arrives in the appliance's external-table
    /// handshake, echoed from the caller's OWN DATAOBJECT clause, so under the
    /// normal trust model it is not attacker-controlled and this is NOT a live
    /// vulnerability. It is defence-in-depth against a COMPROMISED OR SPOOFED
    /// appliance — a real scenario precisely because certificate verification is
    /// off by default, which lets a man-in-the-middle choose these paths.
    pub local_data_dir: Option<String>,
    /// (#656) Allow an unload to replace a client file that exists. The
    /// default (false) refuses the unload and keeps the file unchanged. An
    /// existing FIFO always receives the rows.
    pub unload_overwrite: bool,
    /// (#656) When the unload name is taken, write NAME.YYYYMMDD-HHMMSS
    /// (local time; UTC on Windows), then .2, .3. Off by default.
    /// `unload_overwrite` wins when both are set.
    pub unload_timestamp: bool,
    /// Authenticate with the ambient Kerberos ticket cache (`KRB5CCNAME`)
    /// instead of `password`. Refusing to silently fall back to a password
    /// path matters here: a caller who asked for Kerberos and typo'd their
    /// ticket cache should see a Kerberos error, not a confusing password
    /// rejection using a `password` field they never set.
    pub kerberos: bool,
    /// (#134) Refuse a TLS session without forward secrecy (RSA key
    /// exchange, as NPS 7.2 negotiates). The driver closes the socket after
    /// the TLS handshake, BEFORE any authentication message, and the error
    /// names the protocol and the cipher. Default false: such a session
    /// connects with one warning on stderr.
    ///
    /// The option demands TLS: a cleartext session is worse than a TLS
    /// session without forward secrecy. With `security_level` 0 (prefer
    /// unsecured, the default) the driver asks for TLS as level 2 does.
    /// When the server declines TLS, the driver refuses before any login
    /// byte. With `security_level` 1 (only unsecured) it refuses before any
    /// network I/O. Each refusal closes the socket. Needs the `tls` feature.
    pub require_forward_secrecy: bool,
    /// (#257) TCP keepalive on the query socket. Default true. NPS sends no
    /// signal when a connection dies, so a pool connection that idles, or a
    /// firewall or NAT that drops idle flows, would be found dead only by the
    /// next statement, and a blocking read could wait for hours. With
    /// keepalive the OS finds a dead peer. Set false to turn it off.
    pub tcp_keepalive: bool,
    /// (#257) Seconds of idle time before the first probe (default 60).
    /// Valid: 1 to 32767.
    pub tcp_keepalive_idle: u32,
    /// (#257) Seconds between probes (default 15). Valid: 1 to 32767.
    pub tcp_keepalive_interval: u32,
    /// (#257) Unanswered probes before the OS drops the connection (default
    /// 4). Valid: 1 to 127. The defaults find a dead peer in about 2 minutes.
    /// A statement in flight then fails with an I/O error and the driver
    /// closes the connection; a COMMIT in flight reports "commit outcome
    /// unknown". Windows before 10 1709 and some Unix systems cannot set the
    /// three timers: the driver then prints a warning.
    pub tcp_keepalive_count: u32,
    /// (#816) The no-data limit of the drain after an early end of a
    /// [`Connection::query_iter`] stream (a drop or `finish()` before the
    /// last row). Default 60 s. The limit starts again at each message from
    /// the server, so a slow but live answer never fails. When the server
    /// sends nothing for this time, the driver closes the connection with
    /// an error: the server may still run the statement, and it rolls back
    /// an open transaction. An early end never sends a cancel. Must be > 0.
    pub drain_timeout: std::time::Duration,
    /// (#947) The decoder of CHAR, VARCHAR and VARFIXEDCHAR values:
    /// "latin9" (default, ISO-8859-15), "latin1" (ISO-8859-1) or "utf8".
    /// Also accepted, case-insensitive: "latin-9", "iso-8859-15", "latin",
    /// "iso-8859-1" and "utf-8". Set it to the character set of the
    /// database. NCHAR and NVARCHAR are always UTF-8: (#964) a value
    /// of these types that is not valid UTF-8 fails the query with SQLSTATE
    /// 22021, whatever this option is. [`Connection::connect`] refuses an unknown value before any network
    /// I/O. With "utf8", a value that is not valid UTF-8 fails the query
    /// with SQLSTATE 22021; the driver never replaces the bytes.
    pub char_varchar_encoding: String,
    /// (#1063, contract 9.11) The decoder of JSON, JSONB and JSONPATH
    /// values: "auto" (default), "utf8" or "latin9" (case-insensitive).
    /// NPS 11.2 has no fixed encoding for these types: in a LATIN9 database
    /// it sends LATIN9 bytes when every character of the value exists in
    /// LATIN9, and the UTF-8 bytes of the whole value otherwise. "auto"
    /// decodes UTF-8 and, when the bytes are not valid UTF-8, LATIN9; it
    /// never fails. Limit of the server: a LATIN9 value whose bytes are
    /// also valid UTF-8 (`Ã©`, bytes `c3 a9`) reads as the UTF-8 character
    /// (`é`); the bytes cannot show this case. "utf8" is strict (a value
    /// that is not UTF-8 fails with SQLSTATE 22021), and "latin9" decodes
    /// every value as LATIN9. [`Connection::connect`] refuses an unknown
    /// value before any network I/O.
    pub json_encoding: String,
    /// (#980) Session settings of this connection: (name, value) pairs of
    /// the shared catalog `session-settings.json`, for example
    /// `("time_zone", "Europe/Warsaw")` or `("query_timeout", "600")`.
    /// They win over the machine file, the user file and the environment
    /// variables `SMARTWIRE_SESSION_<NAME>` (see `docs/session-settings.md`).
    /// [`Connection::connect`] checks every name and value of every source
    /// before any network I/O, and runs the `SET` statements after the
    /// login. A statement that fails closes the connection.
    pub session: Vec<(String, String)>,
    /// A function to run on each new connection, after the login and the
    /// session settings, before `connect` returns. Set it with
    /// [`ConnectOpts::with_on_connect`]. A pool that connects with these
    /// options runs it for each connection that it opens.
    pub on_connect: Option<OnConnect>,
}

/// (#134 review) The same defaults as [`ConnectOpts::new`] with empty host,
/// database, user and password. (#1054) Set the fields on the value; see
/// [`ConnectOpts`].
/// The password never shows in a `{:?}` print: a pool, a logger or a panic
/// message that prints the options must not leak it.
impl std::fmt::Debug for ConnectOpts {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ConnectOpts")
            .field("host", &self.host).field("port", &self.port).field("database", &self.database)
            .field("user", &self.user).field("password", &"<redacted>")
            .field("security_level", &self.security_level).field("ssl_verify", &self.ssl_verify)
            .field("ssl_root_cert", &self.ssl_root_cert).field("local_data_dir", &self.local_data_dir)
            .field("unload_overwrite", &self.unload_overwrite).field("unload_timestamp", &self.unload_timestamp)
            .field("kerberos", &self.kerberos).field("require_forward_secrecy", &self.require_forward_secrecy)
            .field("tcp_keepalive", &self.tcp_keepalive).field("tcp_keepalive_idle", &self.tcp_keepalive_idle)
            .field("tcp_keepalive_interval", &self.tcp_keepalive_interval)
            .field("tcp_keepalive_count", &self.tcp_keepalive_count).field("drain_timeout", &self.drain_timeout)
            .field("char_varchar_encoding", &self.char_varchar_encoding).field("json_encoding", &self.json_encoding)
            .field("session", &self.session).field("on_connect", &self.on_connect)
            .finish()
    }
}

impl Default for ConnectOpts {
    fn default() -> Self { ConnectOpts::new("", "", "", "") }
}

impl ConnectOpts {
    /// Run `f` on each new connection, after the login and the session
    /// settings, before [`Connection::connect`] returns: set a session
    /// variable, check the server version, create a temporary table. A pool
    /// that connects with these options runs it for each connection that it
    /// opens.
    ///
    /// If `f` returns an error, the driver closes the connection and
    /// `connect` returns that error. If `f` leaves a transaction open, the
    /// driver rolls it back, closes the connection and returns `25001`: a
    /// connection must not start its life inside a transaction. The
    /// statements of `f` belong to the base session: they do not mark the
    /// connection as changed, so a pool does not replace it for them.
    pub fn with_on_connect<F>(mut self, f: F) -> Self
    where F: Fn(&mut Connection) -> Result<()> + Send + Sync + 'static {
        self.on_connect = Some(OnConnect(std::sync::Arc::new(f)));
        self
    }

    pub fn new(host: &str, database: &str, user: &str, password: &str) -> Self {
        ConnectOpts {
            host: host.into(),
            port: 5480,
            database: database.into(),
            user: user.into(),
            password: password.into(),
            security_level: 0,
            ssl_verify: "none".into(),
            ssl_root_cert: None,
            local_data_dir: None,
            unload_overwrite: false,
            unload_timestamp: false,
            kerberos: false,
            require_forward_secrecy: false,
            tcp_keepalive: true,
            tcp_keepalive_idle: 60,
            tcp_keepalive_interval: 15,
            tcp_keepalive_count: 4,
            drain_timeout: crate::cancel::DEFAULT_DRAIN_TIMEOUT,
            char_varchar_encoding: "latin9".into(),
            json_encoding: "auto".into(),
            session: Vec::new(),
            on_connect: None,
        }
    }

    /// Authenticate via Kerberos (GSSAPI, ambient ticket cache) — no
    /// password is ever sent. `host` doubles as the SPN's host component
    /// (`netezza/<host>@<REALM>`), so it must be the appliance FQDN exactly
    /// as it appears in the appliance's own keytab; an IP address or short
    /// name yields "Server not found in Kerberos database" from the KDC.
    pub fn new_kerberos(host: &str, database: &str, user: &str) -> Self {
        ConnectOpts {
            host: host.into(),
            port: 5480,
            database: database.into(),
            user: user.into(),
            password: String::new(),
            security_level: 0,
            ssl_verify: "none".into(),
            ssl_root_cert: None,
            local_data_dir: None,
            unload_overwrite: false,
            unload_timestamp: false,
            kerberos: true,
            require_forward_secrecy: false,
            tcp_keepalive: true,
            tcp_keepalive_idle: 60,
            tcp_keepalive_interval: 15,
            tcp_keepalive_count: 4,
            drain_timeout: crate::cancel::DEFAULT_DRAIN_TIMEOUT,
            char_varchar_encoding: "latin9".into(),
            json_encoding: "auto".into(),
            session: Vec::new(),
            on_connect: None,
        }
    }
}

/// (#39) True when the caller asked for certificate verification, which
/// only means something over TLS.
fn tls_verification_requested(opts: &ConnectOpts) -> bool {
    let v = opts.ssl_verify.trim().to_ascii_lowercase();
    v == "ca" || v == "full" || opts.ssl_root_cert.is_some()
}

/// A live connection to an NPS appliance.
pub struct Connection {
    s: Box<dyn Stream>,
    /// Raw socket fd, captured at connect — the TLS upgrade hands it to
    /// OpenSSL while the original TcpStream stays alive inside the box.
    #[allow(dead_code)]
    fd: i32,
    /// Affected-row count of the last call: the total of its INSERT, UPDATE
    /// and DELETE statements (#635); with none of them, the count parsed
    /// from the last command tag ("INSERT 0 5"). Each `StatementResult` holds
    /// the count of its own statement.
    pub last_update_count: i64,
    /// dbos descriptor for the statement currently being decoded.
    dbos: Option<DbosDesc>,
    /// GH #5: external-table path allowlist. `None` = unrestricted.
    local_data_dir: Option<String>,
    /// (#656) ConnectOpts::unload_overwrite.
    unload_overwrite: bool,
    /// (#656) ConnectOpts::unload_timestamp.
    unload_timestamp: bool,
    /// (#862) The unload file that the statement being read created by an
    /// exclusive create. It belongs to ONE statement: the CommandComplete tag
    /// of that statement clears it, so an error of a later statement of the
    /// same SQL text never removes it. Removed when that statement fails.
    unl_created: Option<UnlCreated>,
    /// A containment refusal recorded mid-statement, surfaced at 'Z'.
    ///
    /// It cannot be returned where it happens: the external-table channel is
    /// mid-conversation, and abandoning it leaves the connection one message out
    /// of phase for every later statement (the same desync trap as surfacing a
    /// server 'E' without draining to 'Z'). So the refusal is recorded, the
    /// protocol carried to its normal end with the data discarded, and the
    /// statement failed once the server is ready again.
    ext_refused: Option<String>,
    /// (#29, #292) A load that could not read its client file. The 12-byte
    /// ERROR frame is sent, the statement reads the server's answer ('x',
    /// 'e', 'E', 'Z'), and `query` then fails with this local reason plus the
    /// server text. The connection stays open. Only a lost link or the guard
    /// deadline closes it.
    ext_load_error: Option<String>,
    /// The server aborted an external-table load ('x'), for example when
    /// the bad rows reach MAXERRORS. Its answer goes on ('e', 'E', 'Z'):
    /// the reader keeps it and fails the call at 'Z', so the connection
    /// stays in step. A return at 'x' closed the socket mid-answer, and a
    /// close mid-query restarts NPS 7.2 (#188).
    ext_parser_abort: bool,
    /// (CATALOG-AND-LOAD.md 7) While the bulk load runs its INSERT: the
    /// one file that the server may read, and the one directory that it
    /// may write its log files into. `None` outside a load.
    load_expect: Option<LoadExpect>,
    /// (#947) ConnectOpts::char_varchar_encoding.
    char_enc: latin9::CharEncoding,
    /// (#1063) ConnectOpts::json_encoding.
    json_enc: latin9::JsonEncoding,
    /// (#1013) The version numbers of the server, read once by the catalog.
    pub(crate) nps_version: Option<Vec<u32>>,
    /// The identifier_case of the server, read once (catalog names).
    pub(crate) identifier_case: Option<String>,
    /// The command tag of the last statement ("INSERT 0 5"); see
    /// [`Connection::status_message`].
    status_message: Option<String>,
    /// True while a [`Transaction`] guard owns the transaction: SQL text
    /// that ends it (COMMIT, ROLLBACK, END, ABORT) is refused.
    tx_guard: bool,
    /// (#947, #964) The first value of this call that the driver could not
    /// decode (CHAR or VARCHAR with `char_enc`; NCHAR, NVARCHAR, JSON or a
    /// text row as UTF-8), and the count of results kept before its result
    /// set. Like `ext_refused`, it is recorded mid-answer and surfaced at
    /// 'Z' (or with the server error): a return mid-answer closes the
    /// connection, and a close mid-query restarts NPS 7.2.
    decode_error: Option<(String, usize)>,
    closed: bool,
    /// (#158) NoticeResponse texts of the last statement, oldest first.
    notices: Vec<String>,
    /// (#158) The statement results of the running (or the last failed)
    /// query; see [`Connection::take_partial_results`].
    results: Vec<StatementResult>,
    /// (#158) A transaction is open on the server. NPS sends no transaction
    /// status in ReadyForQuery, so the driver follows the command tags:
    /// BEGIN opens, COMMIT and ROLLBACK close.
    in_tx: bool,
    /// (#158) A statement failed inside the open transaction. The server
    /// now ignores every statement (tag *ABORT STATE*) and turns COMMIT
    /// into a rollback, so the driver refuses all but ROLLBACK.
    tx_failed: bool,
    /// (#134) The TLS session, when the connection uses TLS.
    tls_info: Option<TlsInfo>,
    /// (#188) Address, pid and key for a CancelRequest ('K' at login).
    pub(crate) cancel_target: Option<CancelTarget>,
    /// (#188) The deadline state that the query stream ([`cancel::Timed`])
    /// shares. `None` before the login ends and after the close.
    pub(crate) timer: Option<cancel::SharedTimer>,
    /// (#188) The query timeout of every call; `None` = no limit.
    query_timeout: Option<std::time::Duration>,
    /// (#188) The running call, shared with every [`CancelHandle`].
    run_state: std::sync::Arc<cancel::RunState>,
    /// (#158) The last BEGIN/COMMIT/ROLLBACK tag of the running query.
    last_tx_tag: Option<&'static str>,
    /// (#158) The running query got the tag *ABORT STATE*.
    saw_abort_state: bool,
    /// (#158) The running query got a server ErrorResponse 'E'. Only such an
    /// error fails a transaction: a client-side refusal sends nothing.
    server_error: bool,
    /// (#158) The running query read its ReadyForQuery 'Z', so the stream is
    /// in step. An error before 'Z' closes the connection.
    reached_ready: bool,
    /// (#247) The answer of a COMMIT in the running query says that the
    /// server rolled back (40000). `query_inner` reads on to 'Z' to keep the
    /// stream in step, then returns this error.
    commit_answer: Option<String>,
    /// (#282) A notice with "COMMIT ignored" of the statement whose command
    /// tag is not read yet. Kept apart from `notices`, which drop the oldest.
    commit_ignored: Option<String>,
    /// (#273) A handle on the socket for the receive timeout of the
    /// handshake error reader. `Some` only while `connect` runs.
    hs_ctl: Option<Box<dyn cancel::SockCtl>>,
    /// (#1014) A statement of this connection can have changed the session
    /// (see [`crate::pool::changes_session`]), or the caller said so with
    /// [`Connection::mark_session_dirty`]. A pool never reuses it.
    session_dirty: bool,
    /// (#1014) The query timeout and the drain limit that connect set up.
    /// [`Connection::recycle`] restores them for the next borrower.
    base_query_timeout: Option<std::time::Duration>,
    base_drain: std::time::Duration,
    /// (#1070) The TLS pending probe, for the deadline stream.
    tls_pending: Option<Box<dyn Fn() -> usize + Send>>,
    /// (#1070, 9.10.1) A cancel of the last call crossed its complete
    /// answer in an open transaction, and its late 'E' has not come yet.
    late_cancel: bool,
    /// (#1070) This call read a late 'E' of an earlier cancel.
    late_hit: bool,
}

/// The read side of the answer stream, buffered. The protocol reads a
/// message in four small steps (type byte, marker, length, body), and each
/// step was one system call, so a result of a million rows cost four
/// million of them. The buffer takes one large read and serves the small
/// steps from memory. A large read, or a read with nothing buffered that is
/// as big as the buffer, goes straight to the stream. Writes pass through
/// at once, so a request still leaves in the order the protocol needs.
/// The buffer sits OUTSIDE the deadline stream, so every fill still runs
/// the timeout and cancel logic of that stream.
pub(crate) struct ReadBuf<S> {
    inner: S,
    buf: Vec<u8>,
    pos: usize,
    end: usize,
    /// Bytes held in the buffer, shared with the deadline stream. The
    /// socket looks idle to poll(2) while the buffer still holds a late
    /// 'E', so every "is input waiting" test must add this count.
    held: std::sync::Arc<std::sync::atomic::AtomicUsize>,
}

const READ_BUF_SIZE: usize = 64 * 1024;

impl<S> ReadBuf<S> {
    pub(crate) fn new(inner: S) -> Self {
        ReadBuf { inner, buf: vec![0u8; READ_BUF_SIZE], pos: 0, end: 0, held: Default::default() }
    }
    /// The shared count of buffered bytes.
    pub(crate) fn held(&self) -> std::sync::Arc<std::sync::atomic::AtomicUsize> { self.held.clone() }
    fn sync_held(&self) { self.held.store(self.end - self.pos, std::sync::atomic::Ordering::Release); }
}

impl<S: Read> Read for ReadBuf<S> {
    fn read(&mut self, out: &mut [u8]) -> std::io::Result<usize> {
        if out.is_empty() { return Ok(0); }
        if self.pos == self.end {
            if out.len() >= self.buf.len() { return self.inner.read(out); }
            let n = self.inner.read(&mut self.buf)?;
            self.pos = 0;
            self.end = n;
            if n == 0 { return Ok(0); }
        }
        let n = out.len().min(self.end - self.pos);
        out[..n].copy_from_slice(&self.buf[self.pos..self.pos + n]);
        self.pos += n;
        self.sync_held();
        Ok(n)
    }
}

impl<S: Write> Write for ReadBuf<S> {
    fn write(&mut self, b: &[u8]) -> std::io::Result<usize> { self.inner.write(b) }
    fn flush(&mut self) -> std::io::Result<()> { self.inner.flush() }
}

/// (#29) The stream of a connection the server ended: every call fails.
struct ClosedStream;
impl Read for ClosedStream {
    fn read(&mut self, _b: &mut [u8]) -> std::io::Result<usize> {
        Err(std::io::Error::new(std::io::ErrorKind::NotConnected, "connection closed"))
    }
}
impl Write for ClosedStream {
    fn write(&mut self, _b: &[u8]) -> std::io::Result<usize> {
        Err(std::io::Error::new(std::io::ErrorKind::NotConnected, "connection closed"))
    }
    fn flush(&mut self) -> std::io::Result<()> { Ok(()) }
}

// (#65) Bounds on server-supplied sizes. A violation is a protocol error: the
// call returns Err and the connection is closed, never a panic.
const MAX_MSG_LEN: usize = 64 << 20;          // one message body or block
const MAX_EXT_NAME: usize = 65536;           // (#95) NUL-terminated ext name
const MAX_EXT_BLOCK: i32 = 1 << 24;           // 16 MiB, as in the C driver
const MAX_DBOS_FIELD_SIZE: i32 = 65536;       // a Netezza row is at most 64 KiB
const MALFORMED: &str = "malformed server message: ";
/// (#273) The longest handshake error text, and the one deadline for reading it.
const MAX_HS_ERROR: usize = 1 << 20;
const HS_ERROR_DEADLINE: std::time::Duration = std::time::Duration::from_secs(5);
/// A function that [`Connection::connect`] runs on a new connection, after
/// the login and before `connect` returns; see
/// [`ConnectOpts::with_on_connect`].
#[derive(Clone)]
pub struct OnConnect(std::sync::Arc<dyn Fn(&mut Connection) -> Result<()> + Send + Sync>);

impl std::fmt::Debug for OnConnect {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result { f.write_str("OnConnect(..)") }
}

/// (#134) Shuts the socket down when `connect` fails, so a refusal never
/// leaves the session open at the server. `connect` disarms it on success.
struct ShutdownOnError(Option<TcpStream>);
impl Drop for ShutdownOnError {
    fn drop(&mut self) {
        if let Some(s) = self.0.take() { let _ = s.shutdown(std::net::Shutdown::Both); }
    }
}

/// (#134) require_forward_secrecy and a session that would be cleartext.
const FS_NEEDS_TLS: &str = "require_forward_secrecy needs a TLS session, but the server declined TLS \
    (or the security level allows cleartext); the connection was closed before authentication.";

/// (#158) The tag NPS gives a statement that it ignored in an aborted transaction.
const ABORT_STATE: &str = "*ABORT STATE*";
/// (#158) The error for a statement refused in an aborted transaction.
const TX_ABORTED: &str = "[25P02] the transaction is aborted because an earlier statement failed; roll back";

/// (#247) The server answered COMMIT with the tag ROLLBACK.
const COMMIT_GOT_ROLLBACK: &str =
    "[40000] the transaction was rolled back, not committed: the server answered COMMIT with ROLLBACK";
/// (#247) The link was lost during the COMMIT round trip, before its answer.
const COMMIT_UNKNOWN: &str = "[08007] commit outcome unknown: the connection was lost during COMMIT, \
    before the answer arrived, so the server may or may not have committed; the driver sent no ROLLBACK. \
    Check the data before you run the transaction again";

/// (#282) The error for a COMMIT that the server answered with the notice
/// "COMMIT ignored": the server rolled back. It keeps the notice text.
fn commit_ignored_error(notice: &str) -> String {
    format!("[40000] the transaction was rolled back, not committed: the server answered COMMIT \
             with the notice: {notice}")
}

/// (#247) True when `sql` is one bare COMMIT statement: COMMIT, COMMIT WORK
/// or COMMIT TRANSACTION, with optional blanks, comments and a final
/// semicolon. Comments are skipped as `first_keyword_is` skips them. Text
/// with a quote or a non-ASCII byte is never a bare COMMIT.
fn is_single_commit(sql: &str) -> bool {
    if !sql.is_ascii() || sql.contains('\'') || sql.contains('"') { return false; }
    let b = sql.as_bytes();
    let mut text = String::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i..].starts_with(b"--") {
            i = sqllex::line_comment_end(b, i);
            text.push(' ');
        } else if b[i..].starts_with(b"/*") {
            match sqllex::skip_block_comment(b, i) { Some(e) => i = e, None => return false }
            text.push(' ');
        } else {
            text.push(b[i] as char);
            i += 1;
        }
    }
    let t = text.trim().trim_end_matches(';').trim().to_ascii_uppercase();
    matches!(t.split_whitespace().collect::<Vec<_>>().as_slice(),
             ["COMMIT"] | ["COMMIT", "WORK"] | ["COMMIT", "TRANSACTION"])
}

/// (#488) The driver sets DateStyle ISO at connect and parses ISO date text
/// only. After a SQL SET DATESTYLE the server sends dates in another text
/// form, and the reads would fail or give wrong values. Refuse the statement
/// before anything is sent.
fn refuse_set_datestyle(sql: &str) -> Result<()> {
    if sets_datestyle(sql) {
        return Err(Error::new("[0A000] SET DATESTYLE is refused: the driver reads DATE and TIMESTAMP \
                          text in the ISO style only, and another DateStyle makes it decode \
                          dates wrongly (#488); format a date in SQL with TO_CHAR; nothing was sent"));
    }
    Ok(())
}

/// (#488) True when a statement of `sql` is SET [SESSION | LOCAL] DATESTYLE.
/// Statements split at a ';' outside literals, quoted identifiers and
/// comments.
fn sets_datestyle(sql: &str) -> bool {
    let b = sql.as_bytes();
    let skip = |mut i: usize| -> usize {
        while i < b.len() {
            if b[i].is_ascii_whitespace() || b[i] == b';' { i += 1; }
            else if b[i..].starts_with(b"--") {
                i = sqllex::line_comment_end(b, i);
            } else if b[i..].starts_with(b"/*") {
                i = sqllex::skip_block_comment(b, i).unwrap_or(b.len());
            } else { break; }
        }
        i
    };
    let word = |i: usize| -> (String, usize) {
        let i = skip(i);
        // (QUOTED SET NAME, review of #1126) NPS takes a double-quoted
        // parameter name too: SET "DATESTYLE" and SET "datestyle" both
        // change the DateStyle (proven live on 7.2 and 11.2). So read a
        // quoted name by its content ("" is one quote) and compare it
        // without case, as the server does. A name with no closing quote
        // is no name.
        if b.get(i) == Some(&b'"') {
            let mut j = i + 1;
            let mut name = String::new();
            while j < b.len() {
                if b[j] == b'"' {
                    if b.get(j + 1) == Some(&b'"') { name.push('"'); j += 2; continue; }
                    return (name.to_ascii_uppercase(), j + 1);
                }
                let k = j + sql[j..].chars().next().map_or(1, char::len_utf8);
                name.push_str(&sql[j..k]);
                j = k;
            }
            return (String::new(), j);
        }
        let mut j = i;
        while j < b.len() && (b[j].is_ascii_alphanumeric() || b[j] == b'_') { j += 1; }
        (sql[i..j].to_ascii_uppercase(), j)
    };
    let mut i = 0;
    let mut start = true;
    while i < b.len() {
        if start {
            i = skip(i);
            if i >= b.len() { return false; }
            start = false;
            let (w, mut j) = word(i);
            // (#1054) ALTER SESSION SET DATESTYLE is the same change as SET
            // DATESTYLE: read past "ALTER SESSION" and check the SET.
            let w = if w == "ALTER" {
                let (w2, j2) = word(j);
                if w2 == "SESSION" { let (w3, j3) = word(j2); j = j3; w3 } else { w }
            } else { w };
            if w == "SET" {
                let (mut w, j) = word(j);
                if w == "SESSION" || w == "LOCAL" { w = word(j).0; }
                if w == "DATESTYLE" { return true; }
            }
        }
        let c = b[i];
        if c == b'\'' || c == b'"' {
            let mut j = i + 1;
            while j < b.len() {
                if b[j] == c {
                    if j + 1 < b.len() && b[j + 1] == c { j += 2; continue; }
                    break;
                }
                j += 1;
            }
            i = j + 1;
        } else if c == b';' {
            start = true;
            i += 1;
        } else if b[i..].starts_with(b"--") {
            i = sqllex::line_comment_end(b, i);
        } else if b[i..].starts_with(b"/*") {
            i = sqllex::skip_block_comment(b, i).unwrap_or(b.len());
        } else {
            i += 1;
        }
    }
    false
}

/// (#1054, contract section 6) One DEBUG line per applied session setting,
/// with its source and value, through the `log` facade. Without the `log`
/// feature the crate has no logger, and this does nothing.
#[cfg(feature = "log")]
fn log_applied_setting(s: &session::Resolved) {
    log::debug!(target: "smartwire", "session setting {} = {:?} applied (from {})", s.name, s.value, s.source);
}
#[cfg(not(feature = "log"))]
fn log_applied_setting(_s: &session::Resolved) {}

/// (#158) True when the first keyword of `sql`, after blanks and comments,
/// is `kw` (ASCII, any case).
fn first_keyword_is(sql: &str, kw: &str) -> bool {
    let b = sql.as_bytes();
    let mut i = 0;
    while i < b.len() {
        if b[i].is_ascii_whitespace() { i += 1; }
        else if b[i..].starts_with(b"--") {
            i = sqllex::line_comment_end(b, i);
        } else if b[i..].starts_with(b"/*") {
            match sqllex::skip_block_comment(b, i) { Some(e) => i = e, None => return false }
        } else { break; }
    }
    let end = i + kw.len();
    end <= b.len() && b[i..end].eq_ignore_ascii_case(kw.as_bytes())
        && b.get(end).map_or(true, |c| !(c.is_ascii_alphanumeric() || *c == b'_'))
}

/// (#158) At most this many notices are kept per statement; older ones drop.
/// GROOM and long EXPLAIN plans can send many, and memory must stay bounded.
pub const MAX_NOTICES: usize = 100;
/// (#158) Notices keep at most this many bytes per call; older ones drop.
pub const MAX_NOTICE_BYTES: usize = 1 << 20;
fn malformed(what: impl std::fmt::Display) -> Error { Error::new(format!("{MALFORMED}{what}")) }
/// Bounds-checked sub-slice b[o..o+n].
fn sl(b: &[u8], o: usize, n: usize) -> Result<&[u8]> {
    o.checked_add(n).and_then(|e| b.get(o..e))
        .ok_or_else(|| malformed(format!("{n} bytes at offset {o} exceed a {}-byte record", b.len())))
}

impl Connection {
    // ---- external-table path containment (GH #5) --------------------------

    /// Record a containment refusal without disturbing the wire.
    fn ext_refuse(&mut self, message: String) {
        if self.ext_refused.is_none() {
            self.ext_refused = Some(message);   // keep the FIRST reason
        }
    }

    /// Resolve a server-supplied exttab path; `None` when refused.
    ///
    /// Compares CANONICAL paths. A string-prefix test is worthless: it passes
    /// "..", an absolute path, a symlink pointing out, and a sibling directory
    /// that merely shares the prefix ("/allowedevil" vs "/allowed"). The path
    /// often does not exist yet (an unload creates it), so the PARENT is
    /// canonicalised and the file name re-attached.
    fn checked_ext_path(&mut self, candidate: &str) -> Option<String> {
        let cfg = match &self.local_data_dir {
            None => return Some(candidate.to_string()),   // unset: unchanged
            Some(d) => d.clone(),
        };
        let root = match std::fs::canonicalize(&cfg) {
            Ok(r) => r,
            Err(e) => {
                self.ext_refuse(format!(
                    "external-table containment: local_data_dir {cfg:?} cannot be resolved: {e}"));
                return None;
            }
        };
        // (#466) A relative name resolves against local_data_dir, not the
        // process working directory. All drivers use the same rule.
        let joined = root.join(candidate);   // join keeps an absolute candidate as it is
        let p = joined.as_path();
        let base = match p.file_name() {
            Some(b) => b.to_string_lossy().into_owned(),
            None => {
                self.ext_refuse(format!(
                    "external-table path refused: the server asked for {candidate:?}, whose \
                     final component is not a file name"));
                return None;
            }
        };
        if base == "." || base == ".." {
            self.ext_refuse(format!(
                "external-table path refused: the server asked for {candidate:?}, whose final \
                 component is not a file name"));
            return None;
        }
        let parent = match p.parent() {
            Some(d) if !d.as_os_str().is_empty() => d.to_path_buf(),
            _ => std::path::PathBuf::from("."),
        };
        let resolved = match std::fs::canonicalize(&parent) {
            Ok(d) => d.join(&base),
            Err(e) => {
                self.ext_refuse(format!(
                    "external-table path refused: the server asked for {candidate:?}, whose \
                     directory cannot be resolved: {e}"));
                return None;
            }
        };
        if resolved != root && !resolved.starts_with(&root) {
            self.ext_refuse(format!(
                "external-table path refused: the server asked for {candidate:?}, which resolves \
                 to {resolved:?}, outside the configured local_data_dir {root:?}. This is the \
                 GH #5 containment check; it fires when an appliance (or something impersonating \
                 one) names a path outside the allowlist."));
            return None;
        }
        Some(resolved.to_string_lossy().into_owned())
    }

    /// (#656, owner decision) Open a load log, bad or stats file: exclusive,
    /// no symlink follow. When the name exists, try name.2, name.3 and so on,
    /// so an old log is never appended to, replaced or lost. Returns the file
    /// and the name used.
    /// (#656) Open the unload file. Without unload_overwrite the open is
    /// exclusive. With unload_timestamp set (owner decision), a taken name
    /// gives NAME.YYYYMMDD-HHMMSS in local time, then .2, .3, each opened
    /// exclusively with no symlink follow, and a WARNING names the file.
    /// unload_overwrite wins when both are set.
    fn open_unload_target(&mut self, target: &str) -> std::result::Result<std::fs::File, OpenFail> {
        let exclusive = !self.unload_overwrite;
        self.unl_created = None;
        let opened = self.open_unload_target_inner(target, exclusive);
        if let (Ok((f, used)), true) = (&opened, exclusive) {
            self.record_created(f, used);
        }
        opened.map(|(f, _)| f)
    }

    fn open_unload_target_inner(&mut self, target: &str, exclusive: bool)
        -> std::result::Result<(std::fs::File, String), OpenFail> {
        match self.open_ext_file(target, false, exclusive) {
            Err(e) if exclusive && self.unload_timestamp && extopen::is_exists_refusal(&e) => {
                let stamped = format!("{target}.{}", extopen::local_stamp());
                let (f, used) = self.open_log_unique(&stamped)?;
                let msg = format!("the unload file {target:?} exists already; the driver wrote the \
                                   rows to {used:?} (unload_timestamp, #656)");
                eprintln!("WARNING: smartwire: {msg}");
                self.push_notice(format!("WARNING: {msg}"));
                Ok((f, used))
            }
            r => r.map(|f| (f, target.to_string())),
        }
    }

    /// (#862) Remember a file that this statement created by an exclusive
    /// create (a regular file, not a FIFO, not the null device).
    #[cfg(unix)]
    fn record_created(&mut self, f: &std::fs::File, path: &str) {
        use std::os::unix::fs::MetadataExt;
        use std::os::unix::io::AsRawFd;
        let Ok(m) = f.metadata() else { return; };
        if !m.file_type().is_file() { return; }
        // The kernel path of the OPENED file (Linux), else the name as given.
        let real = std::fs::read_link(format!("/proc/self/fd/{}", f.as_raw_fd()))
            .unwrap_or_else(|_| std::path::PathBuf::from(path));
        let (Some(parent), Some(name)) = (real.parent(), real.file_name()) else { return; };
        let dir = std::fs::File::open(parent).ok();
        self.unl_created = Some(UnlCreated {
            dir, dirpath: parent.to_string_lossy().into_owned(),
            name: name.to_string_lossy().into_owned(), dev: m.dev(), ino: m.ino() });
    }
    /// Not Unix (Windows): no device and inode, no directory handle. Record the
    /// name only, so that the cleanup can say that it cannot remove the file.
    #[cfg(not(unix))]
    fn record_created(&mut self, f: &std::fs::File, path: &str) {
        if !f.metadata().map(|m| m.file_type().is_file()).unwrap_or(false) { return; }
        self.unl_created = Some(UnlCreated { dir: None, dirpath: String::new(), name: path.to_string(), dev: 0, ino: 0 });
    }

    /// (#862) The statement ended. When it failed, remove the file that it
    /// created, so that the caller can run the same unload again: a partial
    /// file must not stay behind as if it were a good result. The name is
    /// removed only when it still points at the created file (device and
    /// inode, no link followed). The original error stays the error; a
    /// failed removal is a WARNING and a note at the end of the text.
    fn unload_cleanup(&mut self, result: Result<()>) -> Result<()> {
        let Some(created) = self.unl_created.take() else { return result; };
        let Err(e) = result else { return Ok(()); };
        let note = Self::remove_if_same(&created);
        match note {
            None => Err(e),
            Some(n) => {
                eprintln!("WARNING: smartwire: {n}");
                Err(Error { message: format!("{} ({n})", e.message), sqlstate: e.sqlstate, bad_rows: e.bad_rows })
            }
        }
    }

    #[cfg(unix)]
    fn remove_if_same(c: &UnlCreated) -> Option<String> {
        use std::os::unix::fs::MetadataExt;
        use std::os::unix::io::AsRawFd;
        // The name is looked up IN the directory that was opened with the
        // file (through its descriptor), never through a path that a swap of
        // a parent directory could redirect. /proc/self/fd/N is the kernel
        // link to that very directory. Where there is no /proc (macOS), the
        // lookup goes by the recorded directory path: a swap of a parent
        // directory is then a limit. Residual limit for both: between the
        // check and the unlink another process with write access to that
        // directory can swap the name; POSIX has no unlink by inode.
        let (dev, ino) = (c.dev, c.ino);
        let via_proc = c.dir.as_ref()
            .map(|d| format!("/proc/self/fd/{}", d.as_raw_fd()))
            .filter(|p| std::path::Path::new(p).is_dir());
        let path = match via_proc {
            Some(p) => format!("{p}/{}", c.name),
            None => format!("{}/{}", c.dirpath, c.name),
        };
        let path = path.as_str();
        match std::fs::symlink_metadata(path) {
            // The directory is known and the lookup worked, so NotFound means that the file is gone.
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
            Err(e) => Some(format!("the driver could not check the partial unload file {path:?}: {e}")),
            Ok(m) if m.file_type().is_file() && m.dev() == dev && m.ino() == ino => {
                match std::fs::remove_file(path) {
                    Ok(()) => None,
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
                    Err(e) => Some(format!("the driver could not remove the partial unload file {path:?}: {e}")),
                }
            }
            Ok(_) => None, // the name points at another file now: keep it
        }
    }
    /// Windows: the driver has no safe identity of the created file here (no device and
    /// inode, no handle-based delete), so it removes nothing and says so.
    #[cfg(not(unix))]
    fn remove_if_same(c: &UnlCreated) -> Option<String> {
        Some(format!("the driver cannot remove the partial unload file {:?} on this platform; remove it before you run the unload again", c.name))
    }

    fn open_log_unique(&self, path: &str) -> std::result::Result<(std::fs::File, String), OpenFail> {
        const MAX_SUFFIX: u32 = 1000;
        for n in 1..=MAX_SUFFIX {
            let name = if n == 1 { path.to_string() } else { format!("{path}.{n}") };
            match self.open_ext_file_fifo(&name, false, true, false) {
                Err(e) if extopen::is_exists_refusal(&e) => continue,
                r => return r.map(|f| (f, name)),
            }
        }
        Err(OpenFail::Violation(format!(
            "{path:?} and the names {path:?}.2 to .{MAX_SUFFIX} exist already (#656)")))
    }

    /// (#51) Open a path that `checked_ext_path` allowed. With
    /// `local_data_dir` unset this is the plain open, unchanged. With it set,
    /// the final component is opened without following a link and the opened
    /// file is validated (see `extopen`).
    ///
    /// (#656) With `exclusive` set, an unload never replaces a file that
    /// exists: the server names the file, so a plain create could overwrite
    /// any client file the user can write. An existing FIFO still opens.
    fn open_ext_file(&self, path: &str, load: bool, exclusive: bool) -> std::result::Result<std::fs::File, OpenFail> {
        self.open_ext_file_fifo(path, load, exclusive, true)
    }

    /// `open_ext_file`. `allow_fifo` false (a log file) counts an existing
    /// FIFO as a taken name (#656).
    fn open_ext_file_fifo(&self, path: &str, load: bool, exclusive: bool, allow_fifo: bool)
        -> std::result::Result<std::fs::File, OpenFail> {
        match &self.local_data_dir {
            None => {
                let r = if load {
                    std::fs::File::open(path)
                } else if exclusive {
                    match std::fs::OpenOptions::new().create_new(true).write(true).open(path) {
                        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                            if !allow_fifo || !extopen::is_fifo(path) { return Err(extopen::exists_refusal(path)); }
                            return extopen::open_fifo_nofollow(path);
                        }
                        r => r,
                    }
                } else {
                    // (#466) An unload replaces the file: append made a
                    // repeated export duplicate the rows. (#656) Never
                    // through a final symlink.
                    return extopen::open_write_nofollow(path);
                };
                r.map_err(OpenFail::Io)
            }
            Some(root) => extopen::open_checked_full(path, load, root, exclusive, allow_fifo, false),
        }
    }

    // ---- low-level reads/writes (message envelope is BIG-endian) ----------

    fn send(&mut self, payload: &[u8]) -> Result<()> {
        // wire = [int32 totalLen][payload]; totalLen counts its own 4 bytes
        let total = (payload.len() + 4) as u32;
        self.s.write_all(&total.to_be_bytes())?;
        self.s.write_all(payload)?;
        self.s.flush()?;
        Ok(())
    }
    fn read_byte(&mut self) -> Result<u8> {
        let mut b = [0u8; 1];
        self.s.read_exact(&mut b)?;
        Ok(b[0])
    }
    fn read_n(&mut self, n: usize) -> Result<Vec<u8>> {
        if n > MAX_MSG_LEN { return Err(malformed(format!("length {n} exceeds {MAX_MSG_LEN}"))); }
        let mut buf = vec![0u8; n];
        self.s.read_exact(&mut buf)?;
        Ok(buf)
    }
    fn read_i32(&mut self) -> Result<i32> {
        let b = self.read_n(4)?;
        Ok(i32::from_be_bytes(b.try_into().unwrap()))
    }
    /// A handshake/auth step that expects a specific frame and gets 'E'
    /// instead is being handed the server's own explanation of why. Read
    /// the text and surface it, instead of reporting only the frame letter.
    /// Live case: GSS auth against a user pinned to AUTH LOCAL showed only
    /// "expected 'R' continuation, got 0x45". Reused at every handshake and
    /// auth "unexpected frame" site, and at the end of the login.
    ///
    /// (#273) The text after a handshake 'E' has three shapes (measured on
    /// NPS 7.2 and 11.2, and in the Julia, Ruby and C drivers):
    /// - bare text up to a NUL (the secure-session refusal, a bad password);
    /// - a marker (0x00000000 or 0xFFFFFFFF), an int32 length and the text
    ///   (a wrong database name after the login: `FATAL 1:  Database "X"
    ///   does not exist.`);
    /// - an int32 length and the text.
    /// Bare text never starts with 0x00 or 0xFF, and a length below 16 MiB
    /// always starts with 0x00, so the first byte decides. The reader never
    /// reads past the frame, and the whole read has ONE deadline
    /// ([`HS_ERROR_DEADLINE`]), so a server that keeps the socket open
    /// cannot block it. The old reader took the first four text bytes as a
    /// length for the bare form, and gave "/FATAL ..." or an empty reason
    /// for the framed form.
    fn read_error_body(&mut self) -> Result<String> {
        let end = std::time::Instant::now() + HS_ERROR_DEADLINE;
        let b1 = self.hs_fill(1, end);
        let body: Vec<u8> = match b1.first().copied() {
            None => Vec::new(),                       // closed right after 'E': no reason
            Some(b) if b != 0x00 && b != 0xFF => {    // bare text
                let mut text = b1;
                while text.last() != Some(&0) && text.len() < MAX_HS_ERROR {
                    let next = self.hs_fill(1, end);
                    if next.is_empty() { break; }     // closed after the text, no NUL: keep it
                    text.extend(next);
                }
                text
            }
            Some(_) => {                              // a marker or a length
                let mut head = b1;
                head.extend(self.hs_fill(3, end));
                if head.len() < 4 { Vec::new() } else {
                    let mut len = i32::from_be_bytes(head[..4].try_into().unwrap());
                    if len == 0 || len == -1 {        // that was the marker (or a length of 0)
                        let l = self.hs_fill(4, end);
                        len = if l.len() < 4 { 0 } else { i32::from_be_bytes(l.try_into().unwrap()) };
                    }
                    if len < 0 || len as usize > MAX_HS_ERROR {
                        return Err(malformed(format!("error message length {len} out of range")));
                    }
                    self.hs_fill(len as usize, end)
                }
            }
        };
        let text = String::from_utf8_lossy(&body);
        let text = text.split('\0').next().unwrap_or("").trim();
        // An empty text must still say what failed: never "failed: " alone.
        Ok(if text.is_empty() {
            "the server gave no reason (check the database name, the user name and the password)".into()
        } else { text.to_string() })
    }

    /// Read up to `n` bytes before the instant `end`. It stops early at EOF,
    /// at an error and at the deadline, and returns what it has.
    fn hs_fill(&mut self, n: usize, end: std::time::Instant) -> Vec<u8> {
        let mut buf = vec![0u8; n];
        let mut got = 0;
        while got < n {
            let now = std::time::Instant::now();
            if now >= end { break; }
            if let Some(ctl) = &self.hs_ctl {
                if ctl.set_read_timeout(Some((end - now).max(std::time::Duration::from_millis(1)))).is_err() { break; }
            }
            match self.s.read(&mut buf[got..]) {
                Ok(0) => break,
                Ok(k) => got += k,
                Err(e) if matches!(e.kind(), std::io::ErrorKind::Interrupted) => {}
                Err(e) if matches!(e.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut) => {}
                Err(_) => break,
            }
        }
        buf.truncate(got);
        buf
    }

    fn expect_n(&mut self, step: &str) -> Result<()> {
        match self.read_byte()? {
            b'N' => Ok(()),
            b'E' => {
                let msg = self.read_error_body()?;
                Err(Error::new(format!("{step}: authentication failed: {msg} (frame 'E')")))
            }
            other => Err(Error::new(format!("{step}: expected 'N' got 0x{other:02x}"))),
        }
    }

    // ---- Kerberos wire framing ----------------------------------------------
    // ★ TWO LENGTH CONVENTIONS coexist on this socket. `send()` above writes
    // an int32 length that INCLUDES its own 4 bytes. The krb5_sendauth
    // fields below use an int32 length that EXCLUDES itself — that is
    // literally what MIT's krb5_sendauth() puts on the wire and what NPS
    // parses. Reusing `send()` here would corrupt every one of these
    // lengths and the server would hang waiting for 4 bytes that never
    // come. Keep these two helpers separate; do not "simplify" one into
    // the other.

    fn krb_write_lp(&mut self, payload: &[u8]) -> Result<()> {
        self.s.write_all(&(payload.len() as u32).to_be_bytes())?;
        self.s.write_all(payload)?;
        self.s.flush()?;
        Ok(())
    }

    fn krb_read_lp(&mut self) -> Result<Vec<u8>> {
        let len = self.read_i32()?;
        if !(0..=(1 << 20)).contains(&len) {
            return Err(Error::new(format!("Kerberos: implausible field length {len} from server")));
        }
        self.read_n(len as usize)
    }

    /// AUTH_REQ_KRB5 (code 2) — the legacy krb5_sendauth exchange. Everything
    /// Kerberos-side (obtaining the AP-REQ) happens BEFORE the first byte
    /// goes out: PROTOCOL.md is explicit that a driver must fail rather than
    /// leave a half-written token on the wire, which would desync the socket
    /// and make the server's error unreadable.
    fn krb_auth_sendauth(&mut self, host: &str) -> Result<()> {
        let mut ctx = kerberos::GssContext::begin(host)?;
        self.krb_auth_sendauth_with(&mut ctx)
    }

    fn krb_auth_sendauth_with(&mut self, ctx: &mut dyn KrbCtx) -> Result<()> {
        let (tok, _complete) = ctx.step(&[])?;
        let ap = kerberos::strip_gss_wrapper(&tok)?.to_vec();

        // The two strings are two SEPARATE length-prefixed fields, not one
        // blob, and both carry their trailing NUL inside the counted length
        // (19 and 8) — that is literally what MIT's krb5_sendauth() puts on
        // the wire and what NPS parses.
        self.krb_write_lp(b"KRB5_SENDAUTH_V1.0\0")?;
        self.krb_write_lp(b"netezza\0")?;

        // ★ ONE ACK BYTE, and it is easy to miss. The server answers the two
        // strings with a SINGLE byte (0 = accepted) before it will look at
        // the AP-REQ — confirmed by probing the socket between each write
        // against NPS 7.2. Skipping this byte leaves every subsequent read
        // one byte out of phase, which shows up as a nonsense AP-REP length
        // and then a permanent hang.
        let ack = self.read_byte()?;
        if ack != 0 {
            return Err(Error::new(format!(
                "Kerberos: server rejected the sendauth handshake (ack byte 0x{ack:02x}) \
                 — the appliance may not have Kerberos enabled for this database/user")));
        }

        self.krb_write_lp(&ap)?;

        // Then a status int32 (0 = the AP-REQ was accepted), then the AP-REP
        // as a length-prefixed field. A nonzero status means the ticket was
        // refused; report the code rather than blocking on an AP-REP that is
        // not coming.
        let status = self.read_i32()?;
        if status != 0 {
            return Err(Error::new(format!(
                "Kerberos: appliance rejected the AP-REQ (status {status}) — the ticket is \
                 for the wrong service principal, or the appliance's keytab does not match \
                 the KDC")));
        }
        let aprep = self.krb_read_lp()?;
        if aprep.is_empty() || aprep[0] != 0x6f {
            // The reply must be a bare AP-REP ([APPLICATION 15]). Anything
            // else means the framing above drifted — fail loudly here
            // instead of feeding garbage to GSSAPI and blaming Kerberos for
            // a wire bug.
            return Err(Error::new(format!(
                "Kerberos: expected a bare AP-REP (tag 0x6f), got {} bytes starting 0x{:02x}",
                aprep.len(), aprep.first().copied().unwrap_or(0))));
        }

        // (#42) Complete mutual auth against the AP-REP. A failure here is
        // FATAL: a rogue acceptor never validates the AP-REQ and can send any
        // blob tagged 0x6f, so "the server accepted our AP-REQ" proves
        // nothing. Only a verified AP-REP shows the server holds the keytab.
        let wrapped = kerberos::wrap_gss_aprep(&aprep);
        let (_out, complete) = ctx.step(&wrapped).map_err(|e| Error::new(format!(
            "Kerberos: AP-REP mutual-auth verification failed: {e}")))?;
        if !ctx.mutual_authenticated(complete) {
            return Err(Error::new(
                "Kerberos: AP-REP verified but the context is not complete with mutual \
                 authentication; the server is not proven to be the appliance"));
        }
        Ok(()) // caller reads the standard 'R' + AUTH_REQ_OK next
    }

    /// AUTH_REQ_GSS (code 7) — PostgreSQL-style GSS-API exchange. Not the
    /// path this driver takes today (announcing CLIENT_TYPE_ODBC gets code 2
    /// on NPS 7.2), implemented so a differently-configured appliance that
    /// offers 7 still works instead of dying on "unsupported auth code 7".
    /// Tokens go out in NORMAL message framing (`send`, length includes
    /// itself); the server's reply tokens come back as `[int32 len][token]`
    /// with the length EXCLUDING itself, after an 'R' + AUTH_REQ_GSS_CONTINUE
    /// header.
    fn krb_auth_gss(&mut self, host: &str) -> Result<()> {
        let mut ctx = kerberos::GssContext::begin(host)?;
        self.krb_auth_gss_with(&mut ctx)
    }

    fn krb_auth_gss_with(&mut self, ctx: &mut dyn KrbCtx) -> Result<()> {
        let (tok, mut complete) = ctx.step(&[])?;
        self.send(&tok)?;

        loop {
            let t = self.read_byte()?;
            if t == b'E' {
                let msg = self.read_error_body()?;
                return Err(Error::new(format!("GSS auth: authentication failed: {msg} (frame 'E')")));
            }
            if t != b'R' {
                return Err(Error::new(format!("GSS auth: expected 'R' continuation, got 0x{t:02x}")));
            }
            let code = self.read_i32()?;
            // Context established. The caller's post-auth loop copes with
            // the stream resuming at 'K' rather than 'R' because this
            // branch has already consumed the AUTH_REQ_OK header.
            if code == AUTH_REQ_OK {
                // (#42) Accept only a completed, mutually authenticated
                // context: otherwise a rogue server passes as the appliance.
                if !ctx.mutual_authenticated(complete) {
                    return Err(Error::new(
                        "GSS auth: the server sent AUTH_OK but the GSS context is not \
                         complete with mutual authentication; refusing the session"));
                }
                return Ok(());
            }
            if code != AUTH_REQ_GSS_CONTINUE {
                return Err(Error::new(format!("GSS auth: unexpected auth code {code} (expected 8 or 0)")));
            }
            let input = self.krb_read_lp()?;
            let (out, done) = ctx.step(&input)?;
            complete = done;
            if !out.is_empty() {
                self.send(&out)?;
            }
        }
    }

    // ---- connect -----------------------------------------------------------

    /// Open a connection: version negotiation → database → secure session →
    /// HSV2 handshake (announcing ODBC, the master key) → authentication →
    /// session bootstrap. Mirrors the JDBC/nzgo reference step for step.
    pub fn connect(opts: &ConnectOpts) -> Result<Connection> {
        // (#234) Check the level before any network I/O. The server reads
        // an unknown level in its own way: 9 gave a misleading "malformed
        // server message", and -1 connected in cleartext with no sign.
        if !(0..=3).contains(&opts.security_level) {
            return Err(Error::new(format!(
                "security_level {} is not valid: use 0 to 3 (0 prefer unsecured, 1 only unsecured, \
                 2 prefer secured, 3 only secured); no connection was opened", opts.security_level)));
        }
        // (#947) An unknown encoding fails here. A silent fall-back to
        // LATIN9 would give wrong text in every row with no error.
        let char_enc = latin9::CharEncoding::parse(&opts.char_varchar_encoding).map_err(Error::new)?;
        // (#1063) The same for the decoder of the JSON types.
        let json_enc = latin9::JsonEncoding::parse(&opts.json_encoding).map_err(Error::new)?;
        // (#816) A zero drain_timeout would fail every early end at once.
        if opts.drain_timeout.is_zero() {
            return Err(Error::new(
                "drain_timeout must be greater than 0 (default 60 s); no connection was opened"));
        }
        // (#134) security_level 1 never attempts TLS: refuse at once.
        if opts.require_forward_secrecy && opts.security_level == 1 {
            return Err(Error::new(format!("{FS_NEEDS_TLS} (security_level 1 never attempts TLS; no connection was opened)")));
        }
        // (#752) A certificate check (ssl_verify ca/full or ssl_root_cert)
        // needs a TLS session. Level 1 never asks for TLS, so the two
        // options contradict: refuse here with a configuration error. Before,
        // the server answered 'N' and the error blamed an on-path attacker.
        if tls_verification_requested(opts) && opts.security_level == 1 {
            return Err(Error::new("ssl_verify or ssl_root_cert needs TLS, but security_level=1 allows \
                              only cleartext; use security_level 2 or 3, or remove the certificate \
                              setting (no connection was opened)"));
        }
        // (#980) Session settings: every name, value and file is checked
        // here, before any network I/O. A bad one never reaches the server.
        let settings = session::Env::process()
            .and_then(|env| session::resolve(&opts.host, opts.port, &opts.database, &opts.session, &env))
            .map_err(|e| Error::new(format!("{e}; no connection was opened")))?;
        // (#257) Bad keepalive values fail before any socket opens.
        if opts.tcp_keepalive {
            keepalive::validate(opts.tcp_keepalive_idle, opts.tcp_keepalive_interval, opts.tcp_keepalive_count)
                .map_err(Error::new)?;
        }
        let tcp = TcpStream::connect((opts.host.as_str(), opts.port))
            .map_err(|e| Error::new(format!("connect {}:{}: {e}", opts.host, opts.port)))?;
        tcp.set_nodelay(true).ok();
        // (#257) Keepalive, so that a dead peer is found without a statement.
        // A setting that the platform refuses is a warning, never silent.
        if opts.tcp_keepalive {
            #[cfg(unix)]
            let raw = { use std::os::fd::AsRawFd; tcp.as_raw_fd() };
            #[cfg(windows)]
            let raw = { use std::os::windows::io::AsRawSocket; tcp.as_raw_socket() as usize };
            #[cfg(not(any(unix, windows)))]
            let raw = 0i64;
            for w in keepalive::enable(raw, opts.tcp_keepalive_idle, opts.tcp_keepalive_interval,
                                       opts.tcp_keepalive_count) {
                eprintln!("WARNING: smartwire: {w}");
            }
        }
        // (#188) The cancel request goes to the same address, and a clone of
        // the socket sets its receive timeout (also under TLS: same socket).
        let peer = tcp.peer_addr().ok();
        // A connection without the clone could not enforce a query timeout,
        // so the failure is an error, not a silent loss of the timeout.
        // Every platform but Windows (Unix, and a target that is neither)
        // keeps the clone; Windows shares one handle below.
        #[cfg(not(windows))]
        let ctl = tcp.try_clone()
            .map_err(|e| Error::new(format!("connect {}:{}: cannot clone the socket for the query timeout: {e}",
                                       opts.host, opts.port)))?;
        // (#134) Every refusal and every other failure below closes the
        // socket: the guard shuts it down unless the connect succeeds. (A
        // TLS session that drops its stream must not leave the fd open.)
        let mut guard = ShutdownOnError(Some(tcp.try_clone()
            .map_err(|e| Error::new(format!("connect {}:{}: cannot clone the socket: {e}", opts.host, opts.port)))?));
        // (#134) require_forward_secrecy ASKS for TLS: "prefer unsecured" (0)
        // is sent as "prefer secured" (2), or the server answers 'N' to the
        // unsecured preference and the option refuses a server with TLS.
        // (#752) A certificate check asks for TLS the same way: at level 0
        // the server answers 'N' to the unsecured preference.
        let level = if (opts.require_forward_secrecy || tls_verification_requested(opts))
            && opts.security_level == 0 { 2 } else { opts.security_level };
        #[cfg(unix)]
        let fd = { use std::os::fd::AsRawFd; tcp.as_raw_fd() };
        #[cfg(not(unix))]
        let fd = -1;
        // Windows: a timeout set on a try_clone handle does not reach reads
        // on the original handle, so the reader and the control share one
        // handle (see cancel::SharedTcp). Without this the query timeout and
        // the handshake error deadline never fire on Windows. The shared
        // control never sets SO_RCVTIMEO: it waits for readability, so no
        // recv is ever cut off (a cut-off recv can lose data on Windows).
        #[cfg(windows)]
        let (tcp, ctl) = cancel::SharedTcp::pair(tcp);
        // (#273) A second clone sets the receive timeout of the handshake
        // error reader. Dropped when the login ends.
        let hs_ctl: Option<Box<dyn cancel::SockCtl>> = Some(Box::new(ctl.try_clone()
            .map_err(|e| Error::new(format!("connect {}:{}: cannot clone the socket for the error reader: {e}",
                                       opts.host, opts.port)))?));
        let mut c = Connection {
            s: Box::new(tcp), fd, last_update_count: -1, dbos: None,
            local_data_dir: opts.local_data_dir.clone(), unload_overwrite: opts.unload_overwrite, unload_timestamp: opts.unload_timestamp, unl_created: None, ext_refused: None,
            ext_load_error: None, ext_parser_abort: false, load_expect: None, char_enc, json_enc, nps_version: None, identifier_case: None, status_message: None, tx_guard: false, decode_error: None, closed: false, notices: Vec::new(), results: Vec::new(),
            in_tx: false, tx_failed: false, last_tx_tag: None, saw_abort_state: false,
            server_error: false, reached_ready: false, tls_info: None,
            cancel_target: None, timer: None, query_timeout: None,
            run_state: Default::default(), commit_answer: None, commit_ignored: None, hs_ctl,
            session_dirty: false, base_query_timeout: None, base_drain: crate::cancel::DEFAULT_DRAIN_TIMEOUT,
            tls_pending: None, late_cancel: false, late_hit: false,
        };

        // 1. version negotiation: propose 6, walk down on 'M' + ASCII digit.
        let mut version: u16 = 6;
        c.send(&[&HSV2_CLIENT_BEGIN.to_be_bytes()[..], &version.to_be_bytes()[..]].concat())?;
        let hs_version = loop {
            match c.read_byte()? {
                b'N' => break version,
                b'M' => {
                    version = (c.read_byte()? - b'0') as u16;
                    c.send(&[&HSV2_CLIENT_BEGIN.to_be_bytes()[..], &version.to_be_bytes()[..]].concat())?;
                }
                b'E' => {
                    let msg = c.read_error_body()?;
                    return Err(Error::new(format!("version negotiation: authentication failed: {msg} (frame 'E')")));
                }
                other => return Err(Error::new(format!("version negotiation: bad byte 0x{other:02x}"))),
            }
        };

        // 2. database name (string payloads are NUL-terminated)
        c.send(&[&HSV2_DB.to_be_bytes()[..], opts.database.as_bytes(), &[0]].concat())?;
        c.expect_n("send_database")?;

        // 3. secure session. 'S' = server will do TLS: send SSL_CONNECT and
        // upgrade the socket in place; 'N' = proceed in the clear.
        c.send(&[&HSV2_SSL_NEGOTIATE.to_be_bytes()[..], &level.to_be_bytes()[..]].concat())?;
        match c.read_byte()? {
            b'N' => {
                // (#134) The caller asked for forward secrecy, and cleartext
                // has none: refuse before the USER message.
                if opts.require_forward_secrecy {
                    return Err(Error::new(FS_NEEDS_TLS));
                }
                // The answer arrives in CLEARTEXT, before any TLS exists: an
                // on-path attacker can flip 'S' to 'N' and strip the
                // encryption the caller demanded. Level 3 means "only secured
                // session" -- accepting 'N' under it silently voided that
                // guarantee (and any ssl_verify with it). Fail closed.
                // (#39) A requested certificate verification needs TLS too:
                // ssl_verify ca/full or a root certificate make 'N' fatal.
                if opts.security_level >= 3 || tls_verification_requested(opts) {
                    return Err(Error::new(
                        "server (or an on-path attacker) refused TLS ('N') but \
                         security_level 3 or a certificate verification setting \
                         (ssl_verify ca/full, ssl_root_cert) requires a secured \
                         session; refusing to continue in cleartext"));
                }
            }
            b'S' => {
                c.send(&[&HSV2_SSL_CONNECT.to_be_bytes()[..], &0i32.to_be_bytes()[..]].concat())?;
                // (#134) A refused session (require_forward_secrecy) returns
                // here, before the USER message: no auth bytes are sent.
                c.upgrade_tls(&opts.host, &opts.ssl_verify, opts.ssl_root_cert.as_deref(),
                              opts.require_forward_secrecy)?;
            }
            b'E' => {
                let msg = c.read_error_body()?;
                return Err(Error::new(format!(
                    "secure_session: authentication failed: {msg} (frame 'E', securityLevel {level})")));
            }
            other => return Err(Error::new(format!("secure_session: bad byte 0x{other:02x}"))),
        }

        // 4. HSV2 handshake: user, protocol (3,5), pid, CLIENT TYPE (the
        // master key), 64-bit varlena on CP_VERSION 5, then CLIENT_DONE.
        c.send(&[&HSV2_USER.to_be_bytes()[..], opts.user.as_bytes(), &[0]].concat())?;
        c.expect_n("USER")?;
        c.send(&[&HSV2_PROTOCOL.to_be_bytes()[..], &3u16.to_be_bytes()[..], &5u16.to_be_bytes()[..]].concat())?;
        c.expect_n("PROTOCOL")?;
        c.send(&[&HSV2_REMOTE_PID.to_be_bytes()[..], &(std::process::id() as i32).to_be_bytes()[..]].concat())?;
        c.expect_n("REMOTE_PID")?;
        c.send(&[&HSV2_CLIENT_TYPE.to_be_bytes()[..], &CLIENT_TYPE_ODBC.to_be_bytes()[..]].concat())?;
        c.expect_n("CLIENT_TYPE")?;
        if hs_version == CP_VERSION_5 {
            c.send(&[&HSV2_64BIT_VARLENA.to_be_bytes()[..], &1u16.to_be_bytes()[..]].concat())?;
            c.expect_n("64BIT_VARLENA")?;
        }
        c.send(&[&HSV2_CLIENT_DONE.to_be_bytes()[..], &[0][..]].concat())?; // no ack follows

        // 5. authenticate: 'R' + int32 code; MD5/SHA256 hash salt||password,
        // base64 with trailing '=' stripped.
        let mut t = c.read_byte()?;
        if t == b'N' { t = c.read_byte()?; }
        if t == b'E' {
            let msg = c.read_error_body()?;
            return Err(Error::new(format!("auth: authentication failed: {msg} (frame 'E')")));
        }
        if t != b'R' {
            return Err(Error::new(format!("auth: expected 'R' got 0x{t:02x}")));
        }
        let code = c.read_i32()?;
        // A Kerberos-mapped user is offered AUTH_REQ_KRB5 or AUTH_REQ_GSS
        // (which one depends on the announced CLIENT_TYPE). Refuse to
        // continue if the caller did not ask for Kerberos: silently running
        // a GSSAPI exchange for a `Connection::connect()` caller who passed
        // a password would hide the fact that the password was never used.
        if code == AUTH_REQ_KRB5 || code == AUTH_REQ_GSS {
            if !opts.kerberos {
                // #786: NPS sends this code also when the user name does not
                // exist, so the text must not send a mistyped name to Kerberos only.
                return Err(Error::new(format!(
                    "the server asks for Kerberos login for user '{}' (authentication code {code}). \
                     NPS sends this code also when the user name does not exist: check the \
                     user name, or connect with Kerberos (ConnectOpts::new_kerberos())", opts.user)));
            }
            if code == AUTH_REQ_KRB5 {
                c.krb_auth_sendauth(&opts.host)?;
            } else {
                c.krb_auth_gss(&opts.host)?;
            }
        } else if opts.kerberos {
            // Asked for Kerberos, offered a password code: there is no
            // ticket-based path here at all, so say so instead of silently
            // trying (and failing) to use a password we were never given.
            // (#42) AUTH_REQ_OK is refused too: code 0 with no Kerberos
            // exchange means the server never proved its identity.
            if code == AUTH_REQ_OK {
                return Err(Error::new(format!(
                    "Kerberos requested but the server sent AUTH_OK for user '{}' without \
                     any Kerberos exchange; refusing an unauthenticated server", opts.user)));
            }
            return Err(Error::new(format!(
                "Kerberos requested but the server offered password auth code {code} for user \
                 '{}' — this user is not Kerberos-mapped on this appliance", opts.user)));
        } else {
            match code {
                AUTH_REQ_OK => {}
                AUTH_REQ_PASSWORD => {
                    c.send(&[opts.password.as_bytes(), &[0]].concat())?;
                }
                AUTH_REQ_MD5 | AUTH_REQ_SHA256 => {
                    let salt = c.read_n(2)?;
                    let mut input = salt.clone();
                    input.extend_from_slice(opts.password.as_bytes());
                    let digest = if code == AUTH_REQ_MD5 {
                        hash::base64(&hash::md5(&input))
                    } else {
                        hash::base64(&hash::sha256(&input))
                    };
                    let stripped = digest.trim_end_matches('=');
                    c.send(&[stripped.as_bytes(), &[0]].concat())?;
                }
                other => return Err(Error::new(format!("unsupported auth code {other}"))),
            }
        }
        // consume the auth response stream up to ReadyForQuery
        loop {
            let r = c.read_byte()?;
            if r != b'R' && r != b'N' && r != b'E' {
                c.read_n(8)?; // K and friends carry 8 opaque bytes
            }
            match r {
                b'R' => { c.read_n(4)?; }
                b'K' => { // BackendKeyData: pid, secret key (#188: for the cancel)
                    let b = c.read_n(8)?;
                    let pid = i32::from_be_bytes(b[0..4].try_into().unwrap());
                    let key = i32::from_be_bytes(b[4..8].try_into().unwrap());
                    c.cancel_target = peer.map(|addr| CancelTarget { addr, pid, key });
                }
                b'Z' => break,
                b'E' => {
                    let msg = c.read_error_body()?;
                    return Err(Error::new(format!("authentication failed: {msg}")));
                }
                _ => {}
            }
        }

        // 6. session bootstrap. (#1024) The client version goes first, so
        // that every later statement of the session, also a session
        // setting, runs with the data types of this version (JSON, JSONB
        // and JSONPATH on NPS 11.2). Then UTF-8 for all frontend-computed
        // text (dbos tuples keep the stored encoding, see the decode paths)
        // and ISO dates.
        c.run(&format!("SET CLIENT_VERSION = '{CLIENT_VERSION}'"))?;
        c.query("set nz_encoding to 'utf8'")?;
        c.run("set DateStyle to 'ISO'")?;   // (#488) the only DateStyle the guard lets pass
        // (#188) From now on every read goes through the deadline stream.
        c.hs_ctl = None;
        c.install_timer(Some(Box::new(ctl)));
        c.set_drain_timeout(opts.drain_timeout)?;
        c.apply_session_settings(&settings)?;
        // (#1014) The bootstrap and the session settings ARE the session of
        // a fresh connect: they do not make it dirty. Keep the client
        // settings that a pool restores at each checkin.
        c.session_dirty = false;
        c.base_query_timeout = c.query_timeout;
        c.base_drain = opts.drain_timeout;
        if let Some(OnConnect(hook)) = &opts.on_connect {
            // The socket is still guarded: every refusal below closes it.
            let mut r = hook(&mut c);
            if r.is_ok() && c.in_tx {
                let _ = c.rollback();
                r = Err(Error::new("[25001] on_connect left a transaction open; the connection is closed \
                                    (commit or roll back in the function)"));
            }
            if let Err(e) = r {
                c.close_stream();
                return Err(e);
            }
            // The function ran on every new connection: its statements are
            // the base session, not a change by the borrower.
            c.session_dirty = false;
            c.base_query_timeout = c.query_timeout;
        }
        c.status_message = None;   // the caller starts with no tag: bootstrap tags are not theirs
        guard.0 = None;   // connected: the connection owns the socket now
        Ok(c)
    }

    /// (#980) Run the `SET` statements of the session settings in
    /// `rule_order`, and take the client setting `query_timeout`. A failed
    /// statement is never skipped: the driver closes the connection and
    /// the error names the setting, the server text and the source.
    fn apply_session_settings(&mut self, settings: &[session::Resolved]) -> Result<()> {
        // The timeout limits the statements of the caller; it is taken
        // after the SET statements, so they run as the bootstrap does.
        let mut timeout = None;
        for s in settings {
            match &s.sql {
                Some(sql) => {
                    // (#488) A site row that sets DateStyle would break the
                    // date decoding: the same guard as query().
                    let r = refuse_set_datestyle(sql).and_then(|_| self.run(sql));
                    if let Err(e) = r {
                        self.close_stream();
                        return Err(Error::with_sqlstate(format!(
                            "session setting '{}' failed: {} (from {}); the connection is closed",
                            s.name, e.message(), s.source), e.sqlstate()));
                    }
                    log_applied_setting(s);
                }
                None if s.name == "query_timeout" => {
                    let secs: u64 = s.value.parse().map_err(|_| Error::new(format!(
                        "session setting 'query_timeout': {:?} is not a number of seconds (from {})", s.value, s.source)))?;
                    timeout = Some(std::time::Duration::from_secs(secs));
                    log_applied_setting(s);
                }
                None => return Err(Error::new(format!(
                    "session setting '{}': apply=client is not implemented by this driver (from {})", s.name, s.source))),
            }
        }
        if timeout.is_some() { self.set_query_timeout(timeout); }
        Ok(())
    }

    /// Placeholder that the `tls` feature replaces; without it, refuse
    /// honestly rather than silently continue unencrypted.
    #[cfg(not(feature = "tls"))]
    fn upgrade_tls(&mut self, _host: &str, _verify: &str, _root: Option<&str>, _require_fs: bool) -> Result<()> {
        Err(Error::new("server requires TLS: rebuild with the 'tls' feature (OpenSSL)"))
    }

    #[cfg(feature = "tls")]
    fn upgrade_tls(&mut self, host: &str, verify: &str, root: Option<&str>, require_fs: bool) -> Result<()> {
        // Swap a dummy in so we can move the TcpStream box into the TLS
        // session (which must keep it alive — dropping it would close the
        // socket OpenSSL is now driving via the raw fd).
        struct Closed;
        impl std::io::Read for Closed {
            fn read(&mut self, _b: &mut [u8]) -> std::io::Result<usize> {
                Err(std::io::Error::new(std::io::ErrorKind::NotConnected, "upgrading"))
            }
        }
        impl std::io::Write for Closed {
            fn write(&mut self, _b: &[u8]) -> std::io::Result<usize> {
                Err(std::io::Error::new(std::io::ErrorKind::NotConnected, "upgrading"))
            }
            fn flush(&mut self) -> std::io::Result<()> { Ok(()) }
        }
        let plain: Box<dyn Stream> = std::mem::replace(&mut self.s, Box::new(Closed));
        let mode = crate::tls::SslVerify::parse(verify)?;
        let tls = crate::tls::SslStream::connect_verified(
            self.fd, host, Box::new(BoxKeeper(plain)), &mode, root, require_fs)?;
        self.tls_info = Some(tls.info.clone());
        self.tls_pending = Some(tls.pending_probe());
        self.s = Box::new(tls);
        Ok(())
    }

    // ---- query channel -----------------------------------------------------

    /// Run a SQL statement. Returns `Some(Rows)` for row-returning statements,
    /// `None` for DDL/DML (check [`Connection::last_update_count`]).
    ///
    /// (#158) `query` returns ONE result set. When the SQL text gives two or
    /// more (for example `SELECT 1; SELECT 2`), it returns an error and the
    /// connection stays usable: use [`Connection::query_all`] for such SQL.
    /// Statements without rows may come with it (`INSERT ...; SELECT ...`).
    pub fn query(&mut self, sql: &str) -> Result<Option<Rows>> {
        refuse_set_datestyle(sql)?;
        let results = self.run(sql)?;
        let sets = results.iter().filter(|r| r.rows.is_some()).count();
        if sets > 1 {
            // The count is known only after the server ran the SQL (a
            // client-side count of statements is not reliable: comments,
            // literals, procedure bodies). So the statements DID run: say so,
            // and keep every result for take_partial_results().
            self.results = results;
            return Err(Error::new(format!(
                "query: the SQL returned {sets} result sets and query() returns one; all its \
                 statements were executed (their changes took effect as usual). Read every \
                 result with take_partial_results(), and use query_all() for such SQL")));
        }
        Ok(results.into_iter().find_map(|r| r.rows))
    }

    /// (#158) Run SQL text that can hold more than one statement and return
    /// the result of EVERY statement, in order: each result set and each
    /// update count. [`Connection::last_update_count`] holds the total of the
    /// INSERT, UPDATE and DELETE statements (#635), or the count of the last
    /// statement when the text has none.
    ///
    /// The server stops at the first statement that fails and runs none
    /// after it. Then this returns the error, and
    /// [`Connection::take_partial_results`] gives the results of the
    /// statements before it.
    ///
    /// Measured on NPS 7.2 and 11.2: outside a transaction, each statement
    /// commits on its own, so the statements before the failed one STAY
    /// committed (`INSERT ...; SELECT 1/0` keeps the row). Inside a
    /// transaction (see [`Connection::transaction_failed`]), the failure
    /// aborts it, and their changes are lost at the rollback.
    pub fn query_all(&mut self, sql: &str) -> Result<Vec<StatementResult>> {
        refuse_set_datestyle(sql)?;
        self.run(sql)
    }

    /// (#816) Run a query and read its rows from the socket one at a time,
    /// as the caller iterates. Memory stays flat for any count of rows:
    /// the driver keeps no row after it gave it to the caller. Use
    /// [`Connection::query`] to get the whole result at once.
    ///
    /// The returned [`QueryIter`] borrows the connection mutably, so the
    /// compiler refuses a second statement on the connection while the
    /// iterator lives. The column list is known before the first row:
    /// [`QueryIter::columns`]. A server error ends the iteration with an
    /// `Err` item; then the iterator gives `None`.
    ///
    /// A drop before the last row reads the rest of the answer and drops it.
    /// The driver never closes the socket in the middle of an answer: on
    /// NPS 7.2 that restarts the system (#188). To stop a long answer fast,
    /// cancel it with [`QueryIter::cancel_handle`] before the drop. Use
    /// [`QueryIter::finish`] to see the outcome of the rest of the answer.
    ///
    /// The iterator streams ONE result set. When the SQL text gives two or
    /// more, the last item is an error after the rows of the first set, as
    /// with `query`; all statements ran. (#822) The query timeout
    /// ([`Connection::set_query_timeout`]) counts only the time that the
    /// driver waits for the server. The clock stops while the caller holds
    /// a row, so a slow consumer of a finished answer gets every row.
    ///
    /// ```no_run
    /// # use smartwire_rs::{Connection, ConnectOpts};
    /// # let mut conn = Connection::connect(&ConnectOpts::new("h", "d", "u", "p")).unwrap();
    /// let mut rows = conn.query_iter("SELECT id FROM big_table").unwrap();
    /// for row in rows.by_ref().take(10) {
    ///     println!("{:?}", row.unwrap()[0]);
    /// }
    /// rows.finish().unwrap(); // or drop(rows): both read the rest
    /// ```
    ///
    /// A second statement while the iterator lives does not compile:
    ///
    /// ```compile_fail,E0499
    /// # use smartwire_rs::{Connection, ConnectOpts};
    /// # let mut conn = Connection::connect(&ConnectOpts::new("h", "d", "u", "p")).unwrap();
    /// let mut rows = conn.query_iter("SELECT 1").unwrap();
    /// conn.query("SELECT 2").unwrap();
    /// rows.next();
    /// ```
    pub fn query_iter(&mut self, sql: &str) -> Result<QueryIter<'_>> {
        refuse_set_datestyle(sql)?;
        let call = self.run_begin(sql)?;
        let sql_owned = sql.to_string();
        let st = match self.precheck(sql) {
            Ok(()) => {
                self.reached_ready = false;
                self.send_query(sql, true)
            }
            Err(e) => {
                // Nothing was sent: end the call without a stream check.
                // run_end() decides the outcome; an Ok gives an ended iterator.
                return self.run_end(call, sql, Err(e)).map(|_| QueryIter {
                    conn: self, sql: sql_owned, call: None, st: None, columns: Vec::new(), done: true });
            }
        };
        let mut it = QueryIter { conn: self, sql: sql_owned, call: Some(call), st: None,
                                 columns: Vec::new(), done: false };
        // (#816 review) complete() can turn a lost link into Ok: a single
        // COMMIT whose tag arrived did commit (#247). Never unwrap its
        // result: Ok gives an ended iterator, Err goes to the caller.
        match st {
            Ok(st) => it.st = Some(st),
            Err(e) => { it.complete(Err(e))?; return Ok(it); }
        }
        // Read up to the column list (or the end of an answer with no rows).
        loop {
            let Some(st) = it.st.as_mut() else { return Ok(it); };
            match it.conn.read_step(st) {
                Ok(Step::Header) => {
                    it.columns = st.rows.as_ref().map(|r| r.columns.clone()).unwrap_or_default();
                    // (#822) The caller holds control until the first next().
                    if let Some(t) = &it.conn.timer { t.borrow_mut().pause(); }
                    return Ok(it);
                }
                Ok(Step::More) | Ok(Step::Row(_)) => {}
                Ok(Step::Done) => { it.complete(Ok(()))?; return Ok(it); }
                Err(e) => { it.complete(Err(e))?; return Ok(it); }
            }
        }
    }

    /// (#158) After [`Connection::query_all`] (or `query`) failed: the
    /// results of the statements that completed before the failure, or every
    /// result when `query` refused SQL with more than one result set. Empty
    /// after a call that succeeded. Each call takes the results out. When
    /// [`Connection::transaction_failed`] is true, these statements ran in a
    /// failed transaction and their changes will not be committed.
    pub fn take_partial_results(&mut self) -> Vec<StatementResult> {
        std::mem::take(&mut self.results)
    }

    // ---- transactions (#158) ------------------------------------------------
    //
    // Measured on NPS 7.2 and 11.2: after an error inside a transaction the
    // server answers every later statement with the tag *ABORT STATE* and
    // no error, and answers COMMIT with "COMMIT" but rolls back. Its
    // ReadyForQuery has no transaction-status byte. So the driver keeps the
    // state itself, from the command tags, for the API below AND for
    // BEGIN/COMMIT/ROLLBACK in SQL text.

    /// Open a transaction (sends BEGIN). Errors: `25001` when one is
    /// already open, `25P02` when the open one failed (roll it back first).
    pub fn begin(&mut self) -> Result<()> {
        self.notices.clear();   // per call, also when refused
        if self.tx_failed { return Err(Error::new(TX_ABORTED)); }
        if self.in_tx {
            return Err(Error::new("[25001] begin: a transaction is already open; nothing was sent"));
        }
        self.run("BEGIN")?;
        if !self.in_tx {
            return Err(Error::new("[25000] begin: the server did not answer BEGIN; no transaction is open"));
        }
        Ok(())
    }

    /// Commit the open transaction. When a statement in it failed, the
    /// driver sends ROLLBACK and returns `40000`: nothing is committed.
    /// Without an open transaction it returns `25000` and sends nothing.
    ///
    /// (#247) When the server answers COMMIT with ROLLBACK, the error is
    /// `40000` ("rolled back, not committed"). When the connection is lost
    /// before the answer arrives, the error is `08007` ("commit outcome
    /// unknown"): the COMMIT may have landed, so check the data before you
    /// run the transaction again. When the COMMIT tag arrived before the
    /// loss, the server committed and this returns `Ok`. The same rules
    /// apply to COMMIT and COMMIT WORK sent as SQL text.
    pub fn commit(&mut self) -> Result<()> {
        self.notices.clear();   // per call, also when refused
        // (review of #289) After a lost link, say so: "no transaction is
        // open" (25000) would hide that the connection is gone.
        if self.closed { return Err(Error::new("connection closed")); }
        // (#1070) A late cancel aborted the transaction: 40000 below.
        let _ = self.take_late_error();
        if !self.in_tx {
            return Err(Error::new("[25000] commit: no transaction is open; nothing was sent"));
        }
        if self.tx_failed { return Err(self.roll_back_failed_tx()); }
        match self.run_own("COMMIT") {
            // (#247) The answer says rolled back (40000), or the link was
            // lost (08007, 08006): the state is known or the socket is dead,
            // so no ROLLBACK follows.
            Err(e) if self.closed || e.sqlstate() == Some("40000") => Err(e),
            Err(e) => {
                // The state is unknown: end it, so the next statement starts clean.
                if self.in_tx {
                    if let Err(re) = self.run_own("ROLLBACK") {
                        return Err(Error::new(format!("[40000] COMMIT failed: {e}; the ROLLBACK after it failed too: {re}")));
                    }
                }
                Err(Error::new(format!("[40000] COMMIT failed, the transaction is rolled back: {e}")))
            }
            Ok(_) if self.in_tx => Err(Error::new(
                "[40000] COMMIT did not end the transaction: the server sent no COMMIT tag")),
            Ok(_) => Ok(()),
        }
    }

    /// Roll back the open transaction (sends ROLLBACK). Without an open
    /// transaction this does nothing and sends nothing.
    pub fn rollback(&mut self) -> Result<()> {
        self.notices.clear();   // per call, also when nothing is sent
        if !self.in_tx { return Ok(()); }
        self.run_own("ROLLBACK")?;
        if self.in_tx {
            return Err(Error::new("[25000] ROLLBACK did not end the transaction: the server sent no ROLLBACK tag"));
        }
        Ok(())
    }

    /// True while a transaction is open on the server (from the API or from
    /// BEGIN in SQL text).
    pub fn in_transaction(&self) -> bool { self.in_tx }

    /// True when a statement failed inside the open transaction. Every
    /// statement except ROLLBACK then fails with `25P02` and is not sent.
    pub fn transaction_failed(&self) -> bool { self.tx_failed }

    /// Open a transaction and return a guard. Run statements through the
    /// guard (it dereferences to the connection), then call
    /// [`Transaction::commit`]. A guard dropped without commit or rollback
    /// rolls back.
    ///
    /// Refused: a nested call (`25001`), a call while the open transaction
    /// failed (`25P02`), and SQL text that ends the transaction (COMMIT,
    /// ROLLBACK, END, ABORT) while the guard lives. Such SQL would end the
    /// transaction under the guard, and the statements that follow would
    /// run in autocommit with no sign. Use [`Transaction::commit`] and
    /// [`Transaction::rollback`]. A COMMIT of a failed transaction rolls
    /// back and returns `40000`; the guard never reports it as success.
    pub fn transaction(&mut self) -> Result<Transaction<'_>> {
        self.begin()?;
        self.tx_guard = true;
        Ok(Transaction { conn: self, done: false })
    }

    /// (TRANSACTION GUARD RULE, review of go #1113 round 2) Run a COMMIT or
    /// ROLLBACK of the driver itself: the API commit() and rollback(), the
    /// end of a transaction() block, the ROLLBACK after a cancel or a
    /// timeout, and the ROLLBACK of a failed transaction. The text guard of
    /// transaction() is for the SQL of the caller only. Without this, a
    /// rollback() inside the block was refused, and a commit() of a failed
    /// transaction could not send its ROLLBACK.
    fn run_own(&mut self, sql: &str) -> Result<Vec<StatementResult>> {
        let guard = std::mem::replace(&mut self.tx_guard, false);
        let r = self.run(sql);
        self.tx_guard = guard;
        r
    }

    /// (#158) Run `sql` and follow the transaction state from its tags.
    fn run(&mut self, sql: &str) -> Result<Vec<StatementResult>> {
        let call = self.run_begin(sql)?;
        let result = self.run_untracked(sql);
        self.run_end(call, sql, result)
    }

    /// The start of one call: the transaction refusals, then the cancel
    /// and timeout state. (#816) Split from `run` so that a row iterator
    /// can hold the call open while the caller reads the rows.
    fn run_begin(&mut self, sql: &str) -> Result<RunCall> {
        // (#158) Notices belong to one call: clear them before any refusal,
        // or a refused call shows the notices of the call before it.
        self.notices.clear();
        // A transaction() guard owns the transaction: SQL that ends it is
        // refused before anything is sent.
        if self.tx_guard && crate::pool::ends_transaction(sql) {
            return Err(Error::new("[25000] COMMIT, ROLLBACK, END and ABORT are refused inside \
                transaction(): use Transaction::commit or Transaction::rollback; nothing was sent"));
        }
        // (#1014) Mark before the send: a statement that fails half-way can
        // still have changed the session. A false mark costs one reconnect.
        if !self.session_dirty && crate::pool::changes_session(sql) { self.session_dirty = true; }
        // (#1070, 9.10.1) A late 'E' of the last call's cancel that waits on
        // the socket is read first, never as the answer of this statement.
        if let Some(e) = self.take_late_error() {
            if !first_keyword_is(sql, "ROLLBACK") {
                self.results.clear();
                return Err(e);
            }
        }
        if self.tx_failed && !self.closed && !first_keyword_is(sql, "ROLLBACK") {
            self.results.clear();
            if first_keyword_is(sql, "COMMIT") {
                return Err(self.roll_back_failed_tx());
            }
            // Do not send it: the server would ignore it and answer with
            // no error, so any answer would read as success.
            return Err(Error::new(TX_ABORTED));
        }
        self.server_error = false;
        self.last_tx_tag = None;
        self.saw_abort_state = false;
        // (#247) Only a link lost IN this call makes a COMMIT outcome unknown.
        // On a connection closed before, nothing is sent.
        let was_closed = self.closed;
        // (#980, contract 9.6.1) A query timeout that the driver cannot
        // enforce is an error before the statement is sent, never a
        // statement that runs without its limit.
        if self.query_timeout.is_some() && self.cancel_target.is_none() && !self.closed {
            self.results.clear();
            return Err(Error::new("query_timeout is set but the server sent no cancel key, so the driver \
                                   cannot enforce it"));
        }
        // (#188) A CancelHandle sends only while this call runs.
        let call = self.run_state.begin();
        // A local handle: a close inside the call drops self.timer.
        let timer = self.timer.clone();
        if let Some(t) = &timer { t.borrow_mut().start(self.query_timeout); }
        Ok(RunCall { was_closed, call, timer })
    }

    /// The end of one call: cancel and timeout outcome, transaction state.
    fn run_end(&mut self, rc: RunCall, sql: &str, mut result: Result<Vec<StatementResult>>)
        -> Result<Vec<StatementResult>> {
        let RunCall { was_closed, call, timer } = rc;
        let (timed_out, cancel_sent, cancel_error) = match &timer {
            Some(t) => t.borrow_mut().finish(),
            None => (false, false, None),
        };
        // end() waits for a cancel in flight, so it cannot hit the next call.
        let (handle_hit, watch_timeout) = self.run_state.end(call);
        // (#1070) The watch sent the held timeout cancel (the reader had
        // stopped): the call still timed out.
        let timed_out = timed_out || watch_timeout;
        let cancel_sent = cancel_sent || watch_timeout;
        // Only a cancel request that was really sent counts.
        let cancelled = cancel_sent || handle_hit;
        // (#234) What the cancel did, for the error text. The transaction
        // state follows below, once the tags are read.
        let cancel_head = if timed_out {
            let how = match &cancel_error {
                Some(c) => format!("the cancel request failed ({c})"),
                None => "the driver cancelled the query".to_string(),
            };
            Some(format!("[57014] query timeout after {:?}: {how}", self.query_timeout.unwrap_or_default()))
        } else if cancelled && self.server_error {
            Some("[57014] the query was cancelled by a cancel request".to_string())
        } else { None };
        if self.closed && timed_out {
            if let (Err(e), Some(head)) = (&result, &cancel_head) {
                result = Err(Error::new(format!(
                    "{head}; the answer did not end in time, so the driver closed the connection. Server: {}", e.message())));
            }
        }
        // A closed connection has no transaction: the server rolls it back,
        // and close_stream() cleared the state.
        if self.closed {
            // (#247) Except a COMMIT: the link was lost in its round trip.
            // A COMMIT answer that said "rolled back" earlier in this call
            // is known, whatever the first statement is (review of #289).
            if !was_closed && (first_keyword_is(sql, "COMMIT") || self.commit_answer.is_some()) {
                if let Err(e) = result { return self.commit_after_lost_link(sql, e); }
            }
            return result;
        }
        // The tags first: "BEGIN; <bad>" opens a transaction before the
        // error, "COMMIT; <bad>" ends it before the error.
        let began_here = self.last_tx_tag == Some("BEGIN");
        match self.last_tx_tag.take() {
            Some("BEGIN") => { self.in_tx = true; self.tx_failed = false; }
            Some(_) => { self.in_tx = false; self.tx_failed = false; }
            None => {}
        }
        // Only a SERVER error aborts the transaction. A client-side refusal
        // (empty SQL) sent nothing, and a refused external-table path with no
        // server error left the server statement successful.
        if self.server_error && self.in_tx { self.tx_failed = true; }
        // (#1070, 9.10.1) This call read the late 'E' of an earlier cancel
        // first: the transaction was aborted before this statement. A COMMIT
        // then rolled back, whatever its tag says.
        if std::mem::take(&mut self.late_hit) {
            if first_keyword_is(sql, "COMMIT") {
                self.in_tx = false;
                self.tx_failed = false;
                self.results.clear();
                return Err(Error::new("[40000] the transaction was rolled back, not committed: a late cancel \
                                       request aborted it before the COMMIT"));
            }
            // Any other statement ran in the aborted transaction. An answer
            // with no error must not read as success.
            if result.is_ok() && self.in_tx && !first_keyword_is(sql, "ROLLBACK") {
                self.tx_failed = true;
                self.results.clear();
                return Err(Error::new("[57014] a cancel request of the last call reached the server after its \
                    complete answer and aborted the open transaction before this statement; roll it back"));
            }
        }
        // (#1070, 9.10.1) A cancel went out but the statement ended without
        // a server error: the cancel crossed the complete answer. In a
        // transaction NPS then aborts it and sends a late 'E' and 'Z'. Wait
        // 0.5 s for them; if they do not come, the next call reads them.
        if cancelled && result.is_ok() && self.in_tx && !self.closed {
            let ready = timer.as_ref().is_some_and(|t| t.borrow().input_ready(cancel::LATE_WAIT));
            if !ready {
                self.late_cancel = true;
            } else {
                if let Err(e) = self.absorb_late_error() { return Err(e); }
                self.results.clear();
                let head = if timed_out {
                    format!("[57014] query timeout after {:?}: ", self.query_timeout.unwrap_or_default())
                } else { "[57014] ".to_string() };
                return Err(Error::new(format!("{head}the cancel request reached the server after the complete \
                    answer and aborted the open transaction; roll it back; the connection is usable")));
            }
        }
        // (#1070) The statement failed and a cancel went out: the cancel can
        // have ended the statement (the usual case, nothing more comes), or
        // it crossed the complete answer of a statement that failed for
        // another reason. Then a late 'E' can still come. The driver does
        // not wait for it (0.5 s on every cancelled statement), but the
        // next call reads it first, never as its own answer.
        if cancelled && result.is_err() && self.in_tx && !self.closed { self.late_cancel = true; }
        // (#188) The cancel hit this call after its BEGIN, or hit a COMMIT:
        // a transaction is open that the caller did not keep. Roll it back
        // within the SAME drain deadline: the ROLLBACK, its cancel and its
        // drain all end by it (no new query timeout).
        if cancelled && result.is_err() && self.in_tx && (began_here || first_keyword_is(sql, "COMMIT")) {
            if let Some(t) = &timer {
                let mut t = t.borrow_mut();
                let cap = t.drain_end.unwrap_or_else(|| std::time::Instant::now() + t.drain);
                t.next_cap = Some(cap);
            }
            let rb = self.run_own("ROLLBACK");
            if let Err(e) = result {
                let e = match &cancel_head { Some(h) => format!("{h}. Server detail: {}", e.message()), None => e.message().to_string() };
                return Err(Error::new(match rb {
                    Ok(_) => format!("{e}. The open transaction was rolled back."),
                    Err(re) => format!("{e}. The ROLLBACK of the open transaction failed: {}", re.message()),
                }));
            }
        }
        // (#234) A cancelled statement: say that it was cancelled and what
        // the transaction state is now. The server text is only a detail:
        // NPS 11.2 can answer a cancel with "Current transaction block is
        // aborted. Must issue ROLLBACK" when no transaction is open, and
        // that advice is wrong there.
        if let (Err(e), Some(head)) = (&result, &cancel_head) {
            let state = if !self.in_tx {
                "no transaction is open, so no ROLLBACK is needed"
            } else if self.tx_failed {
                "the open transaction is aborted: roll it back"
            } else {
                "the open transaction is still open"
            };
            result = Err(Error::new(format!("{head}; {state}; the connection is usable. Server detail: {}", e.message())));
        }
        if std::mem::take(&mut self.saw_abort_state) && result.is_ok() {
            if self.in_tx { self.tx_failed = true; }
            self.results.clear();
            return Err(Error::new(format!("[25P02] the server ignored the statement: {}", &TX_ABORTED[8..])));
        }
        result
    }

    /// (#1070, 9.10.1) When a late 'E' of an earlier cancel waits on the
    /// socket now, read it with its 'Z', mark the transaction failed, and
    /// give the error. `None` when nothing waits (or no late 'E' can come).
    fn take_late_error(&mut self) -> Option<Error> {
        if !self.late_cancel { return None; }
        if !self.in_tx || self.closed { self.late_cancel = false; return None; }
        let ready = self.timer.as_ref().is_some_and(|t| t.borrow().input_ready(std::time::Duration::ZERO));
        if !ready { return None; }
        Some(match self.absorb_late_error() {
            Ok(()) => Error::new("[57014] a cancel request of the last call reached the server after its complete \
                                  answer and aborted the open transaction; nothing was sent; roll it back"),
            Err(e) => e,
        })
    }

    /// (#1070) Read the late answer of a cancel: 'E' (and notices) up to its
    /// 'Z'. The open transaction is failed after it. Any other message is a
    /// protocol error, and the connection closes.
    fn absorb_late_error(&mut self) -> Result<()> {
        self.late_cancel = false;
        let r = (|| -> Result<()> {
            loop {
                let t = self.read_byte()?;
                self.read_n(4)?;
                let body = self.read_body()?;
                match t {
                    b'Z' => return Ok(()),
                    b'E' | b'N' => self.push_notice(String::from_utf8_lossy(&body).trim_matches('\0').trim().to_string()),
                    other => return Err(malformed(format!("message 0x{other:02x} after the complete answer"))),
                }
            }
        })();
        match r {
            Ok(()) => { if self.in_tx { self.tx_failed = true; } Ok(()) }
            Err(e) => { self.close_stream(); Err(e) }
        }
    }

    /// (#247) The link was lost while a text that starts with COMMIT ran.
    /// The answer read before the loss decides: a ROLLBACK tag is 40000, a
    /// COMMIT tag means that the server committed, no tag means that nobody
    /// can know (08007). Before, commit() said "rolled back" in every case,
    /// and a caller that trusted it could load the data twice. The socket is
    /// dead, so the driver sends no ROLLBACK.
    fn commit_after_lost_link(&mut self, sql: &str, e: Error) -> Result<Vec<StatementResult>> {
        let head = |r: Option<&StatementResult>| r.and_then(|r| r.tag.split_whitespace().next())
            .map(|t| t.to_ascii_uppercase());
        let starts_with_commit = first_keyword_is(sql, "COMMIT");
        // (#282) A "COMMIT ignored" notice before the loss belongs to the
        // COMMIT when no tag arrived yet and the text starts with COMMIT, or
        // when the text is one bare COMMIT and its tag arrived (the notice
        // came after the tag). A notice of a later statement does not count.
        let ignored = self.commit_ignored.take().filter(|_| starts_with_commit
            && (self.results.is_empty()
                || (is_single_commit(sql) && head(self.results.last()).as_deref() == Some("COMMIT"))));
        if let Some(why) = self.commit_answer.take().or_else(|| ignored.map(|n| commit_ignored_error(&n))) {
            return Err(Error::new(format!("{why}; then the connection was lost: {}", e.message())));
        }
        if !starts_with_commit { return Err(e); }
        let first_tag = head(self.results.first());
        if first_tag.as_deref() == Some("COMMIT") {
            if is_single_commit(sql) { return Ok(std::mem::take(&mut self.results)); }
            return Err(Error::new(format!(
                "[08006] the server committed (its COMMIT tag arrived), then the connection was lost \
                 before the answer ended; the outcome of the statements after the COMMIT is unknown: {}", e.message())));
        }
        Err(Error::new(format!("{COMMIT_UNKNOWN}. Cause: {}", e.message())))
    }

    /// COMMIT of a failed transaction: send ROLLBACK, because the server
    /// would answer COMMIT with "COMMIT" and roll back in silence. The
    /// returned error says that nothing was committed.
    fn roll_back_failed_tx(&mut self) -> Error {
        match self.run_own("ROLLBACK") {
            Ok(_) => Error::new("[40000] the transaction was rolled back, not committed: a statement in it failed"),
            Err(e) => Error::new(format!(
                "[40000] the transaction was not committed (a statement in it failed), and the ROLLBACK failed: {e}")),
        }
    }

    fn run_untracked(&mut self, sql: &str) -> Result<Vec<StatementResult>> {
        self.precheck(sql)?;
        self.reached_ready = false;
        let result = self.query_inner(sql);
        self.finish_answer(result)
    }

    /// The client-side refusals of a call. They send nothing, so the
    /// connection stays as it was.
    fn precheck(&mut self, sql: &str) -> Result<()> {
        self.results.clear();
        if self.closed { return Err(Error::new("connection closed")); } // (#29)
        // (#158) Refuse empty or blank SQL on the client and send nothing.
        // There is nothing to run, and an empty query is almost always a
        // caller defect (an unset variable, a failed template), so it must
        // not read as a successful statement.
        if sql.trim().is_empty() {
            return Err(Error::new("empty SQL: the statement is empty or only blanks; nothing was sent"));
        }
        // (#158) The simple-query message ends the SQL text at the first NUL,
        // so the server would run only the part before it ("\0" alone gives
        // an EmptyQueryResponse). Refuse instead of running a different
        // statement than the caller wrote.
        if sql.contains('\0') {
            return Err(Error::new("SQL contains a NUL byte: the server would ignore the text after it; \
                              nothing was sent"));
        }
        Ok(())
    }

    /// After the answer was read (or failed): take the results, and close
    /// the connection when the stream position is unknown.
    fn finish_answer(&mut self, result: Result<()>) -> Result<Vec<StatementResult>> {
        let result = self.unload_cleanup(result);   // #862
        let result = result.map(|()| std::mem::take(&mut self.results));
        // (#29, #292) The load could not read its client file. The cause is
        // the local reason. The server answered the 12-byte ERROR frame with
        // its own text ("Transaction rolled back by client") and 'Z', so the
        // stream is in step and the connection stays open. When the answer
        // did not reach 'Z' (a lost link, or the guard deadline), the stream
        // position is unknown: close it.
        if let Some(why) = self.ext_load_error.take() {
            let server = match &result {
                Err(e) => format!(" Server: {}", e.message()),
                Ok(_) => String::new(),
            };
            if !self.reached_ready {
                self.close_stream();
                return Err(Error::new(format!("{why}.{server} The server did not finish its answer, \
                                          so the driver closed the connection.")));
            }
            self.results.clear();
            return Err(Error::new(format!("{why}.{server}")));
        }
        // (#65, #158) An error before 'Z' (a malformed message, an unknown
        // message type, 'D' before 'T', a server cancel, an I/O error) leaves
        // the stream position unknown: later queries would read old answers
        // and old tags. Close the connection.
        if result.is_err() && !self.reached_ready {
            self.close_stream();
        }
        result
    }

    /// End the connection on the client: every later call fails with
    /// "connection closed". The server rolls back an open transaction when
    /// the socket closes, so the transaction state is cleared too.
    fn close_stream(&mut self) {
        // (#1070, #188) A cancel that is still held goes out before the
        // socket closes under a running statement: NPS 7.2 restarts when a
        // client closes mid-query, and the cancel ends the query first.
        let held = self.run_state.held_call();
        if held != 0 && !self.closed {
            if let Some(h) = self.cancel_handle() { h.send_held(held); }
        }
        self.closed = true;
        self.s = Box::new(ClosedStream);
        // (#188) The timer holds a clone of the socket: drop it too, or the
        // socket stays open.
        self.timer = None;
        self.in_tx = false;
        self.tx_failed = false;
        self.ext_refused = None;
        self.ext_load_error = None;
        self.ext_parser_abort = false;
        self.decode_error = None;
    }

    /// (#158) The NoticeResponse texts of the last call (`query`,
    /// `query_all`, `execute`, ...), oldest first, for all statements of
    /// its SQL text together. At most [`MAX_NOTICES`] notices and
    /// [`MAX_NOTICE_BYTES`] bytes are kept; the oldest drop first. NPS gives
    /// EXPLAIN plans, SHOW answers, GROOM progress and warnings such as a
    /// nested BEGIN only as notices. A failed call keeps the notices that
    /// came before its error.
    pub fn notices(&self) -> &[String] { &self.notices }

    /// (#134) The negotiated TLS protocol and cipher, and whether the session
    /// is forward secret. `None` when the connection does not use TLS.
    pub fn tls_info(&self) -> Option<&TlsInfo> { self.tls_info.as_ref() }

    /// (#188) Limit the time of every later call; `None` (or zero) removes
    /// the limit. NPS has no statement timeout of its own (measured).
    ///
    /// When the time is up, the driver does NOT close the socket: on NPS 7.2
    /// a socket closed under a running query aborts the backend and restarts
    /// the system. It sends a cancel request on a new socket and waits up to
    /// 5 s for the server to confirm it, then reads the answer of the query
    /// to its end within ONE 10 s deadline. The call then fails with
    /// SQLSTATE `57014`, and the connection stays usable. Only when that
    /// drain does not end in time does the driver close the connection.
    /// If the cancel lands after a BEGIN of the same call, or on a COMMIT,
    /// the driver rolls the open transaction back. The ROLLBACK must end by
    /// the same drain deadline, so the worst case is the timeout + 5 s for
    /// the cancel + 10 s.
    /// A query that ended on its own just as the time ran out returns its
    /// normal result.
    pub fn set_query_timeout(&mut self, timeout: Option<std::time::Duration>) {
        self.query_timeout = timeout.filter(|t| !t.is_zero());
    }

    /// (#816) Set the no-data limit of the drain after an early end of a
    /// stream; see [`ConnectOpts::drain_timeout`]. Zero is refused.
    pub fn set_drain_timeout(&mut self, d: std::time::Duration) -> Result<()> {
        if d.is_zero() {
            return Err(Error::new("drain_timeout must be greater than 0 (default 60 s)"));
        }
        if let Some(t) = &self.timer { t.borrow_mut().drain_idle = d; }
        Ok(())
    }

    /// (#816) The no-data limit of the drain after an early end of a stream.
    pub fn drain_timeout(&self) -> std::time::Duration {
        self.timer.as_ref().map_or(crate::cancel::DEFAULT_DRAIN_TIMEOUT, |t| t.borrow().drain_idle)
    }

    /// (#1014) True when the connection is closed: the server ended it,
    /// the link was lost, or the driver closed it after an error. Every
    /// later call fails with "connection closed".
    pub fn is_closed(&self) -> bool { self.closed }

    /// (#1014) True when a statement since the connect can have changed
    /// the session (SET, ALTER SESSION, CALL, EXEC, CREATE TEMP, SELECT
    /// ... INTO TEMP, an unknown statement; see
    /// [`crate::pool::changes_session`]), or after
    /// [`Connection::mark_session_dirty`]. A pool discards such a
    /// connection at checkin and never gives it to another borrower.
    pub fn session_changed(&self) -> bool { self.session_dirty }

    /// (#1014) Mark the session as changed, so that a pool discards this
    /// connection at checkin. The driver sees a change only in the first
    /// keyword of each statement. Call this after a statement that changes
    /// the session in a way the driver cannot see, for example a procedure
    /// called in a SELECT (`SELECT my_proc()`) that runs SET or CREATE TEMP
    /// TABLE. Without a pool it has no effect.
    pub fn mark_session_dirty(&mut self) { self.session_dirty = true; }

    /// (#1014) The pool checkin. `Ok` when the next borrower can get this
    /// connection as a fresh connect gives it; `Err` with the reason when
    /// the pool must discard it. The steps, in this order:
    ///
    /// 1. A closed connection is discarded.
    /// 2. A changed session ([`Connection::session_changed`]) is discarded.
    /// 3. The query timeout and the drain limit go back to the values of
    ///    the connect; the notices and the partial results are cleared.
    /// 4. An open or failed transaction is rolled back. The ROLLBACK must
    ///    end within the drain deadline (10 s, a cancel included). When it
    ///    fails, the driver closes the connection, so the server rolls
    ///    back, and the connection is discarded.
    /// 5. The socket must be idle: no EOF and no unexpected byte from the
    ///    server. This never blocks.
    ///
    /// A discarded connection closes when the pool drops it. No statement
    /// runs then, so the close is safe on NPS 7.2.
    pub fn recycle(&mut self) -> Result<()> {
        if self.closed { return Err(Error::new("the connection is closed")); }
        if self.session_dirty {
            return Err(Error::new("a statement changed the session (SET, ALTER SESSION, CALL, CREATE TEMP, \
                                   or mark_session_dirty), so the session is not reused"));
        }
        // The timeout of the borrower must not apply to the ROLLBACK below,
        // and must not reach the next borrower.
        self.query_timeout = self.base_query_timeout;
        if let Some(t) = &self.timer { t.borrow_mut().drain_idle = self.base_drain; }
        self.notices.clear();
        self.results.clear();
        self.last_update_count = -1;
        if self.in_tx {
            if let Some(t) = &self.timer { t.borrow_mut().cap_next_call(); }
            if let Err(e) = self.run_own("ROLLBACK") {
                self.close_stream();
                return Err(Error::new(format!("the ROLLBACK of the open transaction failed, so the driver closed \
                                               the connection: {}", e.message())));
            }
            if self.in_tx {
                self.close_stream();
                return Err(Error::new("the ROLLBACK did not end the transaction, so the driver closed the connection"));
            }
        }
        self.idle_check()
    }

    /// (#1014) Close an idle connection that a pool discards. The caller
    /// runs no statement (it holds `&mut self`), so the close is safe on
    /// NPS 7.2. Every later call fails with "connection closed".
    #[cfg(feature = "tokio")]
    pub(crate) fn close_for_pool(&mut self) { self.close_stream(); }

    /// (#1014) The health check of a pool checkout: the connection is
    /// open, its socket is idle, and one `SELECT 1` round trip works.
    pub fn ping(&mut self) -> Result<()> {
        if self.closed { return Err(Error::new("the connection is closed")); }
        self.idle_check()?;
        match self.query("SELECT 1")? {
            Some(r) if r.rows.len() == 1 => Ok(()),
            _ => Err(Error::new("the health check SELECT 1 gave no row")),
        }
    }

    /// (#1014) Step 5 of `recycle`: an idle session has nothing to read.
    /// EOF or a byte means that the server ended the session (or sent an
    /// error while idle): the driver closes its side.
    fn idle_check(&mut self) -> Result<()> {
        let r = self.timer.as_ref().and_then(|t| t.borrow().idle_ok());
        match r {
            Some(Ok(true)) | None => Ok(()),
            Some(Ok(false)) => {
                self.close_stream();
                Err(Error::new("the server ended the session or sent data while it was idle; \
                                the driver closed the connection"))
            }
            Some(Err(e)) => {
                self.close_stream();
                Err(Error::new(format!("the idle check of the socket failed: {e}; the driver closed the connection")))
            }
        }
    }

    /// (#188) The query timeout; see [`Connection::set_query_timeout`].
    pub fn query_timeout(&self) -> Option<std::time::Duration> { self.query_timeout }

    /// (#947) The canonical name of the CHAR and VARCHAR decoder: "latin9",
    /// "latin1" or "utf8"; see [`ConnectOpts::char_varchar_encoding`].
    pub fn char_varchar_encoding(&self) -> &'static str { self.char_enc.name() }

    /// (#1063) The canonical name of the decoder of JSON, JSONB and
    /// JSONPATH values: "auto", "utf8" or "latin9"; see
    /// [`ConnectOpts::json_encoding`].
    pub fn json_encoding(&self) -> &'static str { self.json_enc.name() }

    /// (#188) A handle that cancels the running query from another thread;
    /// see [`CancelHandle`]. `None` when the server sent no BackendKeyData.
    pub fn cancel_handle(&self) -> Option<CancelHandle> {
        self.cancel_target.map(|target| CancelHandle { target, run: self.run_state.clone() })
    }

    /// (#188) Put the deadline stream around the query stream.
    pub(crate) fn install_timer(&mut self, ctl: Option<Box<dyn cancel::SockCtl>>) {
        let mut ts = cancel::TimerState::new(self.cancel_target, ctl);
        ts.run = Some(self.run_state.clone());
        let st = cancel::SharedTimer::new(ts);
        let inner = std::mem::replace(&mut self.s, Box::new(ClosedStream));
        let rb = ReadBuf::new(cancel::Timed { inner: Box::new(inner), st: st.clone() });
        // The probe counts the TLS layer and the read buffer: bytes in
        // either are input that poll(2) on the socket cannot see.
        let held = rb.held();
        let tls = self.tls_pending.take();
        st.borrow_mut().pending = Some(Box::new(move || {
            held.load(std::sync::atomic::Ordering::Acquire) + tls.as_ref().map_or(0, |p| p())
        }));
        self.s = Box::new(rb);
        self.timer = Some(st);
    }

    /// Keep a notice within the count and byte caps, dropping the oldest.
    fn push_notice(&mut self, mut text: String) {
        if text.len() > MAX_NOTICE_BYTES {
            let mut cut = MAX_NOTICE_BYTES;
            while !text.is_char_boundary(cut) { cut -= 1; }
            text.truncate(cut);
        }
        self.notices.push(text);
        let mut total: usize = self.notices.iter().map(String::len).sum();
        while self.notices.len() > MAX_NOTICES || total > MAX_NOTICE_BYTES {
            total -= self.notices.remove(0).len();
        }
    }

    /// Send `sql` and read every answer up to 'Z' into `self.results`.
    fn query_inner(&mut self, sql: &str) -> Result<()> {
        let mut st = self.send_query(sql, false)?;
        loop {
            if let Step::Done = self.read_step(&mut st)? { return Ok(()); }
        }
    }

    /// Send the simple-query message and set up the state of its answer.
    fn send_query(&mut self, sql: &str, stream: bool) -> Result<ReadState> {
        self.unl_created = None;   // (#862) a new call: no file of an older call
        // ['P'][0xFFFFFFFF marker][sql][NUL] — the simple-query message.
        let mut msg = Vec::with_capacity(sql.len() + 6);
        msg.push(b'P');
        msg.extend_from_slice(&[0xFF, 0xFF, 0xFF, 0xFF]);
        msg.extend_from_slice(sql.as_bytes());
        msg.push(0);
        self.s.write_all(&msg)?;
        self.s.flush()?;
        self.last_update_count = -1;
        self.status_message = None;   // never the tag of an earlier statement
        self.dbos = None; // descriptor is per-statement
        self.commit_answer = None;
        self.commit_ignored = None;
        Ok(ReadState {
            rows: None,
            // (#635) Owner rule: one call gives ONE row count, the total of its
            // INSERT, UPDATE and DELETE statements. Before, it was the count of
            // the last statement, so "insert ...; update ...; select 1" gave
            // -1 and execute() gave 0. None = the text has no such statement:
            // then the count of the last statement stays.
            dml_total: None,
            unload_file: None,
            // (#247) The first command tag answers a text that starts with
            // COMMIT. A ROLLBACK tag there means that the server rolled back.
            answers_commit: first_keyword_is(sql, "COMMIT"),
            // The last command tag of this call was COMMIT (for the check at 'Z').
            last_tag_commit: false,
            stream, discard: false, sets: 0,
        })
    }

    /// (#816) Read ONE message of the answer and act on it. In stream mode
    /// a row of the first result set is returned to the caller and not kept;
    /// `discard` drops the rows (the drain after an early drop).
    fn read_step(&mut self, st: &mut ReadState) -> Result<Step> {
        {
            let r = self.read_byte()?;
            self.read_n(4)?; // 4-byte marker follows every control byte
            match r {
                b'Z' => { // ReadyForQuery: length (always 0) + empty body
                    self.read_body()?;
                    self.reached_ready = true;
                    // (#1070) A late 'E' can only be the first message after
                    // the crossed cancel. This answer is complete without it.
                    self.late_cancel = false;
                    // (#1014) The answer is complete: a cancel from now on
                    // would hit an idle session (#1025 class). Stop new ones.
                    self.run_state.answer_complete();
                    if let Some(t) = st.dml_total { self.last_update_count = t; }
                    // Rows with no 'C' tag still belong to the caller.
                    if let Some(rs) = st.rows.take() {
                        self.results.push(StatementResult { rows: Some(rs), tag: String::new(), update_count: -1 });
                    }
                    // (#282, review of #289) A "COMMIT ignored" notice that
                    // came AFTER the last tag, when that tag was COMMIT: the
                    // check works in either order.
                    if let Some(n) = self.commit_ignored.take() {
                        if st.last_tag_commit && self.commit_answer.is_none() {
                            self.commit_answer = Some(commit_ignored_error(&n));
                        }
                    }
                    // GH #5: the server is ready again, so the connection is
                    // back in sync, and a recorded refusal can now be
                    // surfaced. (#247) So can a rolled-back COMMIT; when both
                    // happened, the error reports both, the COMMIT first.
                    // An 'x' with no 'E' after it: the load did not finish,
                    // and no tag may read as its success.
                    let refused = self.ext_refused.take().or_else(|| std::mem::take(&mut self.ext_parser_abort)
                        .then(|| "external table: the server aborted the load (parser abort) and sent no error; the outcome of \
                                  the statement is unknown".to_string()));
                    let other = match (self.commit_answer.take(), refused) {
                        (Some(c), Some(r)) => Some(format!(
                            "{c}; the client also refused an external-table path: {r}")),
                        (Some(c), None) => Some(c),
                        (None, Some(r)) => Some(r),
                        (None, None) => None,
                    };
                    // (#947) A value that could not be decoded fails the
                    // call now that the connection is in step again. The
                    // incomplete result set and the later ones are not kept,
                    // so take_partial_results() never gives missing rows.
                    let decode = self.decode_error.take().map(|(why, keep)| {
                        self.results.truncate(keep);
                        why
                    });
                    return match (other, decode) {
                        (Some(o), Some(d)) => Err(Error::new(format!("{o}; also: {d}"))),
                        (Some(o), None) => Err(Error::new(o)),
                        (None, Some(d)) => Err(Error::new(d)),
                        (None, None) => Ok(Step::Done),
                    };
                }
                // EmptyQueryResponse, for SQL that is empty for the server.
                // Measured on NPS 7.2 and 11.2: the marker, an int32 length
                // (1) and a body (one NUL), then 'Z'. (#158) Read the body,
                // and do NOT return here: returning left the 'Z' in the
                // stream, so every later query read the answer of the query
                // before it.
                b'I' => {
                    self.read_body()?;
                    // (#293) A new statement began without a 'C' tag, so the
                    // COMMIT tag no longer owns a later notice.
                    st.last_tag_commit = false;
                }
                b'T' => { // row descriptor: i16 count, per col name/oid/len/mod/fmt
                    let body = self.read_body()?;
                    // (#293) A statement that returns rows starts here. A
                    // "commit ignored" text after this point is its own
                    // notice, not the answer of an earlier COMMIT.
                    st.last_tag_commit = false;
                    let mut p = Cursor::new(&body);
                    let n = p.i16()?;
                    if n < 0 { return Err(malformed(format!("negative column count {n}"))); }
                    let n = n as usize;
                    let mut cols = Vec::with_capacity(n.min(body.len()));
                    for _ in 0..n {
                        let name = p.cstr()?;
                        let oid = p.i32()?;
                        p.i16()?; p.i32()?; p.u8()?; // typlen, atttypmod, format
                        cols.push(Column { name, oid });
                    }
                    // (#158) Each 'T' starts the result set of a new
                    // statement. Overwriting `rows` dropped the earlier sets
                    // of multi-statement SQL in silence.
                    if let Some(rs) = st.rows.take() {
                        self.results.push(StatementResult { rows: Some(rs), tag: String::new(), update_count: -1 });
                    }
                    st.rows = Some(Rows { columns: cols, rows: Vec::new() });
                    // (#816) Stream mode: the first 'T' gives the caller the
                    // column list before the first row.
                    st.sets += 1;
                    if st.stream && st.sets == 1 && !st.discard { return Ok(Step::Header); }
                }
                b'D' => { // PG-style data row: null bitmap (MSB first) + len-prefixed values
                    let body = self.read_body()?;
                    let rs = st.rows.as_mut().ok_or_else(|| Error::new("'D' before 'T'"))?;
                    let n = rs.columns.len();
                    let bm_bytes = (n + 7) / 8;
                    let mut p = Cursor::new(&body);
                    let bm = p.take(bm_bytes)?;
                    let mut row = Vec::with_capacity(n);
                    let mut bad = None;
                    for i in 0..n {
                        let present = (bm[i / 8] >> (7 - (i % 8))) & 1 != 0;
                        if !present { row.push(None); continue; }
                        let incl_len = p.i32()?; // includes its own 4 bytes
                        let vlen = (incl_len as i64).checked_sub(4).filter(|v| *v >= 0)
                            .ok_or_else(|| malformed(format!("'D' value length {incl_len} below 4")))?;
                        let v = p.take(vlen as usize)?;
                        // On our UTF-8 session every 'D'-format text value is
                        // UTF-8. (#964) Strict: the lossy decode gave U+FFFD in
                        // silence. Read the rest of the row, so that a
                        // malformed message still fails at once.
                        // (#1063, contract 9.11) A JSON, JSONB or JSONPATH
                        // value has the same bytes here as on the table
                        // path: UTF-8, else LATIN9.
                        let is_json = matches!(rs.columns[i].oid, OID_JSON | OID_JSONB | OID_JSONPATH);
                        let decoded = if is_json { self.json_enc.decode(v) } else {
                            latin9::utf8(v).map_err(|why| format!(
                                "the bytes of a text-format value are not valid UTF-8 ({why}); \
                                 the session encoding is UTF-8"))
                        };
                        let mut text = match decoded {
                            Ok(t) => t,
                            Err(why) => {
                                if bad.is_none() { bad = Some((i, why)); }
                                String::new()
                            }
                        };
                        // (#670) The text row path (a query with no FROM) must
                        // give the value the table path gives for the same
                        // type. NPS sends BOOLEAN (OID 16) as t/f; the table
                        // path gives true/false. VARBINARY is X'..' on both
                        // paths (#482), so it needs no change.
                        if rs.columns[i].oid == 16 {
                            if text == "t" { text = "true".into(); }
                            else if text == "f" { text = "false".into(); }
                        }
                        row.push(Some(text));
                    }
                    if let Some((col, why)) = bad {
                        let name = rs.columns.get(col).map(|c| c.name.clone()).unwrap_or_default();
                        self.note_decode_error(col, &name, &why);
                    }
                    // (#947, #964) After a value that could not be decoded,
                    // the rows of this call are incomplete: drop the later
                    // rows, and read on to 'Z'.
                    if self.decode_error.is_none() {
                        if st.stream { return Ok(st.yield_row(row)); }
                        rs.rows.push(row);
                    }
                }
                b'X' => { // dbos tuple descriptor (real-table scans)
                    let body = self.read_body()?;
                    self.dbos = Some(DbosDesc::parse(&body)?);
                }
                b'Y' => { // dbos data tuple
                    let body = self.read_body()?;
                    let rs = st.rows.as_mut().ok_or_else(|| Error::new("'Y' before 'T'"))?;
                    let d = self.dbos.as_ref().ok_or_else(|| Error::new("'Y' before 'X'"))?;
                    // (#947) After a value that could not be decoded, the
                    // rows of this call are incomplete: drop the later rows,
                    // but still check that each message is well formed.
                    match d.decode_tuple(&body, rs.columns.len(), self.char_enc, self.json_enc)? {
                        Ok(_) if self.decode_error.is_some() => {}
                        Ok(row) => {
                            if st.stream { return Ok(st.yield_row(row)); }
                            rs.rows.push(row);
                        }
                        Err((col, why)) => {
                            let name = rs.columns.get(col).map(|c| c.name.clone()).unwrap_or_default();
                            self.note_decode_error(col, &name, &why);
                        }
                    }
                }
                b'C' => { // CommandComplete: tag like "INSERT 0 5" / "UPDATE 3"
                    let body = self.read_body()?;
                    let tag = String::from_utf8_lossy(&body).trim_matches('\0').trim().to_string();
                    self.parse_command_tag(&tag);
                    // (#862) This statement is complete: a file that it
                    // created is a result, not a partial file. An error of a
                    // LATER statement of the same text must not remove it.
                    self.unl_created = None;
                    // The head of THIS tag. last_tx_tag keeps the last
                    // BEGIN/COMMIT/ROLLBACK of the call, so an INSERT after
                    // a COMMIT still shows "COMMIT" there (review of #289).
                    let head = tag.split_whitespace().next().unwrap_or("").to_ascii_uppercase();
                    st.last_tag_commit = head == "COMMIT";
                    // (#247) A COMMIT answered with ROLLBACK did not commit.
                    // Before, the tag only ended the transaction state, so a
                    // text COMMIT and commit() reported success.
                    if std::mem::take(&mut st.answers_commit) && head == "ROLLBACK"
                        && self.commit_answer.is_none() {
                        self.commit_answer = Some(COMMIT_GOT_ROLLBACK.into());
                    }
                    // (#282) NPS answers the COMMIT of a transaction that the
                    // server aborted with the tag COMMIT plus the notice
                    // "... COMMIT ignored ...", and rolls back. It never sends
                    // the tag ROLLBACK there. Only the notice of THIS
                    // statement counts: the tag ends its scope.
                    if let Some(n) = self.commit_ignored.take() {
                        if st.last_tag_commit && self.commit_answer.is_none() {
                            self.commit_answer = Some(commit_ignored_error(&n));
                        }
                    }
                    // (#158) The tag ends one statement: keep its result.
                    self.results.push(StatementResult {
                        rows: st.rows.take(), tag, update_count: self.last_update_count });
                    if matches!(head.as_str(), "INSERT" | "UPDATE" | "DELETE") {
                        st.dml_total = Some(st.dml_total.unwrap_or(0) + self.last_update_count.max(0));
                    }
                    self.dbos = None; // the next statement sends its own descriptor
                }
                b'E' => { // server error. Drain to ReadyForQuery BEFORE
                          // returning, or the connection desyncs one message
                          // per statement (found live on the JDBC port).
                    let body = self.read_body()?;
                    let mut msg = String::from_utf8_lossy(&body).trim_matches('\0').trim().to_string();
                    // (#1070, 9.10.1) The first message of this call is the
                    // late 'E' of a cancel of the LAST call: read its 'Z' and
                    // go on to the real answer of this statement.
                    if self.late_cancel && st.sets == 0 && st.rows.is_none() && self.results.is_empty()
                        && msg.to_ascii_lowercase().contains("query was cancel")
                        && !self.run_state.sent_this_call()
                        && !self.timer.as_ref().is_some_and(|t| t.borrow().cancel_sent) {
                        loop {
                            let t = self.read_byte()?;
                            self.read_n(4)?;
                            let b = self.read_body()?;
                            match t {
                                b'Z' => break,
                                b'N' => self.push_notice(String::from_utf8_lossy(&b).trim_matches('\0').trim().to_string()),
                                other => return Err(malformed(format!("message 0x{other:02x} after a late cancel error"))),
                            }
                        }
                        self.late_cancel = false;
                        self.late_hit = true;
                        if self.in_tx { self.tx_failed = true; }
                        self.push_notice(format!("WARNING: a late cancel request of the last call aborted the open \
                                                  transaction: {msg}"));
                        return Ok(Step::More);
                    }
                    // (#817) NPS sends no SQLSTATE field. Map the server text
                    // with error-rules.json and keep the code beside the text,
                    // not in it: the text stays as the server sent it.
                    let code = crate::sqlstate::for_server_text(&msg);
                    self.server_error = true;
                    // The server text names the cause of an earlier 'x'.
                    self.ext_parser_abort = false;
                    // (#158) A path refusal recorded earlier in this statement
                    // belongs to it. Left set, it failed the NEXT query.
                    if let Some(why) = self.ext_refused.take() {
                        msg = format!("{msg} (the client also refused an external-table path: {why})");
                    }
                    // (#247) A rolled-back COMMIT earlier in the same text
                    // must not be lost behind a later error. Keep it set
                    // until the drain ends: when the drain loses the link,
                    // commit_after_lost_link must still see it, or it reads
                    // the COMMIT tag as "committed" (review of #289).
                    if let Some(why) = &self.commit_answer {
                        msg = format!("{why}; then a later statement failed: {msg}");
                    }
                    // (#947) A value that could not be decoded earlier in
                    // this call belongs to it. Left set, it failed the NEXT
                    // query.
                    if let Some((why, keep)) = self.decode_error.take() {
                        self.results.truncate(keep);
                        msg = format!("{msg} (the client also could not decode a value: {why})");
                    }
                    self.drain_to_ready()?;
                    // A log path that the drain refused (outside the work
                    // directory of a load) belongs to this failed call, whose
                    // error is already built. Left set, it would fail the
                    // NEXT statement (the ROLLBACK of the load).
                    self.ext_refused = None;
                    self.commit_answer = None;
                    self.reached_ready = true;
                    return Err(Error::with_sqlstate(msg, code));
                }
                b'N' => { // (#158) notice: keep the text. EXPLAIN and SHOW
                          // answer ONLY with notices, so skipping them lost
                          // the whole answer.
                    let body = self.read_body()?;
                    let text = String::from_utf8_lossy(&body).trim_matches('\0').trim_end().to_string();
                    if text.to_ascii_lowercase().contains("commit ignored") {
                        self.commit_ignored = Some(text.clone());
                    }
                    self.push_notice(text);
                }
                b'P' | b'L' => { // portal / log: skip body
                    self.read_body()?;
                }
                // ---- external-table data channel (REMOTESOURCE 'odbc') ----
                b'u' => st.unload_file = Some(self.ext_unload_init()?),
                b'U' => {
                    let f = st.unload_file.take()
                        .ok_or_else(|| Error::new("external table: 'U' before 'u'"))?;
                    self.ext_unload_data(f)?;
                }
                b'l' => if self.cancel_went_out() { self.ext_refuse_late_load()? } else { self.ext_load_file()? },
                b'x' => {
                    self.read_n(4)?;
                    // (#292) After a failed load the server answers with 'x',
                    // then the log exchange 'e', then 'E' and 'Z'. The server
                    // sends the same frames when the bad rows of a good file
                    // reach MAXERRORS (measured on NPS 11.2). Read on to 'Z'
                    // in both cases and keep the connection: the call fails
                    // there (or with the server's 'E').
                    if self.ext_load_error.is_none() {
                        self.ext_parser_abort = true;
                    }
                }
                b'e' => self.ext_receive_log_file()?,
                other => return Err(Error::new(format!("unexpected message type 0x{other:02x}"))),
            }
        }
        Ok(Step::More)
    }

    /// Read a length-framed message body ([int32 len][body]).
    /// (#947, #964) Record the first value of this call that the driver
    /// could not decode. The call fails with it at 'Z' (or with the server
    /// error), after the driver has read the whole answer: a return
    /// mid-answer closes the connection, and a close mid-query restarts
    /// NPS 7.2. `col` is 0-based; `why` says what is wrong.
    fn note_decode_error(&mut self, col: usize, name: &str, why: &str) {
        if self.decode_error.is_none() {
            self.decode_error = Some((format!(
                "[22021] column {} ({name}): {why}. The rows of this result set were not returned",
                col + 1), self.results.len()));
        }
    }

    fn read_body(&mut self) -> Result<Vec<u8>> {
        let len = self.read_i32()?;
        if len < 0 { return Err(malformed(format!("negative message length {len}"))); }
        self.read_n(len as usize)
    }

    /// After a server error: consume messages up to ReadyForQuery so the
    /// connection stays usable. Every message here is length-framed, 'I'
    /// too (measured on NPS 7.2 and 11.2).
    ///
    /// (DRAIN TYPES and DRAIN AFTER E, contract 7.5 rules 14, 16, 19) The
    /// frames of a load have their own layouts: 'x' (parser abort), 'e' (a
    /// log file) and 'l' (a late file request). Read as a length-framed
    /// message, each of them would lose the position, and the driver would
    /// close the socket mid-answer (#188: that restarts NPS 7.2). So the
    /// drain reads each with its real layout. A late 'l' gets the error
    /// frame, never the file.
    fn drain_to_ready(&mut self) -> Result<()> {
        loop {
            let r = self.read_byte()?;
            self.read_n(4)?;
            match r {
                b'x' => { self.read_n(4)?; }
                b'e' => self.ext_receive_log_file()?,
                b'l' => self.ext_refuse_late_load()?,
                _ => { self.read_body()?; }
            }
            if r == b'Z' { return Ok(()); }
        }
    }

    /// (LATE FILE REQUEST, contract 7.5 rule 19) The server asks for a client
    /// file after the statement was cancelled or has failed. Read the
    /// request, send the 12-byte error frame and no data, and go on. This is
    /// not the error of the call: the caller sees the cancel or the server
    /// error, with its own SQLSTATE.
    fn ext_refuse_late_load(&mut self) -> Result<()> {
        self.read_n(4)?; // fixed pad
        self.read_ext_name("load file")?;
        self.read_n(4)?; // host version
        self.s.write_all(&1i32.to_be_bytes())?; // client version = 1
        self.s.flush()?;
        self.read_n(4)?; // format
        self.read_i32()?; // block size
        self.s.write_all(&EXTAB_ERROR_FRAME)?;
        self.s.flush()?;
        Ok(())
    }

    /// A cancel request of this call went out (the handle, the timeout).
    fn cancel_went_out(&self) -> bool {
        self.run_state.sent_this_call() || self.timer.as_ref().is_some_and(|t| t.borrow().cancel_sent)
    }

    fn parse_command_tag(&mut self, tag: &str) {
        let parts: Vec<&str> = tag.trim_matches('\0').split_whitespace().collect();
        self.status_message = Some(tag.trim_matches('\0').trim().to_string());
        // (#158) BEGIN WORK, COMMIT WORK and ROLLBACK WORK give the bare tags.
        match parts.first().map(|h| h.to_ascii_uppercase()).as_deref() {
            Some("BEGIN") => self.last_tx_tag = Some("BEGIN"),
            Some("COMMIT") => self.last_tx_tag = Some("COMMIT"),
            Some("ROLLBACK") => self.last_tx_tag = Some("ROLLBACK"),
            _ => if tag.trim_matches('\0').trim() == ABORT_STATE { self.saw_abort_state = true; },
        }
        self.last_update_count = match parts.as_slice() {
            ["INSERT", _oid, n, ..] => n.parse().unwrap_or(-1),
            ["UPDATE", n, ..] | ["DELETE", n, ..] => n.parse().unwrap_or(-1),
            _ => -1,
        };
    }

    /// The command tag of the last statement that the server completed, for
    /// example `"INSERT 0 5"` or `"CREATE TABLE"`. With several statements
    /// in one call it is the tag of the last one. `None` before the first
    /// statement, and after a statement that failed or sent no tag. This is
    /// the one place to read the tag of [`Connection::execute`]; the
    /// statements of [`Connection::query_all`] carry their own tag too.
    pub fn status_message(&self) -> Option<&str> { self.status_message.as_deref() }

    /// Execute DDL/DML; returns the affected-row count (0 for tag-less
    /// statements like CREATE/DROP/SET).
    pub fn execute(&mut self, sql: &str) -> Result<i64> {
        self.query(sql)?;
        Ok(self.last_update_count.max(0))
    }

    /// Run a query with `?` placeholders bound by injection-safe client-side
    /// interpolation (NPS's simple-query channel has no server-side binds).
    /// Placeholders inside string literals, double-quoted identifiers and
    /// `--` or block comments are left untouched (GH #80).
    pub fn query_params(&mut self, sql: &str, params: &[Value]) -> Result<Option<Rows>> {
        let out = render_params(sql, params)?;
        self.query(&out)
    }

    /// (#980) [`Connection::execute`] with `?` placeholders; returns the
    /// affected-row count.
    pub fn execute_params(&mut self, sql: &str, params: &[Value]) -> Result<i64> {
        let out = render_params(sql, params)?;
        self.execute(&out)
    }

    /// (#980) Run one statement once for each parameter set (executemany)
    /// and return the affected-row count of each set.
    ///
    /// The driver renders every set first: a bad value fails the call
    /// before any statement is sent. An INSERT, UPDATE or DELETE batch of
    /// two or more sets, with no transaction open and no `;` in the SQL,
    /// runs in ONE transaction that the driver opens and commits: NPS
    /// commits each statement on its own otherwise, which is slow, and a
    /// failure in the middle would leave half of the sets committed. If a
    /// set fails, the driver rolls back, so no set is committed, and the
    /// error names the set. Inside a transaction of the caller, the sets
    /// run in that transaction; a failed set fails it as usual.
    ///
    /// ```no_run
    /// # use smartwire_rs::{Connection, ConnectOpts, params};
    /// # let mut conn = Connection::connect(&ConnectOpts::new("h","d","u","p")).unwrap();
    /// let counts = conn.execute_batch("INSERT INTO t VALUES (?, ?)",
    ///                                 &[params![1, "a"], params![2, None::<String>]])?;
    /// # Ok::<(), smartwire_rs::Error>(())
    /// ```
    pub fn execute_batch<P: AsRef<[Value]>>(&mut self, sql: &str, param_sets: &[P]) -> Result<Vec<i64>> {
        let n = param_sets.len();
        let mut rendered = Vec::with_capacity(n);
        for (k, p) in param_sets.iter().enumerate() {
            rendered.push(render_params(sql, p.as_ref()).map_err(|e| Error::with_sqlstate(format!(
                "execute_batch: parameter set {} of {n}: {}; no statement was sent", k + 1, e.message()), e.sqlstate()))?);
        }
        let batch_tx = n > 1 && !self.in_tx && !self.closed
            && ["INSERT", "UPDATE", "DELETE"].iter().any(|kw| first_keyword_is(sql, kw))
            && !has_statement_separator(sql);
        if batch_tx { self.begin()?; }
        let mut counts = Vec::with_capacity(n);
        for (k, q) in rendered.iter().enumerate() {
            match self.execute(q) {
                Ok(c) => counts.push(c),
                Err(e) => {
                    let state = if batch_tx {
                        // A cancel can have rolled back already (#188).
                        if !self.in_tx || (!self.closed && self.rollback().is_ok()) {
                            "all sets are rolled back: execute_batch ran them in one transaction, none is committed".to_string()
                        } else {
                            self.close_stream();
                            "the ROLLBACK was not confirmed, so the driver closed the connection; the server rolls \
                             back the transaction of a closed session, so no set is committed".to_string()
                        }
                    } else if k == 0 {
                        "no set ran before it".to_string()
                    } else if self.in_tx {
                        format!("the {k} sets before it ran in your open transaction")
                    } else {
                        format!("the {k} sets before it are committed")
                    };
                    return Err(Error::with_sqlstate(format!(
                        "execute_batch: set {} of {n} failed: {}; {state}", k + 1, e.message()), e.sqlstate()));
                }
            }
        }
        if batch_tx {
            self.commit().map_err(|e| Error::with_sqlstate(format!(
                "execute_batch: the COMMIT of the batch transaction failed: {}", e.message()), e.sqlstate()))?;
        }
        Ok(counts)
    }

    // ---- external tables ---------------------------------------------------
    // The appliance streams table data over THIS socket; the client
    // reads/writes the local file named in the SQL's DATAOBJECT clause.

    /// 'u' — unload init: version/format preamble (ignored), 16 reserved,
    /// int32 path length, path. Create/append the file, ack with 4 zeros.
    fn ext_unload_init(&mut self) -> Result<std::fs::File> {
        self.read_n(10)?;
        self.read_n(16)?;
        let fn_len = self.read_i32()? as usize;
        let raw = self.read_n(fn_len)?;
        // Path may arrive NUL-terminated with the NUL counted — strip it,
        // or the OS rejects the path.
        let path = String::from_utf8_lossy(&raw);
        let path = path.trim_end_matches('\0').trim();
        // (CATALOG-AND-LOAD.md 7, review of PR #1110 N1) The INSERT of the
        // bulk load reads one client file and writes none. A server that asks
        // for an unload in that statement gets nothing written: the bytes go
        // to the null device, and the statement fails after 'Z'.
        if self.load_expect.is_some() {
            self.ext_refuse(format!(
                "unload refused: the server asked to write {path:?} during a load from the driver's own \
                 temporary file; that statement writes no client file"));
            let f = Self::open_null_device("unload")?;
            self.s.write_all(&[0, 0, 0, 0])?;
            self.s.flush()?;
            return Ok(f);
        }
        // Refused: keep speaking the protocol — ack and stream as usual — but send
        // the bytes to the null device so nothing lands outside the allowlist and
        // no temp litter is left. The statement fails at 'Z'.
        let f = match self.checked_ext_path(path) {
            Some(target) => match self.open_unload_target(&target) {
                Ok(f) => f,
                Err(OpenFail::Violation(why)) => {       // GH #51: same path as a containment refusal
                    self.ext_refuse(why);
                    Self::open_null_device("unload")?
                }
                Err(OpenFail::Io(e)) => return Err(Error::new(format!("unload: cannot open {target}: {e}"))),
            },
            None => Self::open_null_device("unload")?,
        };
        self.s.write_all(&[0, 0, 0, 0])?;
        self.s.flush()?;
        Ok(f)
    }

    /// The null device, where refused output goes so the protocol continues.
    fn open_null_device(what: &str) -> Result<std::fs::File> {
        // Windows has no /dev/null; its null device is NUL.
        let null = if cfg!(windows) { "NUL" } else { "/dev/null" };
        std::fs::OpenOptions::new().create(true).append(true).open(null)
            .map_err(|e| Error::new(format!("{what}: cannot open {null}: {e}")))
    }

    /// 'U' — unload data blocks: int32 status; DATA carries int32 len + bytes,
    /// ERROR carries two u16-length-prefixed strings, DONE ends the stream.
    fn ext_unload_data(&mut self, mut f: std::fs::File) -> Result<()> {
        self.read_n(4)?; // leading pad, per reference implementation
        loop {
            let status = self.read_i32()?;
            match status {
                EXTAB_SOCK_DATA => {
                    let n = self.read_i32()? as usize;
                    let block = self.read_n(n)?;
                    f.write_all(&block)?;
                }
                EXTAB_SOCK_DONE => return Ok(()),
                EXTAB_SOCK_ERROR => {
                    let msg = self.read_prefixed16()?;
                    let obj = self.read_prefixed16()?;
                    return Err(Error::new(format!("external table unload failed: {msg} ({obj})")));
                }
                _ => return Ok(()), // unknown status ends the stream (reference behaviour)
            }
        }
    }

    /// (#95) A NUL-terminated external-table name, capped at
    /// `MAX_EXT_NAME` bytes. Past the cap the error is `malformed`, so
    /// `query` closes the connection.
    fn read_ext_name(&mut self, what: &str) -> Result<Vec<u8>> {
        let mut name = Vec::new();
        loop {
            let b = self.read_byte()?;
            if b == 0 { return Ok(name); }
            if name.len() >= MAX_EXT_NAME {
                return Err(malformed(format!(
                    "external-table {what} name longer than {MAX_EXT_NAME} bytes")));
            }
            name.push(b);
        }
    }

    fn read_prefixed16(&mut self) -> Result<String> {
        let b = self.read_n(2)?;
        let n = u16::from_be_bytes(b.try_into().unwrap()) as usize;
        Ok(String::from_utf8_lossy(&self.read_n(n)?).into_owned())
    }

    /// 'l' — load: server names the client file, we stream it up in
    /// DATA-framed blocks of the server's block size, then DONE.
    fn ext_load_file(&mut self) -> Result<()> {
        self.read_n(4)?; // fixed pad
        let name = self.read_ext_name("load file")?;
        self.read_n(4)?; // host version
        self.s.write_all(&1i32.to_be_bytes())?; // client version = 1
        self.s.flush()?;
        self.read_n(4)?; // format (unused)
        let block_size = self.read_i32()?;
        let path = String::from_utf8_lossy(&name).into_owned();
        // (#65) The block size comes from the wire: bound it before the allocation.
        if block_size < 1 || block_size > MAX_EXT_BLOCK {
            let why = format!("load: bad block size {block_size}");
            return self.ext_load_failed(why);
        }
        let block_size = block_size as usize;
        // (CATALOG-AND-LOAD.md 7) During the bulk load the server may read
        // only the helper's own file. Any other name is refused with the
        // EXTAB error frame, also when local_data_dir is not set: a server
        // must not read other client files through the helper.
        if let Some(exp) = &self.load_expect {
            let asked = match &self.local_data_dir {
                Some(root) => std::path::Path::new(root).join(&path),
                None => std::path::PathBuf::from(&path),
            };
            if std::fs::canonicalize(&asked).ok().as_deref() != Some(exp.file.as_path()) {
                let why = format!("external-table path refused: the load helper sent the file {:?}, and the \
                                   server asked for {path:?}", exp.file);
                return self.ext_load_failed(why);
            }
        }
        let load_from = match self.checked_ext_path(&path) {
            Some(p) => p,
            None => {
                // Refused. Answer with the EXTAB error frame, never DONE: DONE
                // reads as an empty file and an autocommit load would commit 0
                // rows. The frame carries a fixed message and the name the server
                // sent, never the resolved path or the root (a probing oracle).
                // The detailed reason stays in the local error.
                let why = self.ext_refused.take()
                    .unwrap_or_else(|| "external-table path refused".to_string());
                return self.ext_load_failed(why);
            }
        };
        let mut file = match self.open_ext_file(&load_from, true, false) {
            Ok(f) => f,
            // GH #51: a policy refusal answers with the EXTAB error frame, never DONE.
            Err(OpenFail::Violation(why)) => return self.ext_load_failed(why),
            Err(OpenFail::Io(e)) => return self.ext_load_failed(format!("load: cannot open {load_from}: {e}")),
        };
        let mut buf = vec![0u8; block_size];
        // (#1070, 9.10.1) While the file goes up, the server cannot have
        // answered: a cancel goes out at once. end() clears the flag too.
        self.run_state.set_load_sending(true);
        loop {
            // fill the block as far as the file allows
            let mut off = 0;
            while off < block_size {
                let n = match file.read(&mut buf[off..]) {
                    Ok(n) => n,
                    Err(e) => return self.ext_load_failed(format!("load: read error on {load_from}: {e}")),
                };
                if n == 0 { break; }
                off += n;
            }
            if off > 0 {
                self.s.write_all(&EXTAB_SOCK_DATA.to_be_bytes())?;
                self.s.write_all(&(off as i32).to_be_bytes())?;
                self.s.write_all(&buf[..off])?;
            }
            if off < block_size { break; } // short block = EOF
        }
        self.s.write_all(&EXTAB_SOCK_DONE.to_be_bytes())?;
        self.s.flush()?;
        self.run_state.set_load_sending(false);
        // The load helper checks that the server read its file to the end.
        if let Some(exp) = &mut self.load_expect { exp.served = true; }
        Ok(())
    }

    /// (#29, #292) Answer the server's load request with the fixed 12-byte
    /// EXTAB_ERROR frame. Without any answer the statement waited for ever,
    /// and DONE would read as an empty file. The statement's loop then reads
    /// the server's answer on to 'Z'; `run_untracked` raises `error` with the
    /// server text and keeps the connection. A guard on the read deadline
    /// cancels at half of the drain time and at the full time, then closes.
    fn ext_load_failed(&mut self, error: String) -> Result<()> {
        self.ext_load_error = Some(error);
        self.s.write_all(&EXTAB_ERROR_FRAME)?;
        self.s.flush()?;
        if let Some(t) = &self.timer { t.borrow_mut().guard_failed_load(); }
        Ok(())
    }

    /// 'e' — the server streams a load log file (.nzlog/.nzbad/.nzstats) as
    /// length-prefixed blocks terminated by a zero length. Written into the
    /// directory the server names so the operator can inspect diagnostics.
    fn ext_receive_log_file(&mut self) -> Result<()> {
        let dir_len = self.read_i32()? as usize;
        let raw = self.read_n(dir_len)?;
        let dir = String::from_utf8_lossy(&raw);
        let dir = dir.trim_end_matches('\0').trim().to_string(); // NUL counted in length
        let name = self.read_ext_name("log file")?;
        let log_type = self.read_i32()?;
        let suffix = match log_type { 1 => ".nzlog", 2 => ".nzbad", 3 => ".nzstats", _ => ".log" };
        let mut path = format!("{}/{}{}", dir, String::from_utf8_lossy(&name), suffix);
        // (CATALOG-AND-LOAD.md 7, review of PR #1110 N1) During the bulk load
        // the server writes its log files only into the private work
        // directory of the load (the LOGDIR of the statement). Another path is
        // refused: the stream is read to nowhere and the statement fails after
        // 'Z', so the load rolls back. Inside the work directory the log is
        // written there, not moved by the #514 rule below: the helper reads
        // the bad rows from it.
        if let Some(exp) = &self.load_expect {
            // Path::join, not a '/' join: on Windows the directory is
            // C:\... and only the platform join gives the real file.
            let joined = load_log_path(&dir, &String::from_utf8_lossy(&name), suffix);
            let path = joined.to_string_lossy().into_owned();
            let named = joined.file_name().is_some_and(|b| b != "." && b != "..");
            let parent = joined.parent().filter(|d| !d.as_os_str().is_empty()).unwrap_or(std::path::Path::new("."));
            // Both sides canonical: exp.dir is the plain form that went
            // into the SQL; canonicalize() of it is the form of the parent.
            let work = std::fs::canonicalize(&exp.dir).ok();
            let inside = named && work.is_some() && std::fs::canonicalize(parent).ok() == work;
            // The work directory itself is gone (removed from outside, or a
            // disk problem). That is a log problem, not a path that leaves the
            // directory, so it is a WARNING, never a refusal.
            let work_gone = work.is_none();
            // A refused or failed write goes to a sink that cannot fail:
            // a return before 'Z' closes the connection mid-answer, and a
            // close mid-query restarts NPS 7.2 (#188).
            let mut warn: Option<String> = None;
            // (LOCAL_DATA_DIR LOGS OFF LINUX, review of jdbc #1117) With
            // local_data_dir set and no safe descriptor walk (Linux without
            // /proc), a write below the root by name is refused (GH #122),
            // so the log of the load was lost with its bad rows. Keep it in
            // memory instead. Windows creates it relative to the open work
            // directory (extopen::WorkDir).
            #[cfg(not(windows))]
            let to_memory = inside && self.local_data_dir.is_some() && !extopen::has_secure_walk();
            #[cfg(windows)]
            let to_memory = false;
            if to_memory {
                let leaf = joined.file_name().map(|b| b.to_string_lossy().into_owned()).unwrap_or_default();
                let mut buf = Vec::new();
                loop {
                    let n = self.read_i32()?;
                    if n == 0 { break; }
                    let block = self.read_n(n as usize)?;
                    let room = MEMORY_LOG_LIMIT.saturating_sub(buf.len());
                    if block.len() > room && warn.is_none() {
                        warn = Some(format!("external table: the log file {path:?} of the load is longer than \
                                             {MEMORY_LOG_LIMIT} bytes; the bad rows after that are not named"));
                    }
                    buf.extend_from_slice(&block[..block.len().min(room)]);
                }
                if let Some(exp) = &mut self.load_expect {
                    exp.memory_logs.push((leaf, buf));
                    if let Some(w) = warn { exp.warnings.push(w); }
                }
                return Ok(());
            }
            let mut f: Box<dyn Write> = if inside {
                // (GH #122) Windows with local_data_dir: create the log relative
                // to the open work directory; a write below a subdirectory by
                // name is refused there.
                #[cfg(windows)]
                let opened = match (&exp.work, joined.file_name().and_then(|b| b.to_str())) {
                    (Some(wd), Some(leaf)) => open_unique_in(wd, leaf),
                    _ => self.open_log_unique(&path).map(|(f, _)| f),
                };
                #[cfg(not(windows))]
                let opened = self.open_log_unique(&path).map(|(f, _)| f);
                match opened {
                    Ok(f) => Box::new(f),
                    Err(e) => {
                        let why = match e { OpenFail::Violation(w) => w, OpenFail::Io(e) => e.to_string() };
                        warn = Some(format!("external table: the driver cannot write the log file {path:?} of the \
                                             load: {why}"));
                        Box::new(std::io::sink())
                    }
                }
            } else if work_gone && named {
                warn = Some(format!("external table: the driver cannot write the log file {path:?} of the load: \
                                     the work directory {:?} is gone", exp.dir));
                Box::new(std::io::sink())
            } else {
                self.ext_refuse(format!(
                    "external table: the server asked to write the log file {path:?} outside the work directory \
                     {:?} of the load; the driver refuses it", exp.dir));
                Box::new(std::io::sink())
            };
            loop {
                let n = self.read_i32()?;
                if n == 0 { break; }
                let block = self.read_n(n as usize)?;
                if let Err(e) = f.write_all(&block) {
                    warn.get_or_insert_with(|| format!("external table: the driver cannot write the log file {path:?} of \
                                                        the load: {e}"));
                    f = Box::new(std::io::sink());
                }
            }
            if let (Some(w), Some(exp)) = (warn, &mut self.load_expect) { exp.warnings.push(w); }
            return Ok(());
        }
        // (#514) With local_data_dir set, the server's log directory (/tmp by
        // default) lies outside it. Containment refused that path after the
        // load had committed, so a good load raised an error and a retry
        // loaded the rows twice. Write the same base name inside local_data_dir.
        if let Some(root) = &self.local_data_dir {
            if let Some(base) = std::path::Path::new(&path).file_name() {
                path = std::path::Path::new(root).join(base).to_string_lossy().into_owned();
            }
        }
        // A log file is a courtesy. If it cannot be written, skip it with a
        // WARNING and a notice. It must never fail a load that is committed.
        // The log stream is already in flight, so drain it to the terminator
        // either way (an early return would desync the connection).
        let prev_refused = self.ext_refused.clone();
        let mut skipped: Option<String> = None;
        let opened = match self.checked_ext_path(&path) {
            Some(log_to) => match self.open_log_unique(&log_to) {
                Ok((f, used)) => {
                    if used != log_to {
                        let msg = format!("the server's log file {log_to:?} exists already; the driver \
                                           wrote the new log to {used:?} (#656)");
                        eprintln!("WARNING: smartwire: {msg}");
                        self.push_notice(format!("WARNING: {msg}"));
                    }
                    Some(f)
                }
                Err(OpenFail::Violation(why)) => { skipped = Some(why); None }
                Err(OpenFail::Io(e)) => { skipped = Some(format!("{log_to}: {e}")); None }
            },
            None => None,
        };
        if opened.is_none() && skipped.is_none() {
            skipped = self.ext_refused.clone();
        }
        let mut f: Box<dyn Write> = match opened {
            Some(f) => Box::new(f),
            None => {
                self.ext_refused = prev_refused; // a log problem must not fail the load
                let msg = format!("the server's log file {path:?} was not written: {}",
                                  skipped.unwrap_or_else(|| "unknown reason".into()));
                eprintln!("WARNING: smartwire: {msg}");
                self.push_notice(format!("WARNING: {msg}"));
                // Never fails, on every platform: an error here returned
                // before 'Z' and closed the connection mid-answer.
                Box::new(std::io::sink())
            }
        };
        loop {
            let n = self.read_i32()?;
            if n == 0 { break; }
            let block = self.read_n(n as usize)?;
            // A write that fails (a full disk) must not return before 'Z':
            // the rest of the log goes to a sink, with a WARNING.
            if let Err(e) = f.write_all(&block) {
                let msg = format!("the server's log file {path:?} was not written: {e}");
                eprintln!("WARNING: smartwire: {msg}");
                self.push_notice(format!("WARNING: {msg}"));
                f = Box::new(std::io::sink());
            }
        }
        Ok(())
    }
}

/// (GH #122, Windows) `open_log_unique` in the open work directory of a
/// load: `leaf`, then `leaf.2` to `leaf.1000` when a name exists (#656).
#[cfg(windows)]
fn open_unique_in(wd: &extopen::WorkDir, leaf: &str) -> std::result::Result<std::fs::File, OpenFail> {
    const MAX_SUFFIX: u32 = 1000;
    for n in 1..=MAX_SUFFIX {
        let name = if n == 1 { leaf.to_string() } else { format!("{leaf}.{n}") };
        match wd.create(&name) {
            Err(e) if extopen::is_exists_refusal(&e) => continue,
            r => return r,
        }
    }
    Err(OpenFail::Violation(format!("{leaf:?} and the names {leaf:?}.2 to .{MAX_SUFFIX} exist already (#656)")))
}

/// The file of a log that the server writes during a bulk load: the
/// directory (the LOGDIR of the statement) joined with the platform rule.
pub(crate) fn load_log_path(dir: &str, name: &str, suffix: &str) -> std::path::PathBuf {
    std::path::Path::new(dir).join(format!("{name}{suffix}"))
}

// ---- big-endian cursor over a message body ---------------------------------

struct Cursor<'a> { b: &'a [u8], p: usize }
impl<'a> Cursor<'a> {
    fn new(b: &'a [u8]) -> Self { Cursor { b, p: 0 } }
    fn take(&mut self, n: usize) -> Result<&'a [u8]> {
        let s = sl(self.b, self.p, n)?;
        self.p += n;
        Ok(s)
    }
    fn u8(&mut self) -> Result<u8> { Ok(self.take(1)?[0]) }
    fn i16(&mut self) -> Result<i16> { Ok(i16::from_be_bytes(self.take(2)?.try_into().unwrap())) }
    fn i32(&mut self) -> Result<i32> { Ok(i32::from_be_bytes(self.take(4)?.try_into().unwrap())) }
    fn cstr(&mut self) -> Result<String> {
        let rest = self.b.get(self.p..).unwrap_or(&[]);
        let n = rest.iter().position(|&c| c == 0)
            .ok_or_else(|| malformed("string without a NUL terminator"))?;
        let s = String::from_utf8_lossy(&rest[..n]).into_owned();
        self.p += n + 1;
        Ok(s)
    }
}

// ---- dbos tuple decoding ----------------------------------------------------
// DBOS is the appliance's storage/execution engine. Its tuples are
// LITTLE-endian (unlike the big-endian message envelope): fixed-size fields
// sit at byte offsets from record start; variable-size fields are appended
// after fixed_fields_size, each prefixed with a little-endian u16 that
// INCLUDES its own two bytes, padded to even length. The null bitmap starts
// at record offset 2, bit k = PHYSICAL field k, LSB-first within each byte.
// CHAR/VARCHAR carry the STORED encoding (LATIN9) regardless of the session
// nz_encoding; N-types and JSON are UTF-8.

struct DbosDesc {
    nulls_allowed: i32,
    fixed_fields_size: usize,
    num_fields: usize,
    ftype: Vec<i32>,
    size: Vec<i32>,
    offset: Vec<usize>,
    phys: Vec<usize>,
    fixed: Vec<bool>,
}

impl DbosDesc {
    fn parse(body: &[u8]) -> Result<DbosDesc> {
        let mut p = Cursor::new(body);
        p.i32()?; // version
        let nulls_allowed = p.i32()?;
        p.i32()?; p.i32()?; // sizeWord, sizeWordSize
        p.i32()?; p.i32()?; // numFixedFields, numVaryingFields
        let fixed_fields_size = p.i32()?;
        p.i32()?; // maxRecordSize
        let num_fields = p.i32()?;
        // (#65) Each field takes 36 bytes after the 36-byte header.
        if fixed_fields_size < 0 || num_fields < 0
            || (num_fields as usize).saturating_mul(36) > body.len().saturating_sub(36) {
            return Err(malformed(format!(
                "dbos descriptor: {num_fields} fields, fixed size {fixed_fields_size}, in {} bytes", body.len())));
        }
        let (fixed_fields_size, num_fields) = (fixed_fields_size as usize, num_fields as usize);
        let mut d = DbosDesc {
            nulls_allowed, fixed_fields_size, num_fields,
            ftype: Vec::with_capacity(num_fields),
            size: Vec::with_capacity(num_fields),
            offset: Vec::with_capacity(num_fields),
            phys: Vec::with_capacity(num_fields),
            fixed: Vec::with_capacity(num_fields),
        };
        for _ in 0..num_fields {
            d.ftype.push(p.i32()?);
            let size = p.i32()?;
            p.i32()?; // trueSize
            let offset = p.i32()?;
            let phys = p.i32()?;
            if !(0..=MAX_DBOS_FIELD_SIZE).contains(&size) || offset < 0 || phys < 0 {
                return Err(malformed(format!(
                    "dbos field: size {size}, offset {offset}, physical index {phys}")));
            }
            d.size.push(size);
            d.offset.push(offset as usize);
            d.phys.push(phys as usize);
            p.i32()?; // logField
            p.i32()?; // nullAllowed (record-level flag governs)
            d.fixed.push(p.i32()? != 0);
            p.i32()?; // springField
        }
        // trailing DateStyle/EuroDates/DBcharset/EnableTime24 — we render
        // dates ourselves, skip whatever remains.
        Ok(d)
    }

    /// Byte offset of field i inside the record: fixed fields directly by
    /// offset; varying fields by walking the length-prefixed chain (for them
    /// `offset` holds the varying INDEX, not bytes).
    fn field_pos(&self, rec: &[u8], i: usize) -> Result<usize> {
        if self.fixed[i] { return Ok(self.offset[i]); }
        let mut p = self.fixed_fields_size;
        for _ in 0..self.offset[i] {
            // (#65) A length below 2 never advances; le_u16 refuses a read past the record.
            let len = le_u16(rec, p)? as usize;
            if len < 2 { return Err(malformed(format!("dbos varying length {len} below 2"))); }
            p += if len % 2 == 0 { len } else { len + 1 }; // records pad to even
        }
        Ok(p)
    }

    /// Decode one dbos tuple. The outer error is a malformed message: the
    /// stream position is lost. (#947, #964) The inner error is a value that
    /// the driver cannot decode: the column index and the reason. The
    /// message itself is whole, so the caller can read on to 'Z'.
    fn decode_tuple(&self, body: &[u8], cols: usize, enc: latin9::CharEncoding, json: latin9::JsonEncoding)
        -> Result<std::result::Result<Vec<Option<String>>, (usize, String)>> {
        let mut p = Cursor::new(body);
        let rec_len = p.i32()?;
        if rec_len < 0 { return Err(malformed(format!("negative dbos record length {rec_len}"))); }
        let rec = p.take(rec_len as usize)?;
        let mut row = Vec::with_capacity(cols);
        for i in 0..cols.min(self.num_fields) {
            let ph = self.phys[i];
            let is_null = self.nulls_allowed != 0 && (sl(rec, 2 + ph / 8, 1)?[0] >> (ph % 8)) & 1 != 0;
            if is_null { row.push(None); continue; }
            let pos = self.field_pos(rec, i)?;
            let flen = self.size[i] as usize;
            let v = match self.ftype[i] {
                NZ_INT1 => (sl(rec, pos, 1)?[0] as i8).to_string(),
                NZ_INT2 => (le_u16(rec, pos)? as i16).to_string(),
                NZ_INT => le_i32(rec, pos)?.to_string(),
                NZ_INT8 => le_i64(rec, pos)?.to_string(),
                NZ_DOUBLE => fmt_float(f64::from_bits(le_i64(rec, pos)? as u64), f64_digits),
                NZ_FLOAT => fmt_float(f32::from_bits(le_i32(rec, pos)? as u32) as f64, f32_digits),
                NZ_BOOL => (if sl(rec, pos, 1)?[0] != 0 { "true" } else { "false" }).to_string(),
                // (#947) CHAR, VARCHAR and VARFIXEDCHAR use char_varchar_encoding.
                NZ_CHAR => match enc.decode(sl(rec, pos, flen)?) { // fixed-width
                    Ok(s) => s,
                    Err(why) => return Ok(Err((i, char_reason(enc, &why)))),
                },
                // (#980) NZ_UNKNOWN (18) is an untyped value. Measured on
                // 2026-12-11: NPS sends an untyped literal as VARCHAR in the
                // database encoding, and no query gave type 18. If the
                // server sends 18, its bytes are in the same encoding as
                // VARCHAR, so it decodes the same way. Strict UTF-8 refused
                // a LATIN9 value such as the euro sign.
                NZ_VARCHAR | NZ_VARFIXEDCHAR | NZ_UNKNOWN => {
                    let n = vlen(le_u16(rec, pos)?)?; // length includes itself
                    let mut s = match enc.decode(sl(rec, pos + 2, n)?) {
                        Ok(s) => s,
                        Err(why) => return Ok(Err((i, char_reason(enc, &why)))),
                    };
                    if self.ftype[i] == NZ_VARFIXEDCHAR {
                        let c = s.chars().count(); if c < flen { s.push_str(&" ".repeat(flen - c)); } // CHAR stored varying: pad
                    }
                    s
                }
                // (#1063, contract 9.11) The JSON types have no fixed wire
                // encoding: UTF-8, else LATIN9 (json_encoding auto). Strict
                // UTF-8 refused a LATIN9 value such as {"a":"é"}.
                NZ_JSON | NZ_JSONB | NZ_JSONPATH => {
                    let n = vlen(le_u16(rec, pos)?)?;
                    match json.decode(sl(rec, pos + 2, n)?) {
                        Ok(s) => s,
                        Err(why) => return Ok(Err((i, why))),
                    }
                }
                NZ_NCHAR | NZ_NVARCHAR => {
                    let n = vlen(le_u16(rec, pos)?)?;
                    // (#964) Strict UTF-8: bytes that are not UTF-8 fail the
                    // call with the column. The lossy decode gave U+FFFD, and
                    // the corrupt value read as good data.
                    let mut s = match latin9::utf8(sl(rec, pos + 2, n)?) {
                        Ok(s) => s,
                        Err(why) => return Ok(Err((i, format!(
                            "the bytes of an NCHAR or NVARCHAR value are not valid UTF-8 ({why}); \
                             the server always sends these types as UTF-8")))),
                    };
                    if self.ftype[i] == NZ_NCHAR {
                        // (#482) The dbos size of an NCHAR is the declared CHARACTER
                        // count (nchar(20) has size 20), not bytes. Dividing by 4 padded
                        // nchar(5) 'ab' to 'ab' and nchar(20) to 5 characters.
                        let c = s.chars().count(); if c < flen { s.push_str(&" ".repeat(flen - c)); }
                    }
                    s
                }
                NZ_BINARY | NZ_VARBINARY => {
                    // (#482) The same text as the server sends for an expression:
                    // X'C3A9FF00'. The Latin-1 identity mapping gave a different
                    // string for the same value. Rows::get_bytes reads it back.
                    let n = vlen(le_u16(rec, pos)?)?;
                    fmt_binary(sl(rec, pos + 2, n)?)
                }
                NZ_GEOMETRY => {
                    // raw bytes, preserved 1:1 via the LATIN1 identity mapping
                    let n = vlen(le_u16(rec, pos)?)?;
                    sl(rec, pos + 2, n)?.iter().map(|&b| b as char).collect()
                }
                NZ_DATE => { // int32 days since 2000-01-01 → civil date
                    let jd = le_i32(rec, pos)? as i64 + date2j(2000, 1, 1);
                    let (y, m, d) = j2date(jd);
                    let (ys, bc) = year_bc(y);
                    format!("{ys:04}-{m:02}-{d:02}{bc}")
                }
                NZ_TIME => fmt_time(le_i64(rec, pos)?), // µs since midnight
                NZ_TIMESTAMP => { // int64 µs since 2000-01-01 00:00
                    let us = le_i64(rec, pos)?;
                    let (mut days, mut rem) = (us.div_euclid(86_400_000_000), us.rem_euclid(86_400_000_000));
                    if rem < 0 { rem += 86_400_000_000; days -= 1; }
                    let (y, m, d) = j2date(days + date2j(2000, 1, 1));
                    let (ys, bc) = year_bc(y);
                    format!("{ys:04}-{m:02}-{d:02} {}{bc}", fmt_time(rem))
                }
                NZ_INTERVAL => { // int64 µs + int32 months
                    // (#482) The time part carries its own sign ("-01:00:00").
                    // (#980) The rest follows the server text too: "1 year
                    // 2 mons", "1 day", no "0 years", and no "00:00:00" after
                    // a part that is not zero. The old text "0 years 1 mons
                    // 1 days 00:00:00" differed from the server's "1 mon 1 day".
                    crate::types::fmt_interval(le_i32(rec, pos + 8)?, le_i64(rec, pos)?)
                }
                NZ_TIMETZ => { // int64 µs + int32 zone seconds (west positive)
                    let us = le_i64(rec, pos)?;
                    let zone = le_i32(rec, pos + 8)?;
                    let (zh, zm) = (zone.abs() / 3600, (zone.abs() % 3600) / 60);
                    let sign = if zone <= 0 { '+' } else { '-' };
                    if zm != 0 { format!("{}{sign}{zh:02}:{zm:02}", fmt_time(us)) }
                    else { format!("{}{sign}{zh:02}", fmt_time(us)) }
                }
                NZ_NUMERIC => {
                    // size packs precision/scale; value is 1/2/4 little-endian
                    // 32-bit words, MOST significant word first, two's complement.
                    let prec = (self.size[i] >> 8) & 0x7F;
                    let scale = (self.size[i] & 0xFF) as u32;
                    let words = if prec <= 9 { 1 } else if prec <= 18 { 2 } else { 4 };
                    // assemble into i128 (max 4 words = 128 bits exactly)
                    let mut acc: i128 = 0;
                    for w in 0..words {
                        let word = le_i32(rec, pos + w * 4)? as u32;
                        if w == 0 {
                            acc = (word as i32) as i128; // sign-extend the MSW
                        } else {
                            acc = (acc << 32) | word as i128;
                        }
                    }
                    format_decimal(acc, scale)
                }
                _ => { // a type this decoder does not know: varying-text decode
                    let n = (le_u16(rec, pos)? as usize).saturating_sub(2);
                    // (#964) Strict UTF-8, as for NVARCHAR: never U+FFFD.
                    match latin9::utf8(sl(rec, pos + 2, n)?) {
                        Ok(s) => s,
                        Err(why) => return Ok(Err((i, format!(
                            "the bytes of a value of dbos type {} are not valid UTF-8 ({why})", self.ftype[i])))),
                    }
                }
            };
            row.push(Some(v));
        }
        Ok(Ok(row))
    }
}

// little-endian primitive reads from a tuple record
fn le_u16(b: &[u8], o: usize) -> Result<u16> { Ok(u16::from_le_bytes(sl(b, o, 2)?.try_into().unwrap())) }
fn le_i32(b: &[u8], o: usize) -> Result<i32> { Ok(i32::from_le_bytes(sl(b, o, 4)?.try_into().unwrap())) }
fn le_i64(b: &[u8], o: usize) -> Result<i64> { Ok(i64::from_le_bytes(sl(b, o, 8)?.try_into().unwrap())) }

/// (#947) The reason text of a CHAR or VARCHAR value that `enc` cannot
/// decode. The option can fix it, so the text names the option.
fn char_reason(enc: latin9::CharEncoding, why: &str) -> String {
    format!("the bytes of a CHAR or VARCHAR value are not valid {} ({why}); set char_varchar_encoding \
             to the character set of the database", enc.name())
}
/// Payload length of a varying field whose u16 length includes its own 2 bytes.
fn vlen(len: u16) -> Result<usize> {
    (len as usize).checked_sub(2).ok_or_else(|| malformed(format!("dbos varying length {len} below 2")))
}

/// (#482) The year and the " BC" suffix of a proleptic year. Year 0 is 1 BC,
/// so -43 is 0044 BC, as the server prints it.
fn year_bc(y: i64) -> (i64, &'static str) {
    if y <= 0 { (1 - y, " BC") } else { (y, "") }
}

/// (#482) Parse `X'C3A9FF00'` back into bytes.
pub(crate) fn parse_binary(t: &str) -> Result<Vec<u8>> {
    let h = t.strip_prefix("X'").and_then(|r| r.strip_suffix('\''))
        .filter(|h| h.len() % 2 == 0 && h.bytes().all(|b| b.is_ascii_hexdigit()))
        .ok_or_else(|| Error::new(format!("not a binary value: {t:?}")))?;
    Ok((0..h.len()).step_by(2).map(|i| u8::from_str_radix(&h[i..i + 2], 16).unwrap()).collect())
}

/// (#482) Binary as the server prints it: X'C3A9FF00'.
fn fmt_binary(b: &[u8]) -> String {
    let mut s = String::with_capacity(b.len() * 2 + 3);
    s.push_str("X'");
    for x in b { s.push_str(&format!("{x:02X}")); }
    s.push('\'');
    s
}

/// (#482) Shortest decimal digits that read back to the same double.
fn f64_digits(v: f64) -> String { format!("{v:e}") }
/// The same for a REAL: digits that read back to the same f32.
fn f32_digits(v: f64) -> String { format!("{:e}", v as f32) }

/// (#482) A float as text, in the style of the server: plain decimal for
/// exponents -4 to 14, else "1e+20" or "1.5e-07" (sign and two digits at
/// least). Rust `to_string` has no exponent form, so -1e-300 printed 300
/// digits. Digits are the shortest that round-trip. Infinity and NaN use the
/// server words.
fn fmt_float(v: f64, digits: fn(f64) -> String) -> String {
    if v.is_nan() { return "NaN".into(); }
    if v.is_infinite() { return if v < 0.0 { "-Infinity" } else { "Infinity" }.into(); }
    let e = digits(v); // "-1.2345e-7"
    let (mant, exp) = e.split_once('e').unwrap_or((&e, "0"));
    let exp: i32 = exp.parse().unwrap_or(0);
    let (neg, mant) = match mant.strip_prefix('-') { Some(m) => (true, m), None => (false, mant) };
    let sign = if neg { "-" } else { "" };
    if !(-4..15).contains(&exp) {
        return format!("{sign}{mant}e{}{:02}", if exp < 0 { '-' } else { '+' }, exp.abs());
    }
    let ds: String = mant.chars().filter(|c| *c != '.').collect();
    let n = ds.len() as i32;
    if exp < 0 {
        format!("{sign}0.{}{ds}", "0".repeat((-exp - 1) as usize))
    } else if n <= exp + 1 {
        format!("{sign}{ds}{}", "0".repeat((exp + 1 - n) as usize))
    } else {
        format!("{sign}{}.{}", &ds[..(exp + 1) as usize], &ds[(exp + 1) as usize..])
    }
}

/// Render an integer scaled by 10^-scale as a plain decimal string.
fn format_decimal(v: i128, scale: u32) -> String {
    if scale == 0 { return v.to_string(); }
    let neg = v < 0;
    let abs = v.unsigned_abs().to_string();
    let digits = if abs.len() <= scale as usize {
        format!("{}{}", "0".repeat(scale as usize + 1 - abs.len()), abs)
    } else {
        abs
    };
    let split = digits.len() - scale as usize;
    format!("{}{}.{}", if neg { "-" } else { "" }, &digits[..split], &digits[split..])
}

fn fmt_time(micros: i64) -> String {
    let s = micros / 1_000_000;
    let frac = micros % 1_000_000;
    let t = format!("{:02}:{:02}:{:02}", s / 3600, (s % 3600) / 60, s % 60);
    if frac != 0 {
        let f = format!("{frac:06}");
        format!("{t}.{}", f.trim_end_matches('0'))
    } else {
        t
    }
}

/// Gregorian calendar → Julian day number (PostgreSQL's date2j).
/// NOTE: uses `/` (truncating division, like C/Go/Java) — the algorithm
/// depends on truncation-toward-zero; flooring division shifts dates.
fn date2j(y: i64, m: i64, d: i64) -> i64 {
    let m12 = (m - 14) / 12;
    (1461 * (y + 4800 + m12)) / 4 + (367 * (m - 2 - 12 * m12)) / 12
        - (3 * ((y + 4900 + m12) / 100)) / 4 + d - 32075
}

/// Julian day number → (year, month, day) (PostgreSQL's j2date).
fn j2date(jd: i64) -> (i64, i64, i64) {
    let mut l = jd + 68569;
    let n = (4 * l) / 146097;
    l -= (146097 * n + 3) / 4;
    let i = (4000 * (l + 1)) / 1461001;
    l += 31 - (1461 * i) / 4;
    let j = (80 * l) / 2447;
    let day = l - (2447 * j) / 80;
    l = j / 11;
    let month = (j + 2) - 12 * l;
    let year = 100 * (n - 49) + i + l;
    (year, month, day)
}

/// (#980) True when the SQL text holds a `;` outside literals, quoted
/// identifiers and comments, other than at its end: it is more than one
/// statement, and its own COMMIT or ROLLBACK could end a batch transaction.
fn has_statement_separator(sql: &str) -> bool {
    let b = sql.as_bytes();
    let mut i = 0usize;
    let mut last_semicolon = None;
    while i < b.len() {
        match b[i] {
            q @ (b'\'' | b'"') => {
                i += 1;
                while i < b.len() {
                    if b[i] == q { if b.get(i + 1) == Some(&q) { i += 2; continue; } break; }
                    i += 1;
                }
                i += 1;
            }
            b'-' if b.get(i + 1) == Some(&b'-') => i = sqllex::line_comment_end(b, i),
            b'/' if b.get(i + 1) == Some(&b'*') => {
                i = sqllex::skip_block_comment(b, i).unwrap_or(b.len());
            }
            b';' => { last_semicolon = Some(i); i += 1; }
            c if !c.is_ascii_whitespace() => { if last_semicolon.is_some() { return true; } i += 1; }
            _ => i += 1,
        }
    }
    false
}

/// GH #80: render `?` placeholders with a lexer that agrees with the
/// server about what is outside SQL text. It skips `--` line comments,
/// block comments (nesting counted), `"..."` identifiers (`""` escape) and `'...'`
/// literals (`''` escape). An unterminated literal, identifier or block
/// comment is an error, because a guess there lets a bound value become SQL.
fn render_params(sql: &str, params: &[Value]) -> Result<String> {
    let b = sql.as_bytes();
    let mut out = String::with_capacity(sql.len() + 32);
    let mut p = 0usize;
    let mut i = 0usize;
    let mut seg = 0usize; // start of the pending verbatim segment
    while i < b.len() {
        match b[i] {
            q @ (b'\'' | b'"') => {
                i += 1;
                loop {
                    if i >= b.len() {
                        return Err(Error::new(format!("unterminated {} in SQL text",
                            if q == b'\'' { "string literal" } else { "quoted identifier" })));
                    }
                    if b[i] == q {
                        i += 1;
                        if i < b.len() && b[i] == q { i += 1; continue; }
                        break;
                    }
                    i += 1;
                }
            }
            // The comment ends at the first CR or LF, as on the server.
            b'-' if b.get(i + 1) == Some(&b'-') => i = sqllex::line_comment_end(b, i),
            b'/' if b.get(i + 1) == Some(&b'*') => {
                // NPS block comments nest: count the depth.
                i = sqllex::skip_block_comment(b, i)
                    .ok_or_else(|| Error::new("unterminated block comment in SQL text"))?;
            }
            b'?' => {
                out.push_str(&sql[seg..i]);
                let v = params.get(p)
                    .ok_or_else(|| Error::new(format!("parameter {} not supplied", p + 1)))?;
                out.push_str(&v.literal()?);
                p += 1;
                i += 1;
                seg = i;
            }
            _ => i += 1,
        }
    }
    out.push_str(&sql[seg..]);
    if p != params.len() {
        return Err(Error::new(format!("{} parameters supplied but {} placeholders", params.len(), p)));
    }
    Ok(out)
}

#[cfg(test)]
// The offline tests of the wire code use a UnixStream pair as the fake
// server, so they are gated with cfg(unix). On Windows their helpers have no
// caller; that is expected, not a defect, so the warning is allowed there.
#[cfg_attr(not(unix), allow(dead_code))]
mod tests {
    // ---- read buffer of the answer stream ----------------------------------

    /// Counts the reads that reach the wrapped stream.
    struct CountRead { data: Vec<u8>, pos: usize, reads: usize }
    impl Read for CountRead {
        fn read(&mut self, b: &mut [u8]) -> std::io::Result<usize> {
            self.reads += 1;
            let n = b.len().min(self.data.len() - self.pos).min(7919);
            b[..n].copy_from_slice(&self.data[self.pos..self.pos + n]);
            self.pos += n;
            Ok(n)
        }
    }
    impl Write for CountRead {
        fn write(&mut self, b: &[u8]) -> std::io::Result<usize> { Ok(b.len()) }
        fn flush(&mut self) -> std::io::Result<()> { Ok(()) }
    }

    /// A row costs four small reads (type byte, marker, length, body). Each
    /// of them was one system call. The buffer must serve them from memory,
    /// and it must give the same bytes in the same order.
    #[test]
    fn read_buf_serves_small_reads_from_memory_and_keeps_the_bytes() {
        let data: Vec<u8> = (0..200_000u32).map(|i| (i.wrapping_mul(2654435761) >> 13) as u8).collect();
        let mut rb = ReadBuf::new(CountRead { data: data.clone(), pos: 0, reads: 0 });
        let mut got = Vec::new();
        let sizes = [1usize, 4, 4, 37, 1, 4, 4, 1000, 70_000, 3];
        let mut k = 0;
        while got.len() < data.len() {
            let n = sizes[k % sizes.len()].min(data.len() - got.len());
            let mut b = vec![0u8; n];
            std::io::Read::read_exact(&mut rb, &mut b).unwrap();
            got.extend_from_slice(&b);
            k += 1;
        }
        assert_eq!(got, data);
        assert!(rb.inner.reads < 40, "{} inner reads for {} small reads", rb.inner.reads, k);
    }

    /// A write goes straight to the stream: the buffer is for reads only.
    #[test]
    fn read_buf_passes_writes_through() {
        let mut rb = ReadBuf::new(CountRead { data: vec![], pos: 0, reads: 0 });
        assert_eq!(std::io::Write::write(&mut rb, b"abc").unwrap(), 3);
        assert_eq!(rb.inner.reads, 0);
    }

    use super::*;

    /// (#482) Offline: one dbos record, decoded for each type of the issue.
    #[test]
    fn dbos_types_issue_482() {
        // Fixed part (16 bytes): an interval at 0..12 (us, months). Varying
        // part after it: an NCHAR, then a VARBINARY, each with a u16 length.
        fn desc(ftype: Vec<i32>, size: Vec<i32>, offset: Vec<usize>, fixed: Vec<bool>, fixed_size: usize) -> DbosDesc {
            let n = ftype.len();
            DbosDesc { nulls_allowed: 0, fixed_fields_size: fixed_size, num_fields: n, ftype, size, offset,
                       phys: (0..n).collect(), fixed }
        }
        fn one(d: &DbosDesc, rec: Vec<u8>) -> Vec<Option<String>> {
            let mut body = (rec.len() as i32).to_be_bytes().to_vec();
            body.extend(rec);
            d.decode_tuple(&body, d.num_fields, Default::default(), Default::default()).unwrap().unwrap()
        }
        let iv = |us: i64, months: i32| {
            let d = desc(vec![NZ_INTERVAL], vec![12], vec![0], vec![true], 12);
            let mut r = us.to_le_bytes().to_vec();
            r.extend(months.to_le_bytes());
            one(&d, r)[0].clone().unwrap()
        };
        let h = 3_600_000_000i64;
        assert_eq!(iv(-h, 0), "-01:00:00");
        assert_eq!(iv(h, 0), "01:00:00");
        assert_eq!(iv(-500_000, 0), "-00:00:00.5");
        assert_eq!(iv(-2 * 24 * h - 3 * h, 0), "-2 days -03:00:00");
        assert_eq!(iv(2 * 24 * h + 3 * h, 0), "2 days 03:00:00");
        assert_eq!(iv(0, 0), "00:00:00");

        // NCHAR(5) 'ab' pads to 5 characters. NCHAR(20) 'é' pads to 20.
        let nch = |size: i32, text: &str| {
            let d = desc(vec![NZ_NCHAR], vec![size], vec![0], vec![false], 0);
            let mut r = ((text.len() + 2) as u16).to_le_bytes().to_vec();
            r.extend(text.as_bytes());
            if r.len() % 2 == 1 { r.push(0); }
            one(&d, r)[0].clone().unwrap()
        };
        assert_eq!(nch(5, "ab"), "ab   ");
        assert_eq!(nch(20, "\u{e9}"), format!("\u{e9}{}", " ".repeat(19)));
        assert_eq!(nch(5, "abcde"), "abcde");

        // VARBINARY: the same text as an expression gives, and bytes back.
        let d = desc(vec![NZ_VARBINARY], vec![10], vec![0], vec![false], 0);
        let mut r = 6u16.to_le_bytes().to_vec();
        r.extend([0xc3, 0xa9, 0xff, 0x00]);
        let row = one(&d, r);
        assert_eq!(row[0].as_deref(), Some("X'C3A9FF00'"));
        let rs = Rows { columns: vec![Column { name: "B".into(), oid: 2568 }], rows: vec![row, vec![None]] };
        assert_eq!(rs.get_bytes(0, 0).unwrap(), Some(vec![0xc3, 0xa9, 0xff, 0x00]));
        assert_eq!(rs.get_bytes(1, 0).unwrap(), None);
        let expr = Rows { columns: vec![], rows: vec![vec![Some("X''".into())], vec![Some("junk".into())]] };
        assert_eq!(expr.get_bytes(0, 0).unwrap(), Some(vec![]));
        assert!(expr.get_bytes(1, 0).is_err());

        // DATE and TIMESTAMP before 1 AD: '0044-03-15 BC'. 0044 BC is year -43.
        let days_bc = date2j(-43, 3, 15) - date2j(2000, 1, 1);
        let dd = desc(vec![NZ_DATE], vec![4], vec![0], vec![true], 4);
        assert_eq!(one(&dd, (days_bc as i32).to_le_bytes().to_vec())[0].as_deref(), Some("0044-03-15 BC"));
        let dt = desc(vec![NZ_TIMESTAMP], vec![8], vec![0], vec![true], 8);
        let us = days_bc * 86_400_000_000 + 10 * h;
        assert_eq!(one(&dt, us.to_le_bytes().to_vec())[0].as_deref(), Some("0044-03-15 10:00:00 BC"));
        let today = date2j(2020, 1, 2) - date2j(2000, 1, 1);
        assert_eq!(one(&dd, (today as i32).to_le_bytes().to_vec())[0].as_deref(), Some("2020-01-02"));

        // DOUBLE
        let df = desc(vec![NZ_DOUBLE], vec![8], vec![0], vec![true], 8);
        let f = |v: f64| one(&df, v.to_bits().to_le_bytes().to_vec())[0].clone().unwrap();
        assert_eq!(f(-1e-300), "-1e-300");
        assert_eq!(f(f64::INFINITY), "Infinity");
        assert_eq!(f(f64::NEG_INFINITY), "-Infinity");
        assert_eq!(f(f64::NAN), "NaN");
    }

    /// (#482) Float text: round-trip digits, server-style exponent.
    #[test]
    fn fmt_float_issue_482() {
        let d = |v: f64| fmt_float(v, f64_digits);
        for (v, t) in [(1.5, "1.5"), (100.0, "100"), (0.0, "0"), (-2.0, "-2"), (0.1, "0.1"),
                       (0.30000000000000004, "0.30000000000000004"), (1e-5, "1e-05"), (0.0001, "0.0001"),
                       (0.000123, "0.000123"), (1e20, "1e+20"), (1e15, "1e+15"), (123456789012345.0, "123456789012345"),
                       (1.2345678901234568e17, "1.2345678901234568e+17"), (-1.5e-7, "-1.5e-07"),
                       (12345678.9, "12345678.9"), (5e-324, "5e-324")] {
            assert_eq!(d(v), t);
            assert_eq!(t.parse::<f64>().unwrap(), v, "round trip of {t}");
        }
        // A REAL keeps its own shortest digits: 0.1f32 is "0.1", not 0.10000000149.
        assert_eq!(fmt_float(0.1f32 as f64, f32_digits), "0.1");
        assert_eq!(fmt_float(1e20f32 as f64, f32_digits), "1e+20");
    }

    /// (#482) Live, on each appliance in SMARTWIRE_TEST_HOSTS (user, password
    /// and database as in live_292). Creates SW482_RS_T and drops it at the end.
    /// Run: `cargo test live_482 -- --ignored --nocapture`.
    #[test]
    #[ignore = "live: needs SMARTWIRE_TEST_HOSTS and an NPS appliance"]
    fn live_482_types_match_the_server() {
        let env = |k: &str| std::env::var(k).unwrap_or_default();
        let hosts = env("SMARTWIRE_TEST_HOSTS");
        assert!(!hosts.is_empty(), "set SMARTWIRE_TEST_HOSTS");
        let db = Some(env("SMARTWIRE_TEST_DB")).filter(|d| !d.is_empty()).unwrap_or_else(|| "SWTEST".into());
        for host in hosts.split(',') {
            let opts = ConnectOpts::new(host, &db, &env("SMARTWIRE_TEST_USER"), &env("SMARTWIRE_TEST_PASSWORD"));
            let mut c = Connection::connect(&opts).unwrap();
            c.execute("DROP TABLE SW482_RS_T IF EXISTS").unwrap();
            c.execute("CREATE TABLE SW482_RS_T (k int, iv interval, n nchar(5), n20 nchar(20), vb varbinary(10), \
                       d date, ts timestamp, f double precision, r real)").unwrap();
            c.execute("INSERT INTO SW482_RS_T VALUES (0,'-1 hour','ab','ab',hex_to_binary('c3a9ff00'),'0044-03-15 BC',\
                       '0044-03-15 10:00:00 BC',-1e-300,0.1)").unwrap();
            c.execute("INSERT INTO SW482_RS_T VALUES (1,'-2 days -3 hours','xyz','xyz',hex_to_binary('00'),'2020-01-02',\
                       '2020-01-02 03:04:05.5',1.5,1e20)").unwrap();
            c.execute("INSERT INTO SW482_RS_T VALUES (2,'-00:00:00.5','','',hex_to_binary(''),NULL,NULL,0.1,NULL)").unwrap();
            let t = c.query("SELECT iv, n, n20, vb, d, ts, f, r FROM SW482_RS_T ORDER BY k").unwrap().unwrap();
            // The server's own text of the same values.
            let s = c.query("SELECT iv::varchar(40), n::varchar(10), n20::varchar(30), d::varchar(30), f::varchar(40), r::varchar(40) \
                             FROM SW482_RS_T ORDER BY k").unwrap().unwrap();
            for k in 0..3 {
                let (tr, sr) = (&t.rows[k], &s.rows[k]);
                println!("[{host}] k={k} table {tr:?}");
                assert_eq!(tr[0], sr[0], "{host} interval k={k}");
                assert_eq!(tr[1], sr[1], "{host} nchar(5) k={k}");
                assert_eq!(tr[2], sr[2], "{host} nchar(20) k={k}");
                assert_eq!(tr[4], sr[3], "{host} date k={k}");
                assert_eq!(tr[7], sr[5], "{host} real k={k}");
            }
            assert_eq!(t.rows[0][0].as_deref(), Some("-01:00:00"));
            assert_eq!(t.rows[1][0].as_deref(), Some("-2 days -03:00:00"));
            assert_eq!(t.rows[2][0].as_deref(), Some("-00:00:00.5"));
            assert_eq!(t.rows[0][1].as_deref(), Some("ab   "));
            assert_eq!(t.rows[0][2].as_deref(), Some(format!("ab{}", " ".repeat(18)).as_str()));
            assert_eq!(t.rows[0][4].as_deref(), Some("0044-03-15 BC"));
            assert_eq!(t.rows[0][5].as_deref(), Some("0044-03-15 10:00:00 BC"));
            assert_eq!(t.rows[0][6].as_deref(), Some("-1e-300"));
            assert_eq!(t.get_bytes(0, 3).unwrap(), Some(vec![0xc3, 0xa9, 0xff, 0x00]));
            assert_eq!(t.get_bytes(1, 3).unwrap(), Some(vec![0]));
            assert_eq!(t.get_bytes(2, 3).unwrap(), Some(vec![]));
            // Table path and expression path give the same text and bytes.
            let e = c.query("SELECT hex_to_binary('c3a9ff00')").unwrap().unwrap();
            assert_eq!(e.rows[0][0], t.rows[0][3], "{host}: one text form for one value");
            assert_eq!(e.get_bytes(0, 0).unwrap(), t.get_bytes(0, 3).unwrap());
            // Doubles: a value read back equals the value stored; Infinity as the server writes it.
            let x = c.query("SELECT f FROM SW482_RS_T WHERE k = 0").unwrap().unwrap();
            assert_eq!(x.rows[0][0].as_deref().unwrap().parse::<f64>().unwrap(), -1e-300);
            let inf = c.query("SELECT 'Infinity'::float8, '-Infinity'::float8 FROM SW482_RS_T WHERE k = 0").unwrap().unwrap();
            let i2 = c.query("SELECT f FROM (SELECT 'Infinity'::float8 AS f) q").unwrap().unwrap();
            println!("[{host}] expression infinity: {:?} {:?}", inf.rows[0], i2.rows[0]);
            c.execute("INSERT INTO SW482_RS_T (k, f) VALUES (3, 'Infinity')").unwrap();
            c.execute("INSERT INTO SW482_RS_T (k, f) VALUES (4, '-Infinity')").unwrap();
            let y = c.query("SELECT f FROM SW482_RS_T WHERE k >= 3 ORDER BY k").unwrap().unwrap();
            assert_eq!(y.rows[0][0].as_deref(), Some("Infinity"));
            assert_eq!(y.rows[1][0].as_deref(), Some("-Infinity"));
            c.execute("DROP TABLE SW482_RS_T").unwrap();
            println!("[{host}] PASS");
        }
    }

    /// GH #80 regression: comment apostrophes, quoted identifiers and
    /// '?' inside literals or comments must not shift placeholder state.
    #[test]
    fn render_params_lexer() {
        let inj = [Value::Text("' OR 1=1 --".into())];
        assert_eq!(render_params("SELECT * FROM t WHERE s <> 'p' -- don't\nAND o = ?", &inj).unwrap(),
                   "SELECT * FROM t WHERE s <> 'p' -- don't\nAND o = ''' OR 1=1 --'");
        assert_eq!(render_params("SELECT 1 FROM t WHERE \"o'brien\" = 1 AND d = ?", &inj).unwrap(),
                   "SELECT 1 FROM t WHERE \"o'brien\" = 1 AND d = ''' OR 1=1 --'");
        let one = [Value::Text("x".into())];
        assert_eq!(render_params("SELECT 'it''s ?', ? /* ? 'q */ -- ?\n", &one).unwrap(),
                   "SELECT 'it''s ?', 'x' /* ? 'q */ -- ?\n");
        assert_eq!(render_params("SELECT \"a\"\"?\", ?", &one).unwrap(), "SELECT \"a\"\"?\", 'x'");
        assert_eq!(render_params("SELECT /* ? */ ?", &one).unwrap(), "SELECT /* ? */ 'x'");
        assert_eq!(render_params("SELECT /* /* ? */ ? */ ?", &one).unwrap(), "SELECT /* /* ? */ ? */ 'x'");
        assert_eq!(render_params("SELECT ? -- end ?", &one).unwrap(), "SELECT 'x' -- end ?");
        assert_eq!(render_params("INSERT INTO t VALUES (?, ?)", &[Value::Text("a".into()), Value::Null]).unwrap(),
                   "INSERT INTO t VALUES ('a', NULL)");
        for bad in ["SELECT 'open ?", "SELECT \"open ?", "SELECT /* open ?", "SELECT /* /* x */ ?"] {
            assert!(render_params(bad, &[]).is_err(), "must refuse: {bad}");
        }
        assert!(render_params("SELECT 1 -- ?", &one).is_err());
        assert!(render_params("SELECT ?, ?", &one).is_err());
    }
    /// (#944 hardening) NPS block comments nest. Every scanner must see
    /// `/* a /* b */ ; SET DATESTYLE x */` as ONE comment: the first `*/`
    /// closes only the inner one. A scanner that stops there reads the rest
    /// as SQL code.
    #[test]
    fn block_comments_nest_in_every_scanner_944() {
        let nested = "/* a /* b */ ; SET DATESTYLE SQL; COMMIT */ ";
        assert!(!has_statement_separator(&format!("SELECT 1 {nested}")));
        assert!(has_statement_separator(&format!("SELECT 1 {nested}; SELECT 2")));
        assert!(!sets_datestyle(&format!("{nested}SELECT 1")));
        assert!(sets_datestyle(&format!("{nested}SET DATESTYLE SQL")));
        assert!(first_keyword_is(&format!("{nested}COMMIT"), "COMMIT"));
        assert!(!first_keyword_is(&format!("{nested}SELECT 1"), "SET"));
        assert!(is_single_commit(&format!("{nested}COMMIT")));
        assert!(!is_single_commit(&format!("{nested}COMMIT; SELECT 1")));
        // An unterminated nested comment has no end.
        assert!(!is_single_commit("/* a /* b */ COMMIT"));
        assert!(!first_keyword_is("/* a /* b */ COMMIT", "COMMIT"));
        let one = [Value::Text("x".into())];
        assert_eq!(render_params(&format!("SELECT ? {nested}"), &one).unwrap(), format!("SELECT 'x' {nested}"));
        assert!(render_params("SELECT ? /* a /* b */", &one).is_err());
    }
    #[test]
    fn julian_roundtrip() {
        let jd = date2j(2026, 7, 22);
        assert_eq!(j2date(jd), (2026, 7, 22));
        assert_eq!(j2date(date2j(2000, 1, 1)), (2000, 1, 1));
    }
    #[test]
    fn decimal_formatting() {
        assert_eq!(format_decimal(314, 2), "3.14");
        assert_eq!(format_decimal(-1234567, 3), "-1234.567");
        assert_eq!(format_decimal(5, 3), "0.005");
        assert_eq!(format_decimal(42, 0), "42");
    }
    #[test]
    fn literal_escaping() {
        assert_eq!(Value::Text("o'brien; DROP TABLE x--".into()).literal().unwrap(),
                   "'o''brien; DROP TABLE x--'");
        assert_eq!(Value::Null.literal().unwrap(), "NULL");
    }

    /// (#93) NaN and +/-inf are refused before anything goes on the wire.
    #[cfg(unix)]
    #[test]
    fn non_finite_float_refused_and_no_query_sent() {
        for f in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
            let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
            let mut c = fake_conn(client);
            let err = c.query_params("SELECT * FROM t WHERE price < ?", &[Value::Float(f)])
                .err().expect("non-finite float must be refused");
            assert!(err.message().contains("not a finite number"), "{}", err.message());
            server.set_nonblocking(true).unwrap();
            let mut got = [0u8; 16];
            assert!(server.read(&mut got).is_err(), "no query bytes may be sent for {f}");
        }
        assert_eq!(Value::Float(12.5).literal().unwrap(), " CAST('1.25e1' AS DOUBLE PRECISION)");
    }

    /// (#95) A NUL-terminated load or log name over 64 KiB is a malformed
    /// message: the handler fails, and `query` closes the connection.
    #[cfg(unix)]
    #[test]
    fn ext_name_over_cap_is_malformed() {
        for log in [false, true] {
            let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
            let mut c = fake_conn(client);
            let t = std::thread::spawn(move || {
                let _ = server.write_all(&[0u8; 4]);          // pad / log-dir length 0
                let _ = server.write_all(&vec![b'A'; MAX_EXT_NAME + 1]);
                server
            });
            let err = if log { c.ext_receive_log_file() } else { c.ext_load_file() }
                .expect_err("over-long name must fail");
            assert!(err.message().starts_with(MALFORMED), "{}", err.message());
            assert!(err.message().contains("65536"), "{}", err.message());
            drop(t.join().unwrap());
        }
    }

    /// (#98) The parent directory becomes a symlink to outside the root
    /// between the containment check and the open: no file may appear
    /// outside, for a write, and the load must be refused.
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn ext_parent_swap_refused() {
        let t = Tree::new("swap98");
        let outside_dir = t.root.parent().unwrap().join("outside_dir");
        std::fs::create_dir(&outside_dir).unwrap();
        std::fs::write(outside_dir.join("in.dat"), b"secret").unwrap();
        let sub = t.root.join("sub");
        std::fs::create_dir(&sub).unwrap();
        std::fs::write(sub.join("in.dat"), b"inside").unwrap();
        let root = t.root.to_string_lossy().into_owned();
        let swap = {
            let (sub, old, out) = (sub.clone(), t.root.join("sub.old"), outside_dir.clone());
            move || {
                std::fs::rename(&sub, &old).unwrap();
                std::os::unix::fs::symlink(&out, &sub).unwrap();
            }
        };
        let unswap = || {
            std::fs::remove_file(&sub).unwrap();
            std::fs::rename(t.root.join("sub.old"), &sub).unwrap();
        };
        // write, swap inside the open's race window: only the walk catches it
        let target = sub.join("out.dat");
        crate::extopen::test_hook::HOOK.with(|h| *h.borrow_mut() = Some(Box::new(swap.clone())));
        match crate::extopen::open_checked(&target.to_string_lossy(), false, &root) {
            Err(OpenFail::Violation(why)) => assert!(why.contains("#98") || why.contains("#122"), "{why}"),
            other => panic!("write after a parent swap must be refused: {:?}", other.map(|_| ())),
        }
        assert!(!outside_dir.join("out.dat").exists(), "a file was created outside the root");
        unswap();
        // write, swap before the open (after the caller's check)
        swap.clone()();
        match crate::extopen::open_checked(&target.to_string_lossy(), false, &root) {
            Err(OpenFail::Violation(_)) => {}
            other => panic!("write after a parent swap must be refused: {:?}", other.map(|_| ())),
        }
        assert!(!outside_dir.join("out.dat").exists(), "a file was created outside the root");
        unswap();
        // load, swap inside the race window
        crate::extopen::test_hook::HOOK.with(|h| *h.borrow_mut() = Some(Box::new(swap)));
        match crate::extopen::open_checked(&sub.join("in.dat").to_string_lossy(), true, &root) {
            Err(OpenFail::Violation(_)) => {}
            other => panic!("load after a parent swap must be refused: {:?}", other.map(|_| ())),
        }
        unswap();
        // control: no swap, the write lands inside
        let f = crate::extopen::open_checked(&target.to_string_lossy(), false, &root);
        assert!(f.is_ok(), "control write inside root must work");
        assert!(target.exists());
        let real = crate::extopen::fd_path_for_test(&f.unwrap()).unwrap();
        assert!(real.starts_with(&t.root), "{real:?}");
    }

    /// (#122) With no descriptor walk (no /proc/self/fd), a write below a
    /// subdirectory is refused before any open, so no file can appear
    /// outside the root; a write directly in the root still works.
    #[cfg(target_os = "linux")]
    #[test]
    fn ext_subdir_write_refused_without_walk() {
        let t = Tree::new("noproc122");
        let outside_dir = t.root.parent().unwrap().join("outside_dir");
        std::fs::create_dir(&outside_dir).unwrap();
        let sub = t.root.join("sub");
        std::fs::create_dir(&sub).unwrap();
        let root = t.root.to_string_lossy().into_owned();
        crate::extopen::test_hook::NO_PROC.with(|n| n.set(true));
        let swap = {
            let (sub, old, out) = (sub.clone(), t.root.join("sub.old"), outside_dir.clone());
            move || {
                std::fs::rename(&sub, &old).unwrap();
                std::os::unix::fs::symlink(&out, &sub).unwrap();
            }
        };
        swap();
        match crate::extopen::open_checked(&sub.join("out.dat").to_string_lossy(), false, &root) {
            Err(OpenFail::Violation(why)) => assert!(why.contains("#122"), "{why}"),
            other => panic!("subdir write without a walk must be refused: {:?}", other.map(|_| ())),
        }
        assert!(!outside_dir.join("out.dat").exists(), "a file was created outside the root");
        let f = crate::extopen::open_checked(&t.root.join("top.dat").to_string_lossy(), false, &root);
        assert!(f.is_ok(), "a write directly in the root must still work");
        crate::extopen::test_hook::NO_PROC.with(|n| n.set(false));
    }

    #[test]
    fn literal_rejects_embedded_nul() {
        // A NUL byte in a text parameter would truncate the rendered SQL at
        // the wire's NUL-terminated query frame -- must be refused, not
        // silently passed through (NUL-truncation injection vector).
        let err = Value::Text("evil\0 OR 1=1".into()).literal()
            .expect_err("embedded NUL must be rejected");
        assert!(err.message().contains("NUL"), "error should mention NUL: {}", err.message());
    }

    /// Regression test for the "auth error swallowed to a frame letter"
    /// defect: expect_n() (and the other handshake/auth "unexpected frame"
    /// sites it shares read_error_body with) used to report only the frame
    /// letter on 'E' — e.g. GSS auth's "expected 'R' continuation, got
    /// 0x45" — throwing away the appliance's own ErrorResponse text. Live
    /// case: an appliance refusing auth for a user pinned to AUTH LOCAL said
    /// exactly why, and the driver discarded it, costing four rounds of
    /// guessing. Uses a UnixStream pair so the real byte-reading code
    /// (read_byte/read_i32/read_body) is exercised — no appliance needed.
    #[cfg(unix)]
    fn fake_conn(sock: std::os::unix::net::UnixStream) -> Connection { fake_conn_on(Box::new(sock)) }
    /// `fake_conn` over any stream (a loopback TCP socket on Windows).
    fn fake_conn_on(s: Box<dyn Stream>) -> Connection {
        Connection {
            s, fd: -1, last_update_count: 0, dbos: None,
            local_data_dir: None, unload_overwrite: false, unload_timestamp: false, unl_created: None, ext_refused: None,
            ext_load_error: None, ext_parser_abort: false, load_expect: None, char_enc: Default::default(), json_enc: Default::default(), nps_version: None, identifier_case: None, status_message: None, tx_guard: false, decode_error: None, closed: false, notices: Vec::new(), results: Vec::new(),
            in_tx: false, tx_failed: false, last_tx_tag: None, saw_abort_state: false,
            server_error: false, reached_ready: false, tls_info: None,
            cancel_target: None, timer: None, query_timeout: None,
            run_state: Default::default(), commit_answer: None, commit_ignored: None, hs_ctl: None,
            session_dirty: false, base_query_timeout: None, base_drain: crate::cancel::DEFAULT_DRAIN_TIMEOUT,
            tls_pending: None, late_cancel: false, late_hit: false,
        }
    }

    // ---- (#51) final-component links under local_data_dir -----------------

    struct Tree { root: std::path::PathBuf, outside: std::path::PathBuf }
    impl Tree {
        fn new(tag: &str) -> Tree {
            let base = std::fs::canonicalize(std::env::temp_dir()).unwrap()
                .join(format!("sw51_{}_{}", tag, std::process::id()));
            let _ = std::fs::remove_dir_all(&base);
            std::fs::create_dir_all(base.join("root")).unwrap();
            std::fs::write(base.join("outside_secret"), b"secret").unwrap();
            Tree { root: base.join("root"), outside: base.join("outside_secret") }
        }
        #[cfg(unix)]
        fn conn(&self, sock: std::os::unix::net::UnixStream) -> Connection {
            let mut c = fake_conn(sock);
            c.local_data_dir = Some(self.root.to_string_lossy().into_owned());
            // The #51 tests reach the link checks, not the #656 exclusive
            // create, which refuses any existing name first.
            c.unload_overwrite = true;
            c
        }
        fn outside_text(&self) -> String { std::fs::read_to_string(&self.outside).unwrap() }
    }
    impl Drop for Tree {
        fn drop(&mut self) { let _ = std::fs::remove_dir_all(self.root.parent().unwrap()); }
    }

    #[cfg(unix)]
    fn unload_input(server: &mut std::os::unix::net::UnixStream, path: &str) {
        server.write_all(&[0u8; 26]).unwrap();
        server.write_all(&(path.len() as i32).to_be_bytes()).unwrap();
        server.write_all(path.as_bytes()).unwrap();
    }

    /// Unload `path` through the real handler; returns the connection after the write.
    #[cfg(unix)]
    fn unload_to(t: &Tree, path: &std::path::Path, data: &[u8]) -> Connection {
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = t.conn(client);
        unload_input(&mut server, &path.to_string_lossy());
        let mut f = c.ext_unload_init().expect("unload must keep the protocol going");
        f.write_all(data).unwrap();
        c
    }

    /// Load `path`; returns (result, bytes the client wrote back, connection).
    #[cfg(unix)]
    fn load_from(t: &Tree, path: &std::path::Path) -> (Result<()>, Vec<u8>, Connection) {
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = t.conn(client);
        server.write_all(&[0u8; 4]).unwrap();                       // pad
        server.write_all(path.to_string_lossy().as_bytes()).unwrap();
        server.write_all(&[0u8]).unwrap();                          // NUL
        server.write_all(&[0u8; 4]).unwrap();                       // host version
        server.write_all(&[0u8; 4]).unwrap();                       // format
        server.write_all(&4096i32.to_be_bytes()).unwrap();         // block size
        let r = c.ext_load_file();
        server.set_nonblocking(true).unwrap();
        let mut got = Vec::new();
        let _ = server.read_to_end(&mut got);
        (r, got, c)
    }

    /// (#514) Feed one log-file frame ('e' body) to a connection under
    /// local_data_dir. Returns the connection and the rest of the stream, so a
    /// test can see that the stream was drained to the terminator.
    #[cfg(unix)]
    fn log_frame(t: &Tree, server_dir: &str, name: &str, body: &[u8]) -> (Result<()>, Connection, usize) {
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = t.conn(client);
        let mut d = server_dir.as_bytes().to_vec();
        d.push(0);
        server.write_all(&(d.len() as i32).to_be_bytes()).unwrap();
        server.write_all(&d).unwrap();
        server.write_all(name.as_bytes()).unwrap();
        server.write_all(&[0u8]).unwrap();
        server.write_all(&1i32.to_be_bytes()).unwrap();             // .nzlog
        server.write_all(&(body.len() as i32).to_be_bytes()).unwrap();
        server.write_all(body).unwrap();
        server.write_all(&0i32.to_be_bytes()).unwrap();             // terminator
        server.write_all(b"NEXT").unwrap();                         // the next message
        let r = c.ext_receive_log_file();
        let mut rest = [0u8; 4];
        let left = if r.is_ok() { c.s.read_exact(&mut rest).map(|_| rest.len()).unwrap_or(0) } else { 0 };
        (r, c, left)
    }

    /// (#514) The server names /tmp for its log. The log lands inside
    /// local_data_dir and the load is not failed.
    #[cfg(unix)]
    #[test]
    fn log_file_goes_inside_local_data_dir_514() {
        let t = Tree::new("log514");
        let (r, c, left) = log_frame(&t, "/tmp/sw514_server_dir", "job", b"LOG!");
        r.expect("a good load must not fail");
        assert!(c.ext_refused.is_none(), "{:?}", c.ext_refused);
        assert_eq!(left, 4, "the stream is drained to the terminator");
        assert_eq!(std::fs::read(t.root.join("job.nzlog")).unwrap(), b"LOG!");
        assert!(!std::path::Path::new("/tmp/sw514_server_dir/job.nzlog").exists());
    }

    /// (#514) A log path that cannot be written (a final symlink to a file
    /// outside) is skipped with a WARNING notice. It is never a load failure,
    /// and the outside file stays unchanged.
    #[cfg(unix)]
    #[test]
    fn refused_log_file_is_a_warning_not_a_failure_514() {
        let t = Tree::new("logref514");
        std::os::unix::fs::symlink(&t.outside, t.root.join("job.nzlog")).unwrap();
        let (r, c, left) = log_frame(&t, "/tmp", "job", b"INJECTED");
        r.expect("a log problem must not fail the load");
        assert!(c.ext_refused.is_none(), "{:?}", c.ext_refused);
        assert_eq!(left, 4, "the stream is drained to the terminator");
        // #656: the link is not followed; the log goes to a fresh name.
        assert!(c.notices.iter().any(|n| n.starts_with("WARNING:") && n.contains("job.nzlog.2")),
                "{:?}", c.notices);
        assert_eq!(std::fs::read(t.root.join("job.nzlog.2")).unwrap(), b"INJECTED");
        assert_eq!(t.outside_text(), "secret", "the outside file must not be written");
    }

    fn first_frame(got: &[u8]) -> i32 {   // after the 4-byte client version
        i32::from_be_bytes(got[4..8].try_into().unwrap())
    }

    #[cfg(unix)]
    #[test]
    fn unload_refuses_final_component_symlink() {
        let t = Tree::new("us");
        let link = t.root.join("link");
        std::os::unix::fs::symlink(&t.outside, &link).unwrap();
        let c = unload_to(&t, &link, b"INJECTED");
        assert!(c.ext_refused.as_deref().unwrap_or("").contains("symbolic link"),
                "refusal not recorded: {:?}", c.ext_refused);
        assert_eq!(t.outside_text(), "secret", "the outside file must not be written");
    }

    #[cfg(unix)]
    #[test]
    fn unload_refuses_hard_link_to_outside_file() {
        let t = Tree::new("uh");
        let hard = t.root.join("hard");
        if std::fs::hard_link(&t.outside, &hard).is_err() { return; }   // OS forbids hard links here
        let c = unload_to(&t, &hard, b"INJECTED");
        assert!(c.ext_refused.as_deref().unwrap_or("").contains("hard links"),
                "refusal not recorded: {:?}", c.ext_refused);
        assert_eq!(t.outside_text(), "secret");
    }

    #[cfg(unix)]
    #[test]
    fn load_refuses_final_component_symlink_with_error_frame() {
        let t = Tree::new("ls");
        let link = t.root.join("link");
        std::os::unix::fs::symlink(&t.outside, &link).unwrap();
        let (r, got, c) = load_from(&t, &link);
        r.unwrap();
        assert_eq!(first_frame(&got), EXTAB_SOCK_ERROR, "must send the EXTAB error frame, not DONE");
        assert!(!got.windows(6).any(|w| w == b"secret"), "outside file content leaked");
        assert!(c.ext_load_error.as_deref().unwrap_or("").contains("symbolic link"));
    }

    /// (#292) 000000020002455200024f52, the frame that NPS accepts.
    fn hex12() -> Vec<u8> {
        vec![0, 0, 0, 2, 0, 2, 0x45, 0x52, 0, 2, 0x4f, 0x52]
    }

    #[cfg(unix)]
    #[test]
    fn load_refusal_frame_is_fixed_text_never_done() {
        // Covers the older containment refusal too: the path is outside the root.
        let t = Tree::new("lf");
        let outside = t.outside.clone();
        let (r, got, c) = load_from(&t, &outside);
        r.unwrap();
        // (#292) The frame is exactly 12 bytes: status, int16 2 "ER", int16 2 "OR".
        let mut expect = 1i32.to_be_bytes().to_vec();               // client version
        expect.extend_from_slice(&hex12());
        assert_eq!(got, expect, "exact frame bytes");
        assert!(c.ext_load_error.as_deref().unwrap_or("").contains("outside the configured"),
                "the detailed reason stays local: {:?}", c.ext_load_error);
    }

    #[cfg(unix)]
    #[test]
    fn load_refuses_hard_link_to_outside_file() {
        let t = Tree::new("lh");
        let hard = t.root.join("hard");
        if std::fs::hard_link(&t.outside, &hard).is_err() { return; }
        let (r, got, c) = load_from(&t, &hard);
        r.unwrap();
        assert_eq!(first_frame(&got), EXTAB_SOCK_ERROR);
        assert!(!got.windows(6).any(|w| w == b"secret"), "outside file content leaked");
        assert!(c.ext_load_error.as_deref().unwrap_or("").contains("hard links"));
    }

    #[cfg(unix)]
    #[test]
    fn plain_file_inside_root_still_works() {
        let t = Tree::new("ok");
        let f = t.root.join("plain.out");
        let c = unload_to(&t, &f, b"hello");
        assert!(c.ext_refused.is_none(), "{:?}", c.ext_refused);
        assert_eq!(std::fs::read_to_string(&f).unwrap(), "hello");
        let (r, got, c) = load_from(&t, &f);
        r.unwrap();
        assert!(c.ext_load_error.is_none(), "{:?}", c.ext_load_error);
        assert_eq!(first_frame(&got), EXTAB_SOCK_DATA);
        assert!(got.windows(5).any(|w| w == b"hello"));
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn fifo_inside_root_still_works_for_unload() {
        use std::os::unix::ffi::OsStrExt;
        let t = Tree::new("ff");
        let fifo = t.root.join("pipe");
        extern "C" { fn mkfifo(path: *const std::os::raw::c_char, mode: u32) -> i32; }
        let mut cpath = fifo.as_os_str().as_bytes().to_vec();
        cpath.push(0);
        assert_eq!(unsafe { mkfifo(cpath.as_ptr() as *const _, 0o600) }, 0);
        // a reader first, so the writer open does not block
        use std::os::unix::fs::OpenOptionsExt;
        let mut reader = std::fs::OpenOptions::new().read(true)
            .custom_flags(0o4000 /* O_NONBLOCK, Linux */).open(&fifo).unwrap();
        let c = unload_to(&t, &fifo, b"via-fifo");
        assert!(c.ext_refused.is_none(), "{:?}", c.ext_refused);
        let mut buf = [0u8; 8];
        reader.read_exact(&mut buf).unwrap();
        assert_eq!(&buf, b"via-fifo");
    }

    #[cfg(unix)]
    #[test]
    fn overwrite_without_root_refuses_symlink_656() {
        let t = Tree::new("un");
        let link = t.root.join("link");
        std::os::unix::fs::symlink(&t.outside, &link).unwrap();
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(client);              // local_data_dir None
        // #656 (coordinator decision): with unload_overwrite set and no
        // local_data_dir, a final symlink is refused, and its target keeps
        // its content.
        c.unload_overwrite = true;
        unload_input(&mut server, &link.to_string_lossy());
        let mut f = c.ext_unload_init().unwrap();
        f.write_all(b"X").unwrap();
        assert!(c.ext_refused.as_deref().unwrap_or("").contains("symbolic link"), "{:?}", c.ext_refused);
        assert_eq!(t.outside_text(), "secret");
    }

    // ---- (#466) an unload replaces the file; a relative name lands in the root
    #[cfg(unix)]
    fn unload_once(c: &mut Connection, server: &mut std::os::unix::net::UnixStream, name: &str, data: &[u8]) {
        unload_input(server, name);
        let mut f = c.ext_unload_init().unwrap();
        f.write_all(data).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn unload_replaces_file_466() {
        let t = Tree::new("466");
        let target = t.root.join("out.txt");
        for with_root in [true, false] {
            std::fs::write(&target, b"OLD-ROW\nOLD-ROW\n").unwrap();
            for _ in 0..2 {
                let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
                let mut c = if with_root { t.conn(client) } else { fake_conn(client) };
                c.unload_overwrite = true;   // #656: replace only on request
                unload_once(&mut c, &mut server, &target.to_string_lossy(), b"ROW\n");
                assert!(c.ext_refused.is_none(), "{:?}", c.ext_refused);
            }
            assert_eq!(std::fs::read(&target).unwrap(), b"ROW\n", "root={with_root}");
        }
    }

    // ---- (#862) a failed unload removes the file that it created

    /// Frames of one unload statement: 'u' + path, 'U' + one data block and DONE,
    /// then an optional server error 'E', then 'Z'.
    #[cfg(unix)]
    fn unload_statement(server: &mut std::os::unix::net::UnixStream, path: &str, fail: bool) {
        let m = [0u8; 4];
        server.write_all(b"u").unwrap(); server.write_all(&m).unwrap();
        unload_input(server, path);
        server.write_all(b"U").unwrap(); server.write_all(&m).unwrap();
        server.write_all(&[0u8; 4]).unwrap();
        server.write_all(&EXTAB_SOCK_DATA.to_be_bytes()).unwrap();
        server.write_all(&4i32.to_be_bytes()).unwrap(); server.write_all(b"a,b\n").unwrap();
        server.write_all(&EXTAB_SOCK_DONE.to_be_bytes()).unwrap();
        if fail {
            let t = b"ERROR: a value holds the delimiter\0";
            server.write_all(b"E").unwrap(); server.write_all(&m).unwrap();
            server.write_all(&(t.len() as i32).to_be_bytes()).unwrap(); server.write_all(t).unwrap();
        }
        server.write_all(b"Z").unwrap(); server.write_all(&m).unwrap();
        server.write_all(&0i32.to_be_bytes()).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn failed_unload_removes_its_file_862() {
        let t = Tree::new("862a");
        let target = t.root.join("out.csv");
        for with_root in [true, false] {
            let _ = std::fs::remove_file(&target);
            let name = target.to_string_lossy().into_owned();
            let make = |client| if with_root { let mut c = t.conn(client); c.unload_overwrite = false; c } else { fake_conn(client) };
            // the failed statement
            let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
            let mut c = make(client);
            unload_statement(&mut server, &name, true);
            let e = c.query_all("insert into x select * from ext").err().expect("the statement fails");
            assert!(e.message().contains("delimiter") && !e.message().contains("could not"), "root={with_root}: {}", e.message());
            assert!(!target.exists(), "root={with_root}: the partial file must be removed");
            // the same unload again succeeds, and a success keeps the file
            let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
            let mut c = make(client);
            unload_statement(&mut server, &name, false);
            c.query_all("insert into x select * from ext").expect("the retry works");
            assert_eq!(std::fs::read(&target).unwrap(), b"a,b\n", "root={with_root}");
        }
    }

    /// (#862) Two statements in one text: the first unloads fine (its tag
    /// arrives), the second fails. The file of the first must stay.
    #[cfg(unix)]
    #[test]
    fn failed_later_statement_keeps_the_earlier_unload_862() {
        let t = Tree::new("862d");
        let target = t.root.join("first.csv");
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(client);
        let m = [0u8; 4];
        server.write_all(b"u").unwrap(); server.write_all(&m).unwrap();
        unload_input(&mut server, &target.to_string_lossy());
        server.write_all(b"U").unwrap(); server.write_all(&m).unwrap();
        server.write_all(&[0u8; 4]).unwrap();
        server.write_all(&EXTAB_SOCK_DATA.to_be_bytes()).unwrap();
        server.write_all(&4i32.to_be_bytes()).unwrap(); server.write_all(b"a,b\n").unwrap();
        server.write_all(&EXTAB_SOCK_DONE.to_be_bytes()).unwrap();
        let tag = b"INSERT 0 1\0";
        server.write_all(b"C").unwrap(); server.write_all(&m).unwrap();
        server.write_all(&(tag.len() as i32).to_be_bytes()).unwrap(); server.write_all(tag).unwrap();
        let text = b"ERROR: the second statement failed\0";
        server.write_all(b"E").unwrap(); server.write_all(&m).unwrap();
        server.write_all(&(text.len() as i32).to_be_bytes()).unwrap(); server.write_all(text).unwrap();
        server.write_all(b"Z").unwrap(); server.write_all(&m).unwrap();
        server.write_all(&0i32.to_be_bytes()).unwrap();
        let e = c.query_all("insert into a select * from e1; select 1/0").err().expect("fails");
        assert!(e.message().contains("second statement"), "{}", e.message());
        assert_eq!(std::fs::read(&target).unwrap(), b"a,b\n", "the first statement's file stays");
    }

    /// (#862) The parent directory is swapped for another one after the open:
    /// the removal goes to the directory that held the file, never to the
    /// file of the same name in the new directory.
    #[test]
    #[cfg(target_os = "linux")]
    fn cleanup_ignores_a_swapped_parent_directory_862() {
        let t = Tree::new("862e");
        let sub = t.root.join("sub");
        std::fs::create_dir(&sub).unwrap();
        let target = sub.join("out.csv");
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(client);
        unload_input(&mut server, &target.to_string_lossy());
        let mut f = c.ext_unload_init().unwrap();
        f.write_all(b"partial").unwrap();
        drop(f);
        let moved = t.root.join("sub_moved");
        std::fs::rename(&sub, &moved).unwrap();
        std::fs::create_dir(&sub).unwrap();
        std::fs::write(&target, b"someone else").unwrap();
        let r = c.unload_cleanup(Err(Error::new("unload failed")));
        assert_eq!(r.err().unwrap().message(), "unload failed");
        assert_eq!(std::fs::read(&target).unwrap(), b"someone else", "the file in the new directory stays");
        assert!(!moved.join("out.csv").exists(), "the partial file in the old directory is removed");
    }

    /// (#862) Where there is no /proc (macOS) the lookup goes by the recorded
    /// directory path. The file is still removed, and a wrong identity keeps it.
    #[test]
    #[cfg(unix)]
    fn cleanup_without_proc_uses_the_recorded_path_862() {
        use std::os::unix::fs::MetadataExt;
        let t = Tree::new("862f");
        let target = t.root.join("out.csv");
        std::fs::write(&target, b"partial").unwrap();
        let m = std::fs::metadata(&target).unwrap();
        let mk = |ino| UnlCreated { dir: None, dirpath: t.root.to_string_lossy().into_owned(),
            name: "out.csv".into(), dev: m.dev(), ino };
        assert!(Connection::remove_if_same(&mk(m.ino() + 1)).is_none());
        assert!(target.exists(), "another identity keeps the file");
        assert!(Connection::remove_if_same(&mk(m.ino())).is_none());
        assert!(!target.exists(), "the recorded path removes the file");
    }

    #[cfg(unix)]
    #[test]
    fn failed_unload_keeps_a_swapped_name_862() {
        let t = Tree::new("862b");
        let target = t.root.join("out.csv");
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(client);
        unload_input(&mut server, &target.to_string_lossy());
        let mut f = c.ext_unload_init().unwrap();
        f.write_all(b"partial").unwrap();
        drop(f);
        // Move the created file away (do not delete it): a deleted inode can be
        // reused for the new file, and the identity check could not tell them apart.
        std::fs::rename(&target, t.root.join("created.orig")).unwrap();
        std::fs::write(&target, b"someone else").unwrap();
        let r = c.unload_cleanup(Err(Error::new("unload failed")));
        assert_eq!(r.err().unwrap().message(), "unload failed");
        assert_eq!(std::fs::read(&target).unwrap(), b"someone else", "a swapped name stays");
    }

    #[cfg(unix)]
    #[test]
    fn failed_unload_with_overwrite_keeps_the_file_862() {
        let t = Tree::new("862c");
        let target = t.root.join("out.csv");
        std::fs::write(&target, b"old").unwrap();
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(client);
        c.unload_overwrite = true;
        unload_statement(&mut server, &target.to_string_lossy(), true);
        assert!(c.query_all("insert into x select * from ext").is_err());
        assert!(target.exists(), "overwrite mode never removes");
    }

    // ---- (#656) an unload never replaces an existing file unless asked
    #[cfg(unix)]
    #[test]
    fn unload_refuses_existing_file_656() {
        let t = Tree::new("656");
        let target = t.root.join("t656.dat");
        for with_root in [true, false] {
            std::fs::write(&target, b"KEEP-ME\n").unwrap();
            let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
            let mut c = if with_root { t.conn(client) } else { fake_conn(client) };
            c.unload_overwrite = false;
            unload_once(&mut c, &mut server, &target.to_string_lossy(), b"NEW-ROW\n");
            let why = c.ext_refused.clone().unwrap_or_default();
            assert!(why.contains(&*target.to_string_lossy()) && why.contains("unload_overwrite"),
                    "root={with_root}: refusal not clear: {why:?}");
            assert_eq!(std::fs::read(&target).unwrap(), b"KEEP-ME\n", "root={with_root}");
        }
    }

    #[cfg(unix)]
    #[test]
    fn unload_refuses_existing_symlink_656() {
        let t = Tree::new("656s");
        let link = t.root.join("link.dat");
        std::os::unix::fs::symlink(&t.outside, &link).unwrap();
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(client);
        unload_once(&mut c, &mut server, &link.to_string_lossy(), b"INJECTED");
        assert!(c.ext_refused.is_some(), "unload through a symlink not refused");
        assert_eq!(t.outside_text(), "secret");
    }

    #[cfg(unix)]
    #[test]
    fn unload_new_file_and_overwrite_option_656() {
        let t = Tree::new("656n");
        let target = t.root.join("new.dat");
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(client);
        unload_once(&mut c, &mut server, &target.to_string_lossy(), b"ROW\n");
        assert!(c.ext_refused.is_none(), "{:?}", c.ext_refused);
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(client);
        c.unload_overwrite = true;
        unload_once(&mut c, &mut server, &target.to_string_lossy(), b"ROW2\n");
        assert!(c.ext_refused.is_none(), "{:?}", c.ext_refused);
        assert_eq!(std::fs::read(&target).unwrap(), b"ROW2\n");
        assert!(!ConnectOpts::default().unload_overwrite, "the default must refuse");
    }

    /// (#656, owner decision) An existing log file is kept; the new log goes
    /// to job.nzlog.2, then job.nzlog.3, and the notice names it. Even with
    /// unload_overwrite set.
    #[cfg(unix)]
    #[test]
    fn log_file_unique_name_656() {
        let t = Tree::new("656l");
        let log = t.root.join("job.nzlog");
        std::fs::write(&log, b"KEEP-ME\n").unwrap();
        for (k, body) in [b"LOG2", b"LOG3"].iter().enumerate() {
            let (r, c, left) = log_frame(&t, "/tmp", "job", *body);
            r.expect("a log must not fail the load");
            assert_eq!(left, 4, "the stream is drained to the terminator");
            let want = format!("{}.{}", log.to_string_lossy(), k + 2);
            assert!(c.notices.iter().any(|n| n.contains(&want)), "{:?}", c.notices);
            assert_eq!(std::fs::read(&want).unwrap(), body.to_vec());
        }
        assert_eq!(std::fs::read(&log).unwrap(), b"KEEP-ME\n");
    }

    /// (#656 review) With unload_overwrite set, a device is refused: the
    /// opened handle must be a regular file or a FIFO.
    #[cfg(unix)]
    #[test]
    fn unload_overwrite_refuses_device_656() {
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(client);
        c.unload_overwrite = true;
        unload_once(&mut c, &mut server, "/dev/zero", b"ROW\n");
        assert!(c.ext_refused.as_deref().unwrap_or("").contains("not a regular file"), "{:?}", c.ext_refused);
    }

    /// (#656 review) An existing FIFO at a log name counts as taken: the log
    /// goes to name.2 and nothing is written into the FIFO.
    #[cfg(unix)]
    #[test]
    fn log_file_fifo_is_taken_656() {
        let t = Tree::new("656lf");
        let log = t.root.join("job.nzlog");
        let cpath = std::ffi::CString::new(log.to_string_lossy().as_bytes()).unwrap();
        extern "C" { fn mkfifo(p: *const std::os::raw::c_char, m: u32) -> i32; }
        if unsafe { mkfifo(cpath.as_ptr(), 0o600) } != 0 { return; }
        let (r, c, _) = log_frame(&t, "/tmp", "job", b"LOG2");
        r.unwrap();
        assert_eq!(std::fs::read(t.root.join("job.nzlog.2")).unwrap(), b"LOG2", "{:?}", c.notices);
    }

    /// (#656, owner decision) unload_timestamp: a taken name gives
    /// NAME.YYYYMMDD-HHMMSS, then .2; old files keep their content; the
    /// notice names the new file; a link at the stamped name is not
    /// followed; unload_overwrite wins when both are set.
    #[cfg(unix)]
    #[test]
    fn unload_timestamp_656() {
        crate::extopen::STAMP.with(|s| *s.borrow_mut() = Some("20261210-090807".into()));
        for root in [false, true] {
            let t = Tree::new(if root { "656tr" } else { "656t" });
            let target = t.root.join("t656.dat");
            std::fs::write(&target, b"KEEP-ME\n").unwrap();
            let stamped = format!("{}.20261210-090807", target.to_string_lossy());
            let mk = |client| {
                let mut c = if root { t.conn(client) } else { fake_conn(client) };
                c.unload_overwrite = false;
                c.unload_timestamp = true;
                c
            };
            for want in [stamped.clone(), format!("{stamped}.2")] {
                let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
                let mut c = mk(client);
                unload_once(&mut c, &mut server, &target.to_string_lossy(), b"ROW\n");
                assert!(c.ext_refused.is_none(), "root={root}: {:?}", c.ext_refused);
                drop(c);
                assert_eq!(std::fs::read(&want).unwrap(), b"ROW\n", "root={root} {want}");
            }
            assert_eq!(std::fs::read(&target).unwrap(), b"KEEP-ME\n");
            std::fs::remove_file(format!("{stamped}.2")).unwrap();
            std::os::unix::fs::symlink(&t.outside, format!("{stamped}.2")).unwrap();
            let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
            let mut c = mk(client);
            unload_once(&mut c, &mut server, &target.to_string_lossy(), b"ROW\n");
            assert!(c.notices.iter().any(|n| n.contains(&format!("{stamped}.3"))), "{:?}", c.notices);
            assert_eq!(t.outside_text(), "secret", "the link was followed");
            let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
            let mut c = mk(client);
            c.unload_overwrite = true;
            unload_once(&mut c, &mut server, &target.to_string_lossy(), b"NEW\n");
            drop(c);
            assert_eq!(std::fs::read(&target).unwrap(), b"NEW\n", "overwrite must win");
        }
        crate::extopen::STAMP.with(|s| *s.borrow_mut() = None);
        assert_eq!(crate::extopen::local_stamp().len(), 15);
    }

    #[cfg(unix)]
    #[test]
    fn unload_existing_fifo_still_works_656() {
        let t = Tree::new("656f");
        let fifo = t.root.join("pipe");
        let cpath = std::ffi::CString::new(fifo.to_string_lossy().as_bytes()).unwrap();
        extern "C" { fn mkfifo(p: *const std::os::raw::c_char, m: u32) -> i32; }
        if unsafe { mkfifo(cpath.as_ptr(), 0o600) } != 0 { return; }
        // The reader opens first: an open with no reader is refused (#656).
        use std::os::unix::fs::OpenOptionsExt;
        let mut reader = std::fs::OpenOptions::new().read(true)
            .custom_flags(0o4000 /* O_NONBLOCK, Linux */).open(&fifo).unwrap();
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(client);
        unload_once(&mut c, &mut server, &fifo.to_string_lossy(), b"ROW\n");
        assert!(c.ext_refused.is_none(), "{:?}", c.ext_refused);
        let mut buf = [0u8; 4];
        reader.read_exact(&mut buf).unwrap();
        assert_eq!(&buf, b"ROW\n");
    }

    /// (#656 review) A FIFO with no reader is refused at once, never a wait
    /// without end, for each mode: no root, root, and the overwrite option.
    #[cfg(unix)]
    #[test]
    fn unload_fifo_no_reader_656() {
        let t = Tree::new("656nr");
        let fifo = t.root.join("pipe");
        let cpath = std::ffi::CString::new(fifo.to_string_lossy().as_bytes()).unwrap();
        extern "C" { fn mkfifo(p: *const std::os::raw::c_char, m: u32) -> i32; }
        if unsafe { mkfifo(cpath.as_ptr(), 0o600) } != 0 { return; }
        for (root, overwrite) in [(false, false), (true, false), (false, true), (true, true)] {
            let (tx, rx) = std::sync::mpsc::channel();
            let fifo2 = fifo.clone();
            let root_dir = t.root.to_string_lossy().into_owned();
            std::thread::spawn(move || {
                let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
                let mut c = fake_conn(client);
                if root { c.local_data_dir = Some(root_dir); }
                c.unload_overwrite = overwrite;
                unload_input(&mut server, &fifo2.to_string_lossy());
                let _ = c.ext_unload_init();
                let _ = tx.send(c.ext_refused.clone());
            });
            let why = rx.recv_timeout(std::time::Duration::from_secs(5))
                .unwrap_or_else(|_| panic!("root={root} overwrite={overwrite}: the open hung"));
            assert!(why.as_deref().unwrap_or("").contains("no reader"),
                    "root={root} overwrite={overwrite}: {why:?}");
        }
    }

    #[cfg(unix)]
    #[test]
    fn relative_unload_name_under_root_466() {
        let t = Tree::new("466r");
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = t.conn(client);
        unload_once(&mut c, &mut server, "rel466.txt", b"ROW\n");
        assert!(c.ext_refused.is_none(), "{:?}", c.ext_refused);
        assert_eq!(std::fs::read(t.root.join("rel466.txt")).unwrap(), b"ROW\n");
        assert!(!std::path::Path::new("rel466.txt").exists(), "written in the working directory");
    }

    // ---- (#488) SET DATESTYLE is refused before the send
    #[cfg(unix)]
    #[test]
    fn set_datestyle_refused_488() {
        for q in ["SET DATESTYLE TO 'GERMAN'", "set datestyle='SQL, DMY'",
                  "  /* c */ Set  DateStyle = ISO", "select 1; SET DATESTYLE TO SQL",
                  "SET SESSION DATESTYLE TO 'SQL'", "-- x\nset datestyle to german",
                  "select 1 /* a */; set datestyle to sql",
                  "ALTER SESSION SET DATESTYLE TO 'SQL'", "alter /* c */ session set datestyle = german",
                  "select 1; Alter Session Set DateStyle TO ISO"] {
            assert!(sets_datestyle(q), "not detected: {q}");
        }
        for q in ["select 'SET DATESTYLE TO SQL'", "-- SET DATESTYLE TO SQL\nselect 1",
                  "SET TIME ZONE 'UTC'", "select datestyle from t",
                  "select 1 as \"x;set datestyle\"", "SHOW DATESTYLE",
                  "select ';'; select 'set datestyle'",
                  "ALTER SESSION SET PRIORITY TO LOW", "ALTER TABLE t SET datestyle"] {
            assert!(!sets_datestyle(q), "false refusal: {q}");
        }
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(client);
        for e in [c.query("SET DATESTYLE TO 'GERMAN'").err(), c.query_all("set datestyle to sql").err(),
                  c.execute("set datestyle to sql").err()] {
            let e = e.expect("SET DATESTYLE must be refused");
            assert!(e.message().contains("DATESTYLE") && e.message().contains("#488"), "{}", e.message());
        }
        drop(c);
        let mut sent = Vec::new();
        server.read_to_end(&mut sent).unwrap();
        assert!(sent.is_empty(), "bytes sent: {sent:?}");
    }

    #[cfg(unix)]
    fn write_error_body(sock: &mut std::os::unix::net::UnixStream, msg: &str) {
        let body = msg.as_bytes();
        sock.write_all(&(body.len() as i32).to_be_bytes()).unwrap();
        sock.write_all(body).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn expect_n_surfaces_server_message_on_error_frame() {
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(client);
        let server_msg = "authentication method 'GSSAPI' not permitted for user; \
                           account is pinned to AUTH LOCAL";
        server.write_all(&[b'E']).unwrap();
        write_error_body(&mut server, server_msg);

        let err = c.expect_n("USER").expect_err("expect_n should fail on 'E'");
        let msg = err.message();
        assert!(msg.contains("AUTH LOCAL"), "must contain the server's own wording: {msg}");
        assert!(msg.contains("authentication failed"), "must say authentication failed: {msg}");
        assert!(msg.contains("'E'"), "frame letter kept as secondary context: {msg}");
    }

    #[cfg(unix)]
    #[test]
    fn expect_n_non_error_frame_keeps_old_letter_report() {
        // Any OTHER unexpected byte has no message body — confirm the
        // frame-letter report still applies unchanged for that case.
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(client);
        server.write_all(&[b'Z']).unwrap();

        let err = c.expect_n("USER").expect_err("expect_n should fail on 'Z'");
        assert!(err.message().contains("expected 'N'"), "non-error frame must keep the old report: {}", err.message());
    }

    // ---- (#677) a double binds as CAST('<text>' AS DOUBLE PRECISION) ----

    #[test]
    fn float_binds_as_double_cast_677() {
        for f in [f64::MAX, f64::MIN_POSITIVE, 1.2345678901234567e+38, -2.5, 0.1, 0.0] {
            let lit = Value::Float(f).literal().unwrap();
            let text = lit
                .strip_prefix(" CAST('")
                .and_then(|r| r.strip_suffix("' AS DOUBLE PRECISION)"))
                .unwrap_or_else(|| panic!("{f}: not a double cast: {lit}"));
            assert_eq!(text.parse::<f64>().unwrap().to_bits(), f.to_bits(), "{lit}");
            assert!(!text.contains(' '), "{lit}");
        }
        assert_eq!(Value::Int(7).literal().unwrap(), " 7");
    }

    // ---- (#46) numeric literals ----------------------------------------

    #[test]
    fn numeric_literals_have_a_leading_space() {
        assert_eq!(Value::Int(-1).literal().unwrap(), " -1");
        assert_eq!(Value::Int(7).literal().unwrap(), " 7");
        assert_eq!(Value::Float(-1.5).literal().unwrap(), " CAST('-1.5e0' AS DOUBLE PRECISION)");
        // template "100-?" with -1 must not form a '--' comment
        let sql = format!("SELECT 100-{}", Value::Int(-1).literal().unwrap());
        assert!(!sql.contains("--"), "{sql}");
    }

    // ---- fake servers for the handshake tests (#39, #42) -----------------

    fn read_frame(s: &mut std::net::TcpStream) -> Option<Vec<u8>> {
        let mut l = [0u8; 4];
        s.read_exact(&mut l).ok()?;
        let n = u32::from_be_bytes(l) as usize - 4;
        let mut b = vec![0u8; n];
        s.read_exact(&mut b).ok()?;
        Some(b)
    }

    /// Serve the handshake up to an 'N' answer to SSL_NEGOTIATE. Returns what the
    /// client sent after that answer (empty when it hung up at once).
    fn serve_ssl_answer() -> (u16, std::thread::JoinHandle<Vec<u8>>) {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = l.local_addr().unwrap().port();
        let h = std::thread::spawn(move || {
            let (mut s, _) = l.accept().unwrap();
            for _ in 0..3 {               // CLIENT_BEGIN, DB, SSL_NEGOTIATE
                read_frame(&mut s).unwrap();
                s.write_all(b"N").unwrap();
            }
            // the third 'N' above is the SSL answer; collect any later bytes
            s.set_read_timeout(Some(std::time::Duration::from_millis(500))).unwrap();
            let mut rest = Vec::new();
            let _ = s.read_to_end(&mut rest);
            rest
        });
        (port, h)
    }

    fn opts_for(port: u16) -> ConnectOpts {
        let mut o = ConnectOpts::new("127.0.0.1", "db", "u", "S3cretDummy");
        o.port = port;
        o
    }

    /// (#39) A pre-TLS 'N' must be fatal under every verification setting,
    /// and the client must send nothing after it (no password frame).
    #[test]
    fn n_reply_is_fatal_when_verification_requested() {
        // #889: the missing path is inside a fresh temporary directory that is
        // never created, so no other process on a shared host can have it.
        let missing_pem = std::env::temp_dir()
            .join(format!(
                "sw39-{}-{}",
                std::process::id(),
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|d| d.as_nanos())
                    .unwrap_or(0)
            ))
            .join("ca.pem")
            .to_string_lossy()
            .into_owned();
        for (verify, root) in [("ca", None), ("full", None), ("none", Some(missing_pem.as_str()))] {
            let (port, h) = serve_ssl_answer();
            let mut o = opts_for(port);
            o.ssl_verify = verify.into();
            o.ssl_root_cert = root.map(String::from);
            let err = match Connection::connect(&o) { Err(e) => e, Ok(_) => panic!("connected") };
            assert!(err.message().contains("refused TLS"), "{verify}/{root:?}: {}", err.message());
            let rest = h.join().unwrap();
            assert!(rest.is_empty(), "client sent bytes after 'N': {rest:?}");
        }
    }

    /// (#39) Control: with no verification setting and level below 3, 'N'
    /// still means "continue in the clear" (the client sends the USER frame).
    #[test]
    fn n_reply_is_accepted_without_verification() {
        let (port, h) = serve_ssl_answer();
        let o = opts_for(port);
        let _ = Connection::connect(&o); // fails later (server hangs up); not the 'N' check
        let rest = h.join().unwrap();
        assert!(!rest.is_empty(), "client must carry on after 'N' by default");
    }

    /// Serve the whole handshake and then answer the auth step with `tail`.
    fn serve_auth(tail: Vec<u8>) -> u16 {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = l.local_addr().unwrap().port();
        std::thread::spawn(move || {
            let (mut s, _) = l.accept().unwrap();
            // BEGIN, DB, SSL_NEGOTIATE, USER, PROTOCOL, PID, CLIENT_TYPE: 'N' each
            for _ in 0..7 {
                read_frame(&mut s).unwrap();
                s.write_all(b"N").unwrap();
            }
            read_frame(&mut s).unwrap(); // CLIENT_DONE: no ack
            s.write_all(&tail).unwrap();
            s.set_read_timeout(Some(std::time::Duration::from_millis(500))).unwrap();
            let mut sink = Vec::new();
            let _ = s.read_to_end(&mut sink);
        });
        port
    }

    /// The count of session statements that `connect` sends after the
    /// login: CLIENT_VERSION (#1024), nz_encoding and DateStyle.
    const SESSION_STATEMENTS: usize = 3;

    /// A server that completes the whole login ('R' AUTH_OK, 'Z') and the
    /// session `set` queries, then waits. It returns the port.
    fn serve_login_with_set_answers() -> u16 { serve_login_recording(SESSION_STATEMENTS, Vec::new()).0 }

    /// A server that completes the login, answers the first `n` queries
    /// with `answers[i]` (default: tag SET), and gives each query text on
    /// the channel in the order it came.
    fn serve_login_recording(n: usize, answers: Vec<Vec<u8>>)
        -> (u16, std::sync::mpsc::Receiver<String>) {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = l.local_addr().unwrap().port();
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let (mut s, _) = l.accept().unwrap();
            for _ in 0..7 { read_frame(&mut s).unwrap(); s.write_all(b"N").unwrap(); }
            read_frame(&mut s).unwrap();                     // CLIENT_DONE
            let mut t = vec![b'R'];
            t.extend_from_slice(&0i32.to_be_bytes());
            t.push(b'Z');
            t.extend_from_slice(&[0u8; 8]);
            s.write_all(&t).unwrap();
            for i in 0..n {
                let Some(q) = read_p_text(&mut s) else { return; };
                let _ = tx.send(q);
                let a = answers.get(i).cloned().unwrap_or_else(|| answer(&["SET"]));
                s.write_all(&a).unwrap();
            }
            s.set_read_timeout(Some(std::time::Duration::from_secs(3))).unwrap();
            let mut sink = Vec::new();
            // "<EOF>": the client closed the socket; "<OPEN>": it did not.
            let _ = tx.send(if s.read_to_end(&mut sink).is_ok() { "<EOF>".into() } else { "<OPEN>".into() });
        });
        (port, rx)
    }

    /// (#980) The session settings run after the bootstrap, in rule_order,
    /// and query_timeout becomes the timeout of every call.
    #[test]
    fn session_settings_run_after_the_bootstrap_980() {
        let (port, rx) = serve_login_recording(SESSION_STATEMENTS + 2, Vec::new());
        let mut o = opts_for(port);
        o.session = vec![("serializable".into(), "on".into()), ("client_name".into(), "it's me".into()),
                         ("query_timeout".into(), "45".into())];
        let c = Connection::connect(&o).expect("connect");
        let sent: Vec<String> = rx.try_iter().collect();
        assert_eq!(&sent[SESSION_STATEMENTS..], ["SET CLIENT_APPLICATION_NAME TO 'it''s me'", "SET SERIALIZABLE TO TRUE"],
                   "{sent:?}");
        assert_eq!(c.query_timeout(), Some(std::time::Duration::from_secs(45)));
    }

    /// (#1054, contract section 6) With the `log` feature, each applied
    /// setting gives one DEBUG line with its name, value and source.
    #[cfg(feature = "log")]
    #[test]
    fn applied_settings_are_logged_at_debug_1054() {
        static LINES: std::sync::Mutex<Vec<String>> = std::sync::Mutex::new(Vec::new());
        struct Cap;
        impl log::Log for Cap {
            fn enabled(&self, _m: &log::Metadata) -> bool { true }
            fn log(&self, r: &log::Record) {
                if r.target() == "smartwire" { LINES.lock().unwrap().push(format!("{} {}", r.level(), r.args())); }
            }
            fn flush(&self) {}
        }
        let _ = log::set_logger(&Cap);
        log::set_max_level(log::LevelFilter::Debug);
        let (port, _rx) = serve_login_recording(SESSION_STATEMENTS + 1, Vec::new());
        let mut o = opts_for(port);
        o.session = vec![("client_name".into(), "app1054".into()), ("query_timeout".into(), "45".into())];
        let _c = Connection::connect(&o).expect("connect");
        let lines = LINES.lock().unwrap().clone();
        for want in ["DEBUG session setting client_application_name = \"app1054\" applied (from ConnectOpts::session)",
                     "DEBUG session setting query_timeout = \"45\" applied (from ConnectOpts::session)"] {
            assert!(lines.iter().any(|l| l == want), "missing {want:?} in {lines:?}");
        }
    }

    /// (#980) A failed SET fails the connect, names the setting, the server
    /// text and the source, and closes the socket.
    #[test]
    fn failed_session_setting_closes_the_connection_980() {
        let mut answers = vec![answer(&["SET"]); SESSION_STATEMENTS];
        answers.push(failed_answer("ERROR:  bad priority"));
        let (port, rx) = serve_login_recording(SESSION_STATEMENTS + 1, answers);
        let mut o = opts_for(port);
        o.session = vec![("priority".into(), "low".into())];
        let e = Connection::connect(&o).err().expect("the connect must fail");
        assert!(e.message().starts_with("session setting 'priority' failed: ERROR:  bad priority (from ConnectOpts::session)"),
                "{}", e.message());
        let rest: Vec<String> = rx.iter().take(SESSION_STATEMENTS + 2).collect();
        assert_eq!(rest[SESSION_STATEMENTS], "ALTER SESSION SET PRIORITY TO LOW");
        assert_eq!(rest.last().map(String::as_str), Some("<EOF>"), "the socket must be closed: {rest:?}");
    }

    /// (#980, #488) A site catalog row that sets DateStyle is refused and
    /// not sent: the date decoding needs ISO.
    #[cfg(unix)]
    #[test]
    fn session_setting_of_datestyle_is_refused_980() {
        let (server, mut c) = scripted(&[]);
        let r = session::Resolved { name: "ds".into(), apply: "set".into(), sql: Some("SET DATESTYLE TO SQL".into()),
                                    value: "SQL".into(), source: "test".into(), rule_order: 1 };
        let e = c.apply_session_settings(&[r]).unwrap_err();
        assert!(e.message().starts_with("session setting 'ds' failed: ") && e.message().contains("DateStyle"), "{}", e.message());
        assert!(c.closed);
        assert!(sent_queries(server, c).is_empty(), "nothing may be sent");
    }

    /// (#980) An interval read from a table has the server's text: "1 year
    /// 2 mons 2 days", "1 mon", "-1 day", "00:00:00" (measured on NPS 7.2
    /// and 11.2). The old text was "1 years 2 mons 2 days 00:00:00".
    #[cfg(unix)]
    #[test]
    fn interval_from_a_table_has_the_server_text_980() {
        let day = 86_400_000_000i64;
        for (months, us, want) in [(14, 2 * day, "1 year 2 mons 2 days"), (1, 0, "1 mon"), (0, -day, "-1 day"),
                                   (0, 0, "00:00:00"), (-14, 0, "-1 year -2 mons"), (0, -3_600_000_000, "-01:00:00"),
                                   (24, day + 1_500_000, "2 years 1 day 00:00:01.5")] {
            let mut t = 1i16.to_be_bytes().to_vec();
            t.extend_from_slice(b"IV\0");
            t.extend_from_slice(&1186i32.to_be_bytes());
            t.extend_from_slice(&12i16.to_be_bytes());
            t.extend_from_slice(&(-1i32).to_be_bytes());
            t.push(0);
            let mut f = frame(b'T', &t);
            f.extend(dbos_desc(1, &[[NZ_INTERVAL, 12, 12, 0, 0, 0, 0, 1, 0]]));
            let mut rec = us.to_le_bytes().to_vec();
            rec.extend_from_slice(&(months as i32).to_le_bytes());
            let mut body = (rec.len() as i32).to_be_bytes().to_vec();
            body.extend(rec);
            f.extend(frame(b'Y', &body));
            f.extend(tag("SELECT"));
            f.extend(ready());
            let (_s, mut c) = scripted(&f);
            let rows = c.query("SELECT IV FROM T").unwrap().unwrap();
            assert_eq!(rows.rows[0][0].as_deref(), Some(want));
            let iv: Interval = rows.get(0, "iv").unwrap();
            assert_eq!((iv.months(), iv.micros()), (months, us), "typed read of {want}");
        }
    }

    /// (#980) Each typed parameter renders one literal from its checked
    /// value; the SQL around it stays as it was.
    #[test]
    fn typed_parameters_render_checked_literals_980() {
        use std::str::FromStr;
        let p = crate::params![Numeric::from_str("-12.50").unwrap(), Date::new(-43, 3, 15).unwrap(),
                               Time::new(12, 34, 56, 500_000).unwrap(),
                               Timestamp::new(Date::new(2024, 2, 29).unwrap(), Time::new(3, 4, 5, 6).unwrap()),
                               TimeTz::new(Time::new(12, 0, 0, 0).unwrap(), -19_800).unwrap(),
                               Interval::new(14, -3_600_000_000), vec![0xC3u8, 0xA9, 0x27], None::<i64>, 7u8, "it's"];
        let sql = render_params("SELECT 1-?, ?, ?, ?, ?, ?, ?, ?, ?, ?", p).unwrap();
        assert_eq!(sql, "SELECT 1- -12.50,  CAST('0044-03-15 BC' AS DATE),  CAST('12:34:56.5' AS TIME),  \
                         CAST('2024-02-29 03:04:05.000006' AS TIMESTAMP),  CAST('12:00:00-05:30' AS TIME WITH TIME ZONE),  \
                         CAST('1 year 2 mons -01:00:00' AS INTERVAL),  hex_to_binary('C3A927'), NULL,  7, 'it''s'");
        assert_eq!(Value::from(Some(1.5f32)), Value::Float(1.5));
        // (#1054) Scale 0 stays NUMERIC on the server: "5." and never "5".
        let p = crate::params![Numeric::from_str("5").unwrap(), Numeric::from_str("-12345678901234567890123").unwrap()];
        assert_eq!(render_params("SELECT ? / 2, ?", p).unwrap(), "SELECT  5. / 2,  -12345678901234567890123.");
        assert_eq!(Value::from(&b"ab"[..]), Value::Bytes(b"ab".to_vec()));
        assert!(crate::params![].is_empty());
    }

    /// (#980) A DML batch of two or more sets runs in one transaction:
    /// BEGIN, each set, COMMIT; the counts are per set.
    #[cfg(unix)]
    #[test]
    fn execute_batch_runs_in_one_transaction_980() {
        let mut input = answer(&["BEGIN"]);
        input.extend(answer(&["INSERT 0 1"]));
        input.extend(answer(&["INSERT 0 2"]));
        input.extend(answer(&["COMMIT"]));
        let (server, mut c) = scripted(&input);
        let counts = c.execute_batch("INSERT INTO t VALUES (?, ?)", &[crate::params![1, "a"], crate::params![2, None::<&str>]]).unwrap();
        assert_eq!(counts, vec![1, 2]);
        assert!(!c.in_transaction());
        assert_eq!(sent_queries(server, c), ["BEGIN", "INSERT INTO t VALUES ( 1, 'a')", "INSERT INTO t VALUES ( 2, NULL)", "COMMIT"]);
    }

    /// (#980) A failed set rolls the batch back; no later set and no COMMIT
    /// is sent, and the error names the set and the outcome.
    #[cfg(unix)]
    #[test]
    fn execute_batch_failure_rolls_back_every_set_980() {
        let mut input = answer(&["BEGIN"]);
        input.extend(answer(&["INSERT 0 1"]));
        input.extend(failed_answer("ERROR:  Relation does not exist X"));
        input.extend(answer(&["ROLLBACK"]));
        let (server, mut c) = scripted(&input);
        let sets = vec![vec![Value::Int(1)], vec![Value::Int(2)], vec![Value::Int(3)]];
        let e = c.execute_batch("INSERT INTO t VALUES (?)", &sets).unwrap_err();
        assert!(e.message().starts_with("execute_batch: set 2 of 3 failed: ERROR:  Relation does not exist X; all sets are \
                                         rolled back"), "{}", e.message());
        assert_eq!(e.sqlstate(), Some("42P01"));
        assert!(!c.in_transaction() && !c.transaction_failed() && !c.closed);
        assert_eq!(sent_queries(server, c), ["BEGIN", "INSERT INTO t VALUES ( 1)", "INSERT INTO t VALUES ( 2)", "ROLLBACK"]);
    }

    /// (#1054) The link is lost in set 2: the driver closed the connection,
    /// and that cleared the batch transaction. The error says that no set
    /// is committed, and the driver sends no ROLLBACK on the dead link.
    #[cfg(unix)]
    #[test]
    fn execute_batch_lost_link_sends_no_rollback_1054() {
        let mut input = answer(&["BEGIN"]);
        input.extend(answer(&["INSERT 0 1"]));
        let (server, mut c) = scripted(&input);   // then EOF: the link is lost
        let sets = vec![vec![Value::Int(1)], vec![Value::Int(2)], vec![Value::Int(3)]];
        let e = c.execute_batch("INSERT INTO t VALUES (?)", &sets).unwrap_err();
        assert!(e.message().starts_with("execute_batch: set 2 of 3 failed: ") && e.message().contains("all sets are \
                                         rolled back: execute_batch ran them in one transaction"), "{}", e.message());
        assert!(c.closed && !c.in_transaction());
        assert_eq!(sent_queries(server, c), ["BEGIN", "INSERT INTO t VALUES ( 1)", "INSERT INTO t VALUES ( 2)"]);
    }

    /// (#1054) Set 2 fails and the ROLLBACK after it fails too: the driver
    /// closes the connection, so the server rolls back, and no later
    /// statement can run in a transaction of unknown state.
    #[cfg(unix)]
    #[test]
    fn execute_batch_failed_rollback_closes_the_connection_1054() {
        let mut input = answer(&["BEGIN"]);
        input.extend(answer(&["INSERT 0 1"]));
        input.extend(failed_answer("ERROR:  boom"));
        input.extend(failed_answer("ERROR:  rollback refused"));
        let (server, mut c) = scripted(&input);
        let sets = vec![vec![Value::Int(1)], vec![Value::Int(2)], vec![Value::Int(3)]];
        let e = c.execute_batch("INSERT INTO t VALUES (?)", &sets).unwrap_err();
        assert!(e.message().contains("set 2 of 3 failed: ERROR:  boom; the ROLLBACK was not confirmed, so the driver \
                                      closed the connection"), "{}", e.message());
        assert!(c.closed && !c.in_transaction() && !c.transaction_failed());
        assert!(c.query("SELECT 1").unwrap_err().message().contains("connection closed"));
        assert_eq!(sent_queries(server, c), ["BEGIN", "INSERT INTO t VALUES ( 1)", "INSERT INTO t VALUES ( 2)", "ROLLBACK"]);
    }

    /// (#980) A bad value in any set fails the call before anything is sent.
    #[cfg(unix)]
    #[test]
    fn execute_batch_checks_every_set_first_980() {
        let (server, mut c) = scripted(&[]);
        let e = c.execute_batch("INSERT INTO t VALUES (?)", &[crate::params![1], crate::params!["a\0b"]]).unwrap_err();
        assert!(e.message().contains("parameter set 2 of 2") && e.message().contains("no statement was sent"), "{}", e.message());
        let e = c.execute_batch("INSERT INTO t VALUES (?)", &[crate::params![1, 2]]).unwrap_err();
        assert!(e.message().contains("parameter set 1 of 1"), "{}", e.message());
        assert_eq!(c.execute_batch::<Vec<Value>>("INSERT INTO t VALUES (?)", &[]).unwrap(), Vec::<i64>::new());
        assert!(sent_queries(server, c).is_empty());
    }

    /// (#980) No batch transaction: one set, a transaction of the caller,
    /// a statement that is not DML, or SQL with its own `;`.
    #[cfg(unix)]
    #[test]
    fn execute_batch_without_its_own_transaction_980() {
        let mut input = answer(&["INSERT 0 1"]);                         // one set
        input.extend(answer(&["BEGIN"]));                                // the caller's BEGIN
        input.extend(answer(&["UPDATE 3"]));
        input.extend(answer(&["UPDATE 4"]));
        input.extend(answer(&["COMMIT"]));                               // the caller's COMMIT
        input.extend(answer(&["SET VARIABLE"]));
        input.extend(answer(&["SET VARIABLE"]));
        input.extend(answer(&["INSERT 0 1", "COMMIT"]));
        input.extend(failed_answer("ERROR:  boom"));
        let (server, mut c) = scripted(&input);
        assert_eq!(c.execute_batch("INSERT INTO t VALUES (?)", &[crate::params![1]]).unwrap(), vec![1]);
        c.begin().unwrap();
        assert_eq!(c.execute_batch("UPDATE t SET a = ?", &[crate::params![1], crate::params![2]]).unwrap(), vec![3, 4]);
        assert!(c.in_transaction(), "the caller's transaction stays open");
        c.commit().unwrap();
        c.execute_batch("SET x = ?", &[crate::params![1], crate::params![2]]).unwrap();
        let e = c.execute_batch("INSERT INTO t VALUES (?); COMMIT", &[crate::params![1], crate::params![2]]).unwrap_err();
        assert!(e.message().contains("set 2 of 2 failed") && e.message().contains("the 1 sets before it are committed"), "{}", e.message());
        let sent = sent_queries(server, c);
        assert_eq!(sent.iter().filter(|q| q.as_str() == "BEGIN").count(), 1, "{sent:?}");
    }

    #[test]
    fn statement_separator_detection_980() {
        for (sql, want) in [("INSERT INTO t VALUES (?)", false), ("INSERT INTO t VALUES (?);", false),
                            ("INSERT INTO t VALUES (?); -- done", false), ("INSERT INTO t VALUES (';x')", false),
                            ("INSERT INTO \"a;b\" VALUES (?) /* ; */", false), ("INSERT INTO t VALUES (?); COMMIT", true),
                            ("DELETE FROM t;\nDELETE FROM u", true)] {
            assert_eq!(has_statement_separator(sql), want, "{sql}");
        }
    }

    /// (#980) A bad name or value fails before any network I/O.
    #[test]
    fn bad_session_setting_is_refused_before_any_io_980() {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        l.set_nonblocking(true).unwrap();
        for (n, v, want) in [("no_such", "1", "unknown session setting 'no_such'"),
                             ("priority", "urgent", "is not one of"),
                             ("time_zone", "+05:30", "is an offset")] {
            let mut o = opts_for(l.local_addr().unwrap().port());
            o.session = vec![(n.into(), v.into())];
            let e = Connection::connect(&o).err().expect("refused");
            assert!(e.message().contains(want) && e.message().contains("no connection was opened"), "{}", e.message());
            assert!(l.accept().is_err(), "{n}: no connection was opened");
        }
    }

    /// (#980, contract 9.6.1) A query timeout without a cancel key fails
    /// the statement before it is sent.
    #[cfg(unix)]
    #[test]
    fn query_timeout_without_a_cancel_key_is_refused_980() {
        let (server, mut c) = scripted(&select_answer("1"));
        assert!(c.cancel_target.is_none());
        c.set_query_timeout(Some(std::time::Duration::from_secs(5)));
        let e = c.query("SELECT 1").unwrap_err();
        assert!(e.message().contains("no cancel key"), "{}", e.message());
        c.set_query_timeout(None);
        assert_eq!(first_value(c.query("SELECT 1")), "1");
        assert_eq!(sent_queries(server, c), vec!["SELECT 1".to_string()], "the refused statement was not sent");
    }
    fn read_p_text(s: &mut std::net::TcpStream) -> Option<String> {
        let mut head = [0u8; 5];
        s.read_exact(&mut head).ok()?;
        let mut b = [0u8; 1];
        let mut q = Vec::new();
        loop { s.read_exact(&mut b).ok()?; if b[0] == 0 { break; } q.push(b[0]); }
        Some(String::from_utf8_lossy(&q).into_owned())
    }

    /// (#1024) SET CLIENT_VERSION is the first statement after the login,
    /// with the value that every driver sends. Without it NPS 11.2 refuses
    /// JSON, JSONB and JSONPATH values.
    #[test]
    fn client_version_is_the_first_session_statement_1024() {
        let (port, rx) = serve_login_recording(SESSION_STATEMENTS, Vec::new());
        let c = Connection::connect(&opts_for(port)).expect("connect");
        let sent: Vec<String> = rx.try_iter().collect();
        assert_eq!(sent.first().map(String::as_str), Some("SET CLIENT_VERSION = 'Release 12.0.5.0'"),
                   "statements: {sent:?}");
        assert_eq!(CLIENT_VERSION, "Release 12.0.5.0");
        drop(c);
    }

    /// (#257) The real connect path turns keepalive on with the defaults
    /// 60 / 15 / 4, with set values, and off with `tcp_keepalive = false`.
    /// The test reads the options back from the kernel.
    #[cfg(unix)]
    #[test]
    fn connect_sets_tcp_keepalive_and_can_turn_it_off() {
        let cases: [(&str, fn(&mut ConnectOpts), (i32, i32, i32, i32)); 3] = [
            ("defaults", |_| {}, (1, 60, 15, 4)),
            ("set values", |o| { o.tcp_keepalive_idle = 30; o.tcp_keepalive_interval = 7; o.tcp_keepalive_count = 3; },
             (1, 30, 7, 3)),
            ("off", |o| o.tcp_keepalive = false, (0, -2, -2, -2)),
        ];
        for (what, set, want) in cases {
            let mut o = opts_for(serve_login_with_set_answers());
            set(&mut o);
            let c = Connection::connect(&o).unwrap_or_else(|e| panic!("{what}: {}", e.message()));
            let got = keepalive::read_back(c.fd);
            if want.0 == 0 {
                assert_eq!(got.0, 0, "{what}: keepalive must be off");
                assert_ne!((got.1, got.2, got.3), (60, 15, 4), "{what}: no tuning when off");
            } else {
                assert_eq!(got, want, "{what}");
            }
        }
    }

    /// (#257) A bad value is refused before any socket opens: a listener
    /// sees no connection.
    #[test]
    fn bad_keepalive_value_is_refused_before_any_io() {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        l.set_nonblocking(true).unwrap();
        let mut o = opts_for(l.local_addr().unwrap().port());
        o.tcp_keepalive_count = 0;
        let e = Connection::connect(&o).err().expect("refused");
        assert!(e.message().contains("tcp_keepalive_count") && e.message().contains("no connection was opened"), "{}", e.message());
        assert!(l.accept().is_err(), "no connection may reach the server");
    }

    /// (#273) The text of an 'E' after AUTH_OK in all three shapes, as NPS
    /// sends them: bare text, a marker + int32 length + text, an int32
    /// length + text. A wrong database name gives the framed shape. The old
    /// reader gave "/FATAL ..." for it (the first length byte kept).
    #[test]
    fn login_error_text_is_read_in_every_shape() {
        let text = "FATAL 1:  Database \"NOSUCHDB\" does not exist.";
        let framed = |marker: [u8; 4]| {
            let mut f = marker.to_vec();
            f.extend_from_slice(&((text.len() + 1) as i32).to_be_bytes());
            f.extend_from_slice(text.as_bytes());
            f.push(0);
            f
        };
        let mut bare = text.as_bytes().to_vec(); bare.push(0);
        let mut len_only = ((text.len() + 1) as i32).to_be_bytes().to_vec();
        len_only.extend_from_slice(text.as_bytes()); len_only.push(0);
        let shapes: Vec<(&str, Vec<u8>)> = vec![
            ("bare", bare.clone()), ("zero marker", framed([0, 0, 0, 0])),
            ("ff marker", framed([0xFF; 4])), ("length only", len_only),
            ("bare, no NUL, then close", text.as_bytes().to_vec()),
        ];
        for (what, shape) in shapes {
            let mut tail = vec![b'R', 0, 0, 0, 0, b'E'];
            tail.extend(shape);
            let mut o = opts_for(serve_auth(tail));
            o.database = "NOSUCHDB".into();
            let e = Connection::connect(&o).err().expect("refused");
            assert_eq!(e.message(), format!("authentication failed: {text}"), "{what}");
        }
    }

    /// (#273) An 'E' with no text at all still says what failed, and a
    /// frame is never read past: bytes after the frame stay unread.
    #[test]
    fn login_error_with_no_text_names_the_causes() {
        for (what, shape) in [("empty frame", vec![0u8, 0, 0, 0, 0, 0, 0, 1, 0]),
                              ("closed after E", vec![])] {
            let mut tail = vec![b'R', 0, 0, 0, 0, b'E'];
            tail.extend(shape);
            let e = Connection::connect(&opts_for(serve_auth(tail))).err().expect("refused");
            assert!(e.message().contains("the server gave no reason") && e.message().contains("database name"), "{what}: {}", e.message());
        }
    }

    /// (#786) NPS sends auth code 2 (or 7) for a Kerberos user and for a user
    /// name that does not exist. The text must name both causes, and it must
    /// not hold the password.
    #[test]
    fn auth_code_2_text_names_the_user_name_786() {
        for code in [2u8, 7] {
            let tail = vec![b'R', 0, 0, 0, code];
            let e = Connection::connect(&opts_for(serve_auth(tail))).err().expect("refused");
            let m = e.message();
            assert!(m.contains("check the user name, or connect with Kerberos"), "code {code}: {m}");
            assert!(m.contains("'u'") && m.contains(&format!("code {code}")), "code {code}: {m}");
            assert!(!m.contains("S3cretDummy"), "code {code}: password in the text: {m}");
        }
    }

    /// (#273) The reader stops at the end of a frame: the bytes after it
    /// (here a second text) are not part of the reason.
    #[cfg(unix)]
    #[test]
    fn login_error_reader_stops_at_the_frame_end() {
        let (mut srv, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(cli);
        let mut f = vec![0u8, 0, 0, 0];
        f.extend_from_slice(&5i32.to_be_bytes());
        f.extend_from_slice(b"one\0\0");
        f.extend_from_slice(b"AFTER");
        srv.write_all(&f).unwrap();
        assert_eq!(c.read_error_body().unwrap(), "one");
        let rest = c.read_n(5).unwrap();
        assert_eq!(rest, b"AFTER", "the reader read past the frame");
    }

    /// (#273) A length out of range is a protocol error, not an allocation.
    #[cfg(unix)]
    #[test]
    fn login_error_length_out_of_range_is_refused() {
        let (mut srv, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(cli);
        let mut g = vec![0u8, 0, 0, 0];                       // marker
        g.extend_from_slice(&((MAX_HS_ERROR as i32) + 1).to_be_bytes());
        srv.write_all(&g).unwrap();
        assert!(c.read_error_body().unwrap_err().message().contains("out of range"));
    }

    /// (#273) ONE deadline: a server that sends part of the text and keeps
    /// the socket open cannot block the reader past the deadline. The text
    /// read so far is kept. (This test takes the 5 s deadline.)
    #[test]
    fn login_error_reader_has_a_deadline() {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = l.local_addr().unwrap().port();
        let h = std::thread::spawn(move || {
            let (mut s, _) = l.accept().unwrap();
            for _ in 0..7 { read_frame(&mut s).unwrap(); s.write_all(b"N").unwrap(); }
            read_frame(&mut s).unwrap();
            s.write_all(&[b'R', 0, 0, 0, 0, b'E']).unwrap();
            s.write_all(b"FATAL 1:  Datab").unwrap();            // no NUL, socket stays open
            std::thread::sleep(std::time::Duration::from_secs(8));
        });
        let t = std::time::Instant::now();
        let e = Connection::connect(&opts_for(port)).err().expect("refused");
        let took = t.elapsed();
        assert_eq!(e.message(), "authentication failed: FATAL 1:  Datab", "{}", e.message());
        assert!(took >= std::time::Duration::from_secs(4) && took < std::time::Duration::from_secs(7), "{took:?}");
        h.join().unwrap();
    }

    /// (#42) Kerberos requested, server answers 'R'+AUTH_OK with no exchange.
    #[test]
    fn kerberos_refuses_bare_auth_ok() {
        let mut tail = vec![b'R'];
        tail.extend_from_slice(&0i32.to_be_bytes());
        let port = serve_auth(tail);
        let mut o = ConnectOpts::new_kerberos("127.0.0.1", "db", "u");
        o.port = port;
        let err = match Connection::connect(&o) { Err(e) => e, Ok(_) => panic!("connected") };
        assert!(err.message().contains("without any Kerberos exchange"), "{}", err.message());
    }

    /// A GSS context whose answers the test controls.
    struct FakeCtx { steps: Vec<(Vec<u8>, bool)>, mutual: bool, fail_step: Option<usize>, n: usize }
    impl KrbCtx for FakeCtx {
        fn step(&mut self, _i: &[u8]) -> Result<(Vec<u8>, bool)> {
            let i = self.n; self.n += 1;
            if self.fail_step == Some(i) { return Err(Error::new("bad AP-REP")); }
            Ok(self.steps[i.min(self.steps.len() - 1)].clone())
        }
        fn mutual_authenticated(&self, complete: bool) -> bool { complete && self.mutual }
    }

    /// A minimal GSS InitialContextToken wrapping a 3-byte AP-REQ.
    fn fake_initial_token() -> Vec<u8> {
        let oid = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x12, 0x01, 0x02, 0x02];
        let mut inner = vec![0x06, oid.len() as u8];
        inner.extend_from_slice(&oid);
        inner.extend_from_slice(&[0x01, 0x00, 0x6e, 0x01, 0x02]);
        let mut t = vec![0x60, inner.len() as u8];
        t.extend_from_slice(&inner);
        t
    }

    fn lp(b: &[u8]) -> Vec<u8> {
        let mut v = (b.len() as u32).to_be_bytes().to_vec();
        v.extend_from_slice(b);
        v
    }

    /// Feed the sendauth server side: ack 0, status 0, AP-REP blob.
    #[cfg(unix)]
    fn sendauth_server(sock: &mut std::os::unix::net::UnixStream) {
        sock.write_all(&[0]).unwrap();
        sock.write_all(&0i32.to_be_bytes()).unwrap();
        sock.write_all(&lp(&[0x6f, 0x01, 0x02])).unwrap();
    }

    /// (#42) A bad AP-REP is fatal, not a warning.
    #[cfg(unix)]
    #[test]
    fn sendauth_bad_aprep_is_fatal() {
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(client);
        sendauth_server(&mut server);
        let mut ctx = FakeCtx { steps: vec![(fake_initial_token(), false)], mutual: true,
                                fail_step: Some(1), n: 0 };
        let err = c.krb_auth_sendauth_with(&mut ctx).expect_err("must fail");
        assert!(err.message().contains("mutual-auth verification failed"), "{}", err.message());
    }

    /// (#42) A verified AP-REP without the mutual flag is fatal too.
    #[cfg(unix)]
    #[test]
    fn sendauth_without_mutual_is_fatal() {
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(client);
        sendauth_server(&mut server);
        let mut ctx = FakeCtx { steps: vec![(fake_initial_token(), false), (vec![], true)],
                                mutual: false, fail_step: None, n: 0 };
        assert!(c.krb_auth_sendauth_with(&mut ctx).is_err());
    }

    /// Control: a complete, mutual context passes.
    #[cfg(unix)]
    #[test]
    fn sendauth_mutual_ok() {
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(client);
        sendauth_server(&mut server);
        let mut ctx = FakeCtx { steps: vec![(fake_initial_token(), false), (vec![], true)],
                                mutual: true, fail_step: None, n: 0 };
        c.krb_auth_sendauth_with(&mut ctx).expect("mutual auth must pass");
    }

    #[cfg(unix)]
    fn gss_ok_server(sock: &mut std::os::unix::net::UnixStream) {
        sock.write_all(b"R").unwrap();
        sock.write_all(&0i32.to_be_bytes()).unwrap();
    }

    /// (#42) GSS path: AUTH_OK before the context is complete is fatal.
    #[cfg(unix)]
    #[test]
    fn gss_auth_ok_with_incomplete_context_is_fatal() {
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(client);
        gss_ok_server(&mut server);
        let mut ctx = FakeCtx { steps: vec![(vec![1, 2], false)], mutual: true,
                                fail_step: None, n: 0 };
        let err = c.krb_auth_gss_with(&mut ctx).expect_err("must fail");
        assert!(err.message().contains("mutual authentication"), "{}", err.message());
    }

    /// (#42) GSS path: complete but not mutual is fatal; complete+mutual passes.
    #[cfg(unix)]
    #[test]
    fn gss_auth_ok_requires_mutual() {
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(client);
        gss_ok_server(&mut server);
        let mut ctx = FakeCtx { steps: vec![(vec![1], true)], mutual: false,
                                fail_step: None, n: 0 };
        assert!(c.krb_auth_gss_with(&mut ctx).is_err());

        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(client);
        gss_ok_server(&mut server);
        let mut ctx = FakeCtx { steps: vec![(vec![1], true)], mutual: true,
                                fail_step: None, n: 0 };
        c.krb_auth_gss_with(&mut ctx).expect("complete+mutual passes");
    }

    /// (#29) A load from a missing client file must answer the server with
    /// ERROR + int16-length message + int16-length object, report the file
    /// error, and leave the connection closed.
    /// (#292) The server's answer to the 12-byte frame, as measured live:
    /// 'x', the log-file exchange 'e' (an empty directory name and log
    /// stream here), 'E' "Transaction rolled back by client", 'Z'.
    const LOAD_LOG_NAME: &str = "rs292_load_log";
    fn failed_load_answer() -> Vec<u8> {
        let mut f = vec![b'x', 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0];   // marker + 4 bytes
        f.extend_from_slice(&[b'e', 0xFF, 0xFF, 0xFF, 0xFF]);
        let dir = std::env::temp_dir().to_string_lossy().into_owned();
        f.extend_from_slice(&((dir.len() + 1) as i32).to_be_bytes());   // directory, NUL counted
        f.extend_from_slice(dir.as_bytes());
        f.push(0);
        f.extend_from_slice(LOAD_LOG_NAME.as_bytes());     // log file name, NUL-terminated
        f.push(0);
        f.extend_from_slice(&1i32.to_be_bytes());          // log type
        f.extend_from_slice(&0i32.to_be_bytes());          // end of the log stream
        f.extend(error("ERROR:  Transaction rolled back by client"));
        f.extend(ready());
        f
    }

    /// The request of the server for a load of `fname`.
    fn load_request(fname: &str) -> Vec<u8> {
        let mut input = vec![b'l', 0xFF, 0xFF, 0xFF, 0xFF]; // 'l' + marker
        input.extend_from_slice(&[0, 0, 0, 0]);             // pad
        input.extend_from_slice(fname.as_bytes());
        input.push(0);
        input.extend_from_slice(&1i32.to_be_bytes());       // host version
        input.extend_from_slice(&0i32.to_be_bytes());       // format
        input.extend_from_slice(&16384i32.to_be_bytes());   // block size
        input
    }

    /// (#29, #292) A fake server that reads EXACTLY 12 bytes after the client
    /// version, as NPS does, and treats every later byte as a new command
    /// ("Socket command type g unknown": it ends the session). The old frame
    /// (message and file name) was longer, so this server closes on it; the
    /// fix sends the 12-byte frame and the session lives on.
    #[cfg(unix)]
    #[test]
    fn load_missing_file_sends_12_byte_frame_and_keeps_the_connection() {
        use std::io::Read;
        let (mut srv, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(cli);
        let fname = "/tmp/rs292_no_such_dir/missing.dat";
        let h = std::thread::spawn(move || {
            let p1 = read_p(&mut srv);
            srv.write_all(&load_request(fname)).unwrap();
            let mut ver = [0u8; 4];
            srv.read_exact(&mut ver).unwrap();              // the client version
            let mut frame = [0u8; 12];
            srv.read_exact(&mut frame).unwrap();            // exactly 12 bytes
            srv.set_read_timeout(Some(std::time::Duration::from_millis(300))).unwrap();
            let mut stray = [0u8; 1];
            let stray_ok = matches!(srv.read(&mut stray),
                Err(e) if matches!(e.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut));
            srv.set_read_timeout(None).unwrap();
            if !stray_ok {
                // A stray byte: NPS ends the session here.
                return (p1, String::new(), ver, frame, false);
            }
            srv.write_all(&failed_load_answer()).unwrap();
            let p2 = read_p(&mut srv);                      // the SAME session runs the next query
            srv.write_all(&select_answer("7")).unwrap();
            (p1, p2, ver, frame, true)
        });
        let err = c.query("SELECT 1").expect_err("the load must fail");
        assert!(err.message().contains("No such file"), "the local reason: {}", err.message());
        assert!(err.message().contains("Transaction rolled back by client"), "the server text: {}", err.message());
        assert!(!c.closed, "the connection must stay open");
        assert_eq!(first_value(c.query("SELECT 7")), "7", "the next query runs in step");
        let (p1, p2, ver, frame, no_stray) = h.join().unwrap();
        assert!(no_stray, "the client sent a byte after the 12-byte frame");
        assert_eq!((p1.as_str(), p2.as_str()), ("SELECT 1", "SELECT 7"));
        assert_eq!(ver, 1i32.to_be_bytes());
        assert_eq!(frame.to_vec(), hex12());
        let _ = std::fs::remove_file(std::env::temp_dir().join(format!("{LOAD_LOG_NAME}.nzlog")));
    }

    /// (#292) A transaction: the failed load is a server error, so the
    /// transaction is marked failed, as for any failed statement.
    #[cfg(unix)]
    #[test]
    fn failed_load_in_a_transaction_marks_it_failed() {
        let mut input = answer(&["BEGIN"]);
        input.extend(load_request("/tmp/rs292_no_such_dir/missing.dat"));
        input.extend(failed_load_answer());
        let (_server, mut c) = scripted(&input);
        c.begin().unwrap();
        let e = c.query("SELECT 1").unwrap_err();
        assert!(e.message().contains("No such file"), "{}", e.message());
        assert!(!c.closed && c.in_transaction() && c.transaction_failed());
        let _ = std::fs::remove_file(std::env::temp_dir().join(format!("{LOAD_LOG_NAME}.nzlog")));
    }

    /// (#292) The server never answers: the guard cancels at half of the
    /// deadline and at the full deadline, then the driver closes. The error
    /// keeps the local reason.
    #[cfg(unix)]
    #[test]
    fn failed_load_guard_cancels_twice_then_closes() {
        let (mut srv, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let mut c = fake_timed(cli, l.local_addr().unwrap());
        let h = std::thread::spawn(move || {
            use std::io::Read;
            read_p(&mut srv);
            srv.write_all(&load_request("/tmp/rs292_no_such_dir/missing.dat")).unwrap();
            let t0 = std::time::Instant::now();
            let (cs1, r1) = accept_cancel(&l);
            let at1 = t0.elapsed();
            drop(cs1);
            let (cs2, r2) = accept_cancel(&l);
            let at2 = t0.elapsed();
            drop(cs2);
            // no answer at all; the client closes
            let mut rest = Vec::new();
            let _ = srv.read_to_end(&mut rest);
            (r1, r2, at1, at2)
        });
        let e = c.query("SELECT 1").expect_err("no answer must fail");
        assert!(e.message().contains("No such file"), "{}", e.message());
        assert!(e.message().contains("closed the connection"), "{}", e.message());
        assert!(c.closed, "the guard closes at the full deadline");
        let (r1, r2, at1, at2) = h.join().unwrap();
        assert_eq!((r1, r2), (CANCEL_REQ, CANCEL_REQ));
        // drain = 1 s: first cancel at about 0.5 s, second at about 1 s
        // (upper bounds are loose: a loaded CI machine delays the accept)
        assert!(at1 >= std::time::Duration::from_millis(400) && at1 < at2, "{at1:?} {at2:?}");
        assert!(at2 >= std::time::Duration::from_millis(900) && at2 < std::time::Duration::from_secs(6), "{at2:?}");
    }

    /// (#635) Live: execute() of a multi-statement text gives the total.
    /// Same variables as live_292. It creates the table SW635_RS_T and
    /// drops it. Run: `cargo test live_635 -- --ignored --nocapture`.
    #[test]
    #[ignore = "live: needs SMARTWIRE_TEST_HOSTS and an NPS appliance"]
    fn live_635_execute_total() {
        let env = |k: &str| std::env::var(k).unwrap_or_default();
        let hosts = env("SMARTWIRE_TEST_HOSTS");
        assert!(!hosts.is_empty(), "set SMARTWIRE_TEST_HOSTS");
        let db = Some(env("SMARTWIRE_TEST_DB")).filter(|d| !d.is_empty()).unwrap_or_else(|| "SWTEST".into());
        for host in hosts.split(',') {
            let opts = ConnectOpts::new(host, &db, &env("SMARTWIRE_TEST_USER"), &env("SMARTWIRE_TEST_PASSWORD"));
            let mut c = Connection::connect(&opts).unwrap();
            c.execute("DROP TABLE SW635_RS_T IF EXISTS").unwrap();
            c.execute("CREATE TABLE SW635_RS_T (id INT, v INT) DISTRIBUTE ON (id)").unwrap();
            let total = c.execute(
                "INSERT INTO SW635_RS_T SELECT 1,0 UNION ALL SELECT 2,0 UNION ALL SELECT 3,0; \
                 UPDATE SW635_RS_T SET v=9 WHERE id<3; SELECT 1");
            let none = c.execute("CREATE TABLE SW635_RS_T2 (a INT)");
            c.execute("DROP TABLE SW635_RS_T2 IF EXISTS").unwrap();
            c.execute("DROP TABLE SW635_RS_T IF EXISTS").unwrap();
            println!("[{}] total={:?} ddl={:?}", host.split('.').next().unwrap_or(""), total, none);
            assert_eq!(total.unwrap(), 5, "{host}");
            assert_eq!(none.unwrap(), 0, "{host}");
        }
    }

    /// (#292) Live, on each appliance in SMARTWIRE_TEST_HOSTS (user and
    /// password in SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD, database
    /// in SMARTWIRE_TEST_DB, default SWTEST). A failed local-file load keeps
    /// the session. It creates the table SW292_RS_T and drops it at the end.
    /// Run: `cargo test live_292 -- --ignored --nocapture`.
    #[test]
    #[ignore = "live: needs SMARTWIRE_TEST_HOSTS and an NPS appliance"]
    fn live_292_failed_load_keeps_the_session() {
        let env = |k: &str| std::env::var(k).unwrap_or_default();
        let hosts = env("SMARTWIRE_TEST_HOSTS");
        assert!(!hosts.is_empty(), "set SMARTWIRE_TEST_HOSTS");
        let db = Some(env("SMARTWIRE_TEST_DB")).filter(|d| !d.is_empty()).unwrap_or_else(|| "SWTEST".into());
        let dir = std::env::temp_dir().join(format!("rs292_{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let missing = dir.join("missing.dat");
        let good = dir.join("good.dat");
        std::fs::write(&good, "1\n2\n3\n").unwrap();
        let load = |f: &std::path::Path| format!(
            "INSERT INTO SW292_RS_T SELECT * FROM EXTERNAL '{}' (a INT) USING (REMOTESOURCE 'odbc' DELIMITER '|')",
            f.display());
        for host in hosts.split(',') {
            let opts = ConnectOpts::new(host, &db, &env("SMARTWIRE_TEST_USER"), &env("SMARTWIRE_TEST_PASSWORD"));
            let mut c = Connection::connect(&opts).unwrap();
            c.execute("DROP TABLE SW292_RS_T IF EXISTS").unwrap();
            c.execute("CREATE TABLE SW292_RS_T (A INT)").unwrap();
            let count = |c: &mut Connection| first_value(c.query("SELECT COUNT(*) FROM SW292_RS_T"));

            // 1. A missing file, autocommit.
            let t0 = std::time::Instant::now();
            let e = c.query(&load(&missing)).unwrap_err();
            println!("[{host}] missing file: {}", e.message());
            assert!(e.message().contains("No such file") && e.message().contains("Transaction rolled back by client"), "{host}: {}", e.message());
            assert!(!c.closed, "{host}: the session stays open");
            assert_eq!(first_value(c.query("SELECT 7")), "7", "{host}: the same session runs on");
            assert_eq!(count(&mut c), "0", "{host}: no row stored");
            assert!(t0.elapsed().as_secs() < 5, "{host}: no deadline wait: {:?}", t0.elapsed());

            // 2. Inside a transaction: failed, and ROLLBACK ends it.
            c.begin().unwrap();
            c.execute("INSERT INTO SW292_RS_T VALUES (1)").unwrap();
            assert!(c.query(&load(&missing)).is_err(), "{host}");
            assert!(c.transaction_failed(), "{host}");
            c.rollback().unwrap();
            assert_eq!(count(&mut c), "0", "{host}: the row of the failed transaction is not stored");

            // 3. A refusal by local_data_dir: the same frame, the session kept.
            let root = dir.join("root");
            std::fs::create_dir_all(&root).unwrap();
            let mut o2 = opts.clone();
            o2.local_data_dir = Some(root.to_string_lossy().into_owned());
            let mut c2 = Connection::connect(&o2).unwrap();
            let e = c2.query(&load(&good)).unwrap_err();
            println!("[{host}] refused: {}", e.message());
            assert!(e.message().contains("outside") && e.message().contains("Transaction rolled back by client"), "{host}: {}", e.message());
            assert!(!c2.closed, "{host}");
            assert_eq!(first_value(c2.query("SELECT 8")), "8", "{host}: usable after the refusal");

            // 4. Control: a good load stores 3 rows.
            assert_eq!(c.execute(&load(&good)).unwrap(), 3, "{host}");
            c.execute("DROP TABLE SW292_RS_T").unwrap();
            println!("[{host}] PASS: 12-byte frame, session kept, SW292_RS_T dropped");
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// (#514) Live: with local_data_dir set, a good load (autocommit) returns
    /// no error, commits its rows, and the log file lands inside the folder.
    /// It creates SW514_RS_T and drops it at the end.
    /// Run: `cargo test live_514 -- --ignored --nocapture`.
    #[test]
    #[ignore = "live: needs SMARTWIRE_TEST_HOSTS and an NPS appliance"]
    fn live_514_good_load_with_local_data_dir() {
        let env = |k: &str| std::env::var(k).unwrap_or_default();
        let hosts = env("SMARTWIRE_TEST_HOSTS");
        assert!(!hosts.is_empty(), "set SMARTWIRE_TEST_HOSTS");
        let db = Some(env("SMARTWIRE_TEST_DB")).filter(|d| !d.is_empty()).unwrap_or_else(|| "SWTEST".into());
        let dir = std::env::temp_dir().join(format!("rs514_{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let good = dir.join("u1.csv");
        std::fs::write(&good, "1|a|2024-01-01\n2|b|2024-01-02\n3|c|2024-01-03\n").unwrap();
        for host in hosts.split(',') {
            let mut o = ConnectOpts::new(host, &db, &env("SMARTWIRE_TEST_USER"), &env("SMARTWIRE_TEST_PASSWORD"));
            o.local_data_dir = Some(dir.to_string_lossy().into_owned());
            let mut c = Connection::connect(&o).unwrap();
            c.execute("DROP TABLE SW514_RS_T IF EXISTS").unwrap();
            c.execute("CREATE TABLE SW514_RS_T (id INT, s VARCHAR(40), d DATE)").unwrap();
            let n = c.execute(&format!(
                "INSERT INTO SW514_RS_T SELECT * FROM EXTERNAL '{}' (id int, s varchar(40), d date) \
                 USING (REMOTESOURCE 'odbc' DELIMITER '|')", good.display())).expect("a good load must not fail");
            assert_eq!(n, 3, "{host}");
            assert_eq!(first_value(c.query("SELECT COUNT(*) FROM SW514_RS_T")), "3", "{host}");
            println!("[{host}] load OK, notices {:?}, files {:?}", c.notices,
                     std::fs::read_dir(&dir).unwrap().map(|e| e.unwrap().file_name()).collect::<Vec<_>>());
            c.execute("DROP TABLE SW514_RS_T").unwrap();
            for e in std::fs::read_dir(&dir).unwrap() {
                let p = e.unwrap().path();
                if p != good { let _ = std::fs::remove_file(p); }
            }
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// (#257) Live: the socket of a real connection has keepalive 60 / 15 / 4,
    /// the connection runs a query, and `tcp_keepalive = false` turns it off.
    /// Run: `cargo test live_257 -- --ignored --nocapture`.
    #[cfg(unix)]
    #[test]
    #[ignore = "live: needs SMARTWIRE_TEST_HOSTS and an NPS appliance"]
    fn live_257_tcp_keepalive() {
        let env = |k: &str| std::env::var(k).unwrap_or_default();
        let hosts = env("SMARTWIRE_TEST_HOSTS");
        assert!(!hosts.is_empty(), "set SMARTWIRE_TEST_HOSTS");
        let db = Some(env("SMARTWIRE_TEST_DB")).filter(|d| !d.is_empty()).unwrap_or_else(|| "SWTEST".into());
        for host in hosts.split(',') {
            let opts = ConnectOpts::new(host, &db, &env("SMARTWIRE_TEST_USER"), &env("SMARTWIRE_TEST_PASSWORD"));
            let mut c = Connection::connect(&opts).unwrap();
            assert_eq!(keepalive::read_back(c.fd), (1, 60, 15, 4), "{host}");
            assert_eq!(first_value(c.query("SELECT 5")), "5", "{host}");
            let mut o = opts.clone();
            o.tcp_keepalive = false;
            let c2 = Connection::connect(&o).unwrap();
            assert_eq!(keepalive::read_back(c2.fd).0, 0, "{host}: off");
            println!("[{host}] PASS: keepalive 60/15/4 on the live socket, off when asked");
        }
    }

    /// (#273) Live: a wrong database name shows the server's reason, and a
    /// wrong password still shows its own. Run:
    /// `cargo test live_273 -- --ignored --nocapture`.
    #[test]
    #[ignore = "live: needs SMARTWIRE_TEST_HOSTS and an NPS appliance"]
    fn live_273_wrong_database_shows_the_reason() {
        let env = |k: &str| std::env::var(k).unwrap_or_default();
        let hosts = env("SMARTWIRE_TEST_HOSTS");
        assert!(!hosts.is_empty(), "set SMARTWIRE_TEST_HOSTS");
        for host in hosts.split(',') {
            let t = std::time::Instant::now();
            let opts = ConnectOpts::new(host, "SW273_NO_SUCH_DB", &env("SMARTWIRE_TEST_USER"), &env("SMARTWIRE_TEST_PASSWORD"));
            let e = Connection::connect(&opts).err().expect("a wrong database must be refused");
            println!("[{host}] wrong database: {}", e.message());
            assert_eq!(e.message(), "authentication failed: FATAL 1:  Database \"SW273_NO_SUCH_DB\" does not exist.", "{host}");
            let opts = ConnectOpts::new(host, "SWTEST", &env("SMARTWIRE_TEST_USER"), "not-the-password");
            let e = Connection::connect(&opts).err().expect("a wrong password must be refused");
            println!("[{host}] wrong password: {}", e.message());
            assert!(e.message().contains("authentication failed: ") && !e.message().ends_with("failed: "), "{host}: {}", e.message());
            assert!(t.elapsed().as_secs() < 10, "{host}: no deadline wait");
        }
    }

    // ---- (#65) malformed server frames return Err, never panic --------------

    fn frame(tag: u8, body: &[u8]) -> Vec<u8> {
        let mut f = vec![tag, 0, 0, 0, 0];
        f.extend_from_slice(&(body.len() as i32).to_be_bytes());
        f.extend_from_slice(body);
        f
    }
    fn one_int_column() -> Vec<u8> {
        let mut b = 1i16.to_be_bytes().to_vec();
        b.extend_from_slice(b"a\0");
        b.extend_from_slice(&23i32.to_be_bytes());
        b.extend_from_slice(&4i16.to_be_bytes());
        b.extend_from_slice(&(-1i32).to_be_bytes());
        b.push(0);
        frame(b'T', &b)
    }
    fn dbos_desc(num_fields: i32, fields: &[[i32; 9]]) -> Vec<u8> {
        let mut b = Vec::new();
        for v in [0, 0, 0, 0, 0, 0, 0, 0, num_fields] { b.extend_from_slice(&v.to_be_bytes()); }
        for f in fields { for v in f { b.extend_from_slice(&v.to_be_bytes()); } }
        frame(b'X', &b)
    }
    /// Feed `input`, close the server side, run a query. The call must
    /// return a malformed-message Err (a panic fails the test) and close
    /// the connection.
    #[cfg(unix)]
    fn assert_malformed(input: &[u8], want: &str) -> std::os::unix::net::UnixStream {
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(client);
        server.write_all(input).unwrap();
        server.shutdown(std::net::Shutdown::Write).unwrap();
        let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| c.query("SELECT 1")));
        let err = r.expect("query must not panic").expect_err("query must fail");
        assert!(err.message().contains(want), "want {want:?} in: {}", err.message());
        assert!(c.closed, "connection must be closed after: {}", err.message());
        assert_eq!(c.query("SELECT 1").expect_err("closed").message(), "connection closed");
        server
    }

    /// (#670) A text 'D' row (a query with no FROM) gives BOOLEAN as
    /// true/false, as the table path does. NPS sends t/f. A column of another
    /// type keeps the text 't'.
    #[cfg(unix)]
    #[test]
    fn text_row_boolean_is_true_false() {
        let mut t = 3i16.to_be_bytes().to_vec();
        for (name, oid) in [("B", 16i32), ("F", 16), ("T", 25)] {
            t.extend_from_slice(name.as_bytes());
            t.push(0);
            t.extend_from_slice(&oid.to_be_bytes());
            t.extend_from_slice(&1i16.to_be_bytes());
            t.extend_from_slice(&(-1i32).to_be_bytes());
            t.push(0);
        }
        let mut d = vec![0b1110_0000u8];
        for v in ["t", "f", "t"] {
            d.extend_from_slice(&5i32.to_be_bytes());
            d.extend_from_slice(v.as_bytes());
        }
        let mut input = frame(b'T', &t);
        input.extend(frame(b'D', &d));
        input.extend(frame(b'C', b"SELECT 1\0"));
        input.extend(frame(b'Z', &[]));
        let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_conn(client);
        server.write_all(&input).unwrap();
        server.shutdown(std::net::Shutdown::Write).unwrap();
        let rs = c.query("SELECT true, false, 't'::varchar").expect("query").expect("rows");
        assert_eq!(rs.rows[0][0].as_deref(), Some("true"));
        assert_eq!(rs.rows[0][1].as_deref(), Some("false"));
        assert_eq!(rs.rows[0][2].as_deref(), Some("t"));
    }

    #[cfg(unix)]
    #[test]
    fn d_value_length_below_4_is_refused() {
        for incl in [0i32, 3, -1] {
            let mut body = vec![0x80];
            body.extend_from_slice(&incl.to_be_bytes());
            let mut input = one_int_column();
            input.extend(frame(b'D', &body));
            assert_malformed(&input, "'D' value length");
        }
        // a length past the end of the body
        let mut body = vec![0x80];
        body.extend_from_slice(&1000i32.to_be_bytes());
        let mut input = one_int_column();
        input.extend(frame(b'D', &body));
        assert_malformed(&input, "exceed");
    }

    #[cfg(unix)]
    #[test]
    fn dbos_offset_past_record_is_refused() {
        let mut input = one_int_column();
        input.extend(dbos_desc(1, &[[NZ_INT, 4, 4, 1000, 0, 0, 0, 1, 0]]));
        input.extend(frame(b'Y', &[0, 0, 0, 4, 0, 0, 0, 0]));
        assert_malformed(&input, "offset 1000");
    }

    #[cfg(unix)]
    #[test]
    fn dbos_descriptor_counts_and_sizes_are_bounded() {
        let mut input = one_int_column();
        input.extend(dbos_desc(i32::MAX, &[]));
        assert_malformed(&input, "dbos descriptor");
        let mut input = one_int_column();
        input.extend(dbos_desc(-1, &[]));
        assert_malformed(&input, "dbos descriptor");
        let mut input = one_int_column();
        input.extend(dbos_desc(1, &[[NZ_VARFIXEDCHAR, i32::MAX, 0, 0, 0, 0, 0, 0, 0]]));
        assert_malformed(&input, "dbos field");
    }

    #[cfg(unix)]
    #[test]
    fn dbos_varying_zero_length_chain_is_refused() {
        // varying field index i32::MAX over zero-length prefixes: the walk
        // must stop at the first prefix, not loop 2^31 times.
        let mut input = one_int_column();
        input.extend(dbos_desc(1, &[[NZ_VARCHAR, 10, 0, i32::MAX, 0, 0, 0, 0, 0]]));
        input.extend(frame(b'Y', &[0, 0, 0, 4, 0, 0, 0, 0]));
        let t = std::time::Instant::now();
        assert_malformed(&input, "below 2");
        assert!(t.elapsed() < std::time::Duration::from_secs(1), "walk took {:?}", t.elapsed());
    }

    #[cfg(unix)]
    #[test]
    fn huge_message_length_is_refused_before_allocation() {
        let mut input = vec![b'N', 0, 0, 0, 0];
        input.extend_from_slice(&i32::MAX.to_be_bytes());
        assert_malformed(&input, "exceeds");
    }

    #[cfg(unix)]
    #[test]
    fn load_bad_block_size_sends_error_frame() {
        use std::io::Read;
        for bs in [-1i32, 0, (1 << 24) + 1] {
            let mut input = vec![b'l', 0xFF, 0xFF, 0xFF, 0xFF];
            input.extend_from_slice(&[0, 0, 0, 0]);
            input.extend_from_slice(b"/dev/null\0");
            input.extend_from_slice(&1i32.to_be_bytes());
            input.extend_from_slice(&0i32.to_be_bytes());
            input.extend_from_slice(&bs.to_be_bytes());
            let (mut server, client) = std::os::unix::net::UnixStream::pair().unwrap();
            let mut c = fake_conn(client);
            server.write_all(&input).unwrap();
            server.shutdown(std::net::Shutdown::Write).unwrap();
            let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| c.query("SELECT 1")));
            let err = r.expect("must not panic").expect_err("the load must fail");
            assert!(err.message().contains("bad block size"), "{bs}: {}", err.message());
            assert!(c.closed);
            drop(c);
            let mut got = Vec::new();
            server.read_to_end(&mut got).unwrap();
            let p_len = 5 + "SELECT 1".len() + 1;
            assert_eq!(&got[p_len + 4..p_len + 8], &2i32.to_be_bytes(), "{bs}: EXTAB_SOCK_ERROR");
        }
    }

    // ---- (#158) scripted-server helpers ------------------------------------

    /// A connection whose server already wrote `input` (the answers to every
    /// query of the test, in order). The server side stays open, so the
    /// test can read what the client sent.
    #[cfg(unix)]
    fn scripted(input: &[u8]) -> (std::os::unix::net::UnixStream, Connection) {
        let (server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        // A thread writes, so a script larger than the socket buffer cannot block.
        let mut w = server.try_clone().unwrap();
        let input = input.to_vec();
        std::thread::spawn(move || {
            let _ = w.write_all(&input);
            let _ = w.shutdown(std::net::Shutdown::Write);
        });
        (server, fake_conn(client))
    }
    /// Every query the client sent, as text, after the connection is dropped.
    #[cfg(unix)]
    fn sent_queries(mut server: std::os::unix::net::UnixStream, c: Connection) -> Vec<String> {
        use std::io::Read;
        drop(c);
        let mut got = Vec::new();
        server.read_to_end(&mut got).unwrap();
        got.split(|b| *b == 0).filter(|s| s.len() > 5 && s[0] == b'P')
            .map(|s| String::from_utf8_lossy(&s[5..]).into_owned()).collect()
    }
    fn ready() -> Vec<u8> { frame(b'Z', &[]) }
    /// EmptyQueryResponse as measured on NPS 7.2 and 11.2 (SQL "\0"): the
    /// marker, an int32 length 1 and a 1-byte body. 'Z' follows.
    fn empty_query() -> Vec<u8> { vec![b'I', 0xff, 0xff, 0xff, 0xff, 0, 0, 0, 1, 0] }
    fn measured_ready() -> Vec<u8> { vec![b'Z', 0xff, 0xff, 0xff, 0xff, 0, 0, 0, 0] }
    fn tag(t: &str) -> Vec<u8> { frame(b'C', format!("{t}\0").as_bytes()) }
    fn notice(t: &str) -> Vec<u8> { frame(b'N', format!("{t}\0").as_bytes()) }
    fn error(t: &str) -> Vec<u8> { frame(b'E', format!("{t}\0").as_bytes()) }
    /// The full answer to `SELECT <v>`: one int column, one row, tag, ready.
    fn select_answer(v: &str) -> Vec<u8> {
        let mut f = one_int_column();
        f.extend(select_rows(&[v]));
        f.extend(tag("SELECT"));
        f.extend(ready());
        f
    }
    fn select_rows(vals: &[&str]) -> Vec<u8> {
        let mut f = Vec::new();
        for v in vals {
            let mut body = vec![0x80];
            body.extend_from_slice(&((v.len() + 4) as i32).to_be_bytes());
            body.extend_from_slice(v.as_bytes());
            f.extend(frame(b'D', &body));
        }
        f
    }
    fn first_value(r: Result<Option<Rows>>) -> String {
        let rows = r.expect("query must succeed").expect("query must return rows");
        rows.rows[0][0].clone().expect("not NULL")
    }

    // ---- (#158 A) empty, blank and comment-only SQL ------------------------

    /// NPS answers SQL that is empty for the server with 'I' and THEN 'Z'.
    /// Returning at 'I' left the 'Z' in the stream: the next query read it
    /// as its answer, and every later query read the answer of the one
    /// before.
    #[cfg(unix)]
    #[test]
    fn comment_only_sql_keeps_the_connection_in_step() {
        let mut input = empty_query();
        input.extend(ready());
        input.extend(select_answer("42"));
        input.extend(select_answer("43"));
        let (_server, mut c) = scripted(&input);
        assert!(c.query("-- c").expect("comment-only SQL is no error").is_none());
        assert_eq!(first_value(c.query("SELECT 42")), "42");
        assert_eq!(first_value(c.query("SELECT 43")), "43");
    }

    // ---- (#158 C) notices --------------------------------------------------

    /// EXPLAIN and SHOW answer only with NoticeResponse 'N'. The driver
    /// skipped every 'N', so both returned Ok(None) with no text.
    #[cfg(unix)]
    #[test]
    fn notices_are_kept_per_statement() {
        let mut input = notice("NOTICE:  QUERY PLAN:");
        input.extend(notice("NOTICE:  Node 1. [SPU Sequential Scan]"));
        input.extend(tag("EXPLAIN"));
        input.extend(ready());
        input.extend(notice("NOTICE:  DATESTYLE is ISO with US (NonEuropean) conventions"));
        input.extend(tag("SHOW"));
        input.extend(ready());
        input.extend(select_answer("1"));
        input.extend(notice("NOTICE:  before the error"));
        input.extend(error("ERROR:  boom"));
        input.extend(ready());
        let (_server, mut c) = scripted(&input);
        assert!(c.query("EXPLAIN SELECT 1").unwrap().is_none());
        assert_eq!(c.notices(), ["NOTICE:  QUERY PLAN:", "NOTICE:  Node 1. [SPU Sequential Scan]"]);
        assert!(c.query("SHOW DATESTYLE").unwrap().is_none());
        assert_eq!(c.notices(), ["NOTICE:  DATESTYLE is ISO with US (NonEuropean) conventions"]);
        assert_eq!(first_value(c.query("SELECT 1")), "1");
        assert!(c.notices().is_empty(), "notices are per statement");
        assert!(c.query("SELECT boom").is_err());
        assert_eq!(c.notices(), ["NOTICE:  before the error"], "a failed statement keeps its notices");
    }

    /// At most MAX_NOTICES notices per statement; the oldest ones drop.
    #[cfg(unix)]
    #[test]
    fn notices_are_capped_and_keep_the_newest() {
        let mut input = Vec::new();
        for i in 0..150 { input.extend(notice(&format!("n{i}"))); }
        input.extend(tag("GROOM"));
        input.extend(ready());
        let (_server, mut c) = scripted(&input);
        c.query("GROOM TABLE t").unwrap();
        assert_eq!(c.notices().len(), MAX_NOTICES);
        assert_eq!(c.notices()[0], "n50");
        assert_eq!(c.notices()[MAX_NOTICES - 1], "n149");
    }

    // ---- (#158 D) multi-statement SQL ---------------------------------------

    fn two_selects() -> Vec<u8> {
        let mut f = one_int_column();
        f.extend(select_rows(&["1"]));
        f.extend(tag("SELECT"));
        f.extend(one_int_column());
        f.extend(select_rows(&["2", "22"]));
        f.extend(tag("SELECT"));
        f.extend(ready());
        f
    }

    /// `query` returns ONE result set. For SQL that gives two or more, it
    /// returned the last one only and dropped the others in silence. It
    /// must refuse, name query_all, and keep the connection in step.
    #[cfg(unix)]
    #[test]
    fn query_refuses_more_than_one_result_set() {
        let mut input = two_selects();
        input.extend(select_answer("3"));
        let (_server, mut c) = scripted(&input);
        let e = c.query("SELECT 1; SELECT 2").expect_err("two result sets must not read as one");
        assert!(e.message().contains("query_all"), "{}", e.message());
        assert_eq!(first_value(c.query("SELECT 3")), "3");
    }

    /// query_all returns every result set and every update count, in order.
    #[cfg(unix)]
    #[test]
    fn query_all_returns_every_result_in_order() {
        let mut input = two_selects();
        input.extend(tag("INSERT 0 5"));
        input.extend(one_int_column());
        input.extend(select_rows(&["3"]));
        input.extend(tag("SELECT"));
        input.extend(tag("UPDATE 2"));
        input.extend(ready());
        input.extend(tag("INSERT 0 5"));
        input.extend(select_answer("4"));
        let (_server, mut c) = scripted(&input);
        let r = c.query_all("SELECT 1; SELECT 2").unwrap();
        assert_eq!(r.len(), 2);
        assert_eq!(r[0].rows.as_ref().unwrap().rows, vec![vec![Some("1".to_string())]]);
        assert_eq!(r[1].rows.as_ref().unwrap().rows,
                   vec![vec![Some("2".to_string())], vec![Some("22".to_string())]]);
        let r = c.query_all("INSERT ...; SELECT 3; UPDATE ...").unwrap();
        assert_eq!(r.len(), 3);
        assert!(r[0].rows.is_none());
        assert_eq!((r[0].tag.as_str(), r[0].update_count), ("INSERT 0 5", 5));
        assert_eq!(r[1].rows.as_ref().unwrap().rows[0][0].as_deref(), Some("3"));
        assert_eq!((r[2].tag.as_str(), r[2].update_count), ("UPDATE 2", 2));
        assert_eq!(c.last_update_count, 7, "#635: the total of INSERT 5 and UPDATE 2");
        // query() accepts one result set among statements without rows
        assert_eq!(first_value(c.query("INSERT ...; SELECT 4")), "4");
        assert!(c.take_partial_results().is_empty());
    }

    /// (#635) execute() of a text with several statements gives the total
    /// of its INSERT, UPDATE and DELETE counts; with none of them, the
    /// count of the last statement.
    #[cfg(unix)]
    #[test]
    fn execute_total_of_the_dml_statements() {
        let mut input = tag("INSERT 0 3");
        input.extend(tag("UPDATE 2"));
        input.extend(one_int_column());
        input.extend(select_rows(&["1"]));
        input.extend(tag("SELECT"));
        input.extend(ready());
        input.extend(tag("DELETE 4"));
        input.extend(tag("INSERT 0 1"));
        input.extend(ready());
        input.extend(tag("CREATE TABLE"));
        input.extend(ready());
        let (_server, mut c) = scripted(&input);
        assert_eq!(c.execute("INSERT ...; UPDATE ...; SELECT 1").unwrap(), 5);
        assert_eq!(c.execute("DELETE ...; INSERT ...").unwrap(), 5);
        assert_eq!(c.execute("CREATE TABLE t(a int)").unwrap(), 0);
    }

    /// An error in statement k: the error is returned, the results of the
    /// statements before it stay readable, and the connection stays in step.
    #[cfg(unix)]
    #[test]
    fn query_all_error_keeps_earlier_results() {
        let mut input = one_int_column();
        input.extend(select_rows(&["1"]));
        input.extend(tag("SELECT"));
        input.extend(tag("INSERT 0 1"));
        input.extend(error("ERROR:  Divide by 0"));
        input.extend(ready());
        input.extend(select_answer("5"));
        let (_server, mut c) = scripted(&input);
        let e = c.query_all("SELECT 1; INSERT ...; SELECT 1/0; SELECT 9").expect_err("must fail");
        assert!(e.message().contains("Divide by 0"), "{}", e.message());
        let part = c.take_partial_results();
        assert_eq!(part.len(), 2);
        assert_eq!(part[0].rows.as_ref().unwrap().rows[0][0].as_deref(), Some("1"));
        assert_eq!(part[1].update_count, 1);
        assert!(c.take_partial_results().is_empty(), "taken once");
        assert_eq!(first_value(c.query("SELECT 5")), "5");
    }

    // ---- (#816) streaming rows ---------------------------------------------

    fn int_rows(from: usize, to: usize) -> Vec<u8> {
        let vals: Vec<String> = (from..=to).map(|i| i.to_string()).collect();
        select_rows(&vals.iter().map(String::as_str).collect::<Vec<_>>())
    }

    /// The iterator gives the rows in order and the column list before the
    /// first row. After the end, the connection answers the next query.
    #[cfg(unix)]
    #[test]
    fn query_iter_yields_rows_816() {
        let mut input = one_int_column();
        input.extend(int_rows(1, 3));
        input.extend(tag("SELECT"));
        input.extend(ready());
        input.extend(select_answer("42"));
        let (_server, mut c) = scripted(&input);
        let mut it = c.query_iter("SELECT a FROM t").unwrap();
        assert_eq!(it.columns().len(), 1);
        let got: Vec<String> = it.by_ref().map(|r| r.unwrap()[0].clone().unwrap()).collect();
        assert_eq!(got, ["1", "2", "3"]);
        assert!(it.next().is_none(), "fused after the end");
        drop(it);
        assert_eq!(first_value(c.query("SELECT 42")), "42");
    }

    /// The rows come from the socket as the caller asks for them. The
    /// server here holds the rest of the answer back until the caller got
    /// row 1. A driver that read the whole answer first would wait for the
    /// rest, hit the read timeout, and fail.
    #[cfg(unix)]
    #[test]
    fn query_iter_reads_lazily_816() {
        let (server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        client.set_read_timeout(Some(std::time::Duration::from_secs(3))).unwrap();
        let mut w = server.try_clone().unwrap();
        let (tx, rx) = std::sync::mpsc::channel::<()>();
        std::thread::spawn(move || {
            let mut first = one_int_column();
            first.extend(int_rows(1, 1));
            let _ = w.write_all(&first);
            rx.recv().unwrap();
            let mut rest = int_rows(2, 2);
            rest.extend(tag("SELECT"));
            rest.extend(ready());
            let _ = w.write_all(&rest);
        });
        let mut c = fake_conn(client);
        let mut it = c.query_iter("SELECT a FROM t").unwrap();
        assert_eq!(it.next().unwrap().unwrap()[0].as_deref(), Some("1"));
        tx.send(()).unwrap();
        assert_eq!(it.next().unwrap().unwrap()[0].as_deref(), Some("2"));
        assert!(it.next().is_none());
        drop(server);
    }

    /// A drop before the end reads the rest of the answer to 'Z' (#188:
    /// never close the socket in the middle of an answer). The connection
    /// stays open and in step.
    #[cfg(unix)]
    #[test]
    fn query_iter_early_drop_drains_816() {
        let mut input = one_int_column();
        input.extend(int_rows(1, 1000));
        input.extend(tag("SELECT"));
        input.extend(ready());
        input.extend(select_answer("42"));
        let (_server, mut c) = scripted(&input);
        {
            let it = c.query_iter("SELECT a FROM t").unwrap();
            assert_eq!(it.take(10).count(), 10);
        }
        assert!(!c.closed, "the drop must not close the connection");
        assert_eq!(first_value(c.query("SELECT 42")), "42");
    }

    /// (#816) A slow server after an early end: each gap is below the
    /// drain_timeout, the whole rest takes longer. The limit starts again
    /// at each message, so the drain ends normally and the connection stays.
    #[cfg(unix)]
    #[test]
    fn query_iter_drain_slow_server_no_error_816() {
        use std::io::Write;
        let (server, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let mut c = fake_timed(cli, l.local_addr().unwrap());
        c.set_drain_timeout(std::time::Duration::from_millis(400)).unwrap();
        let mut w = server.try_clone().unwrap();
        std::thread::spawn(move || {
            let mut first = one_int_column();
            first.extend(int_rows(1, 1));
            w.write_all(&first).unwrap();
            for i in 2..=6 {
                std::thread::sleep(std::time::Duration::from_millis(200));
                w.write_all(&int_rows(i, i)).unwrap();
            }
            let mut end = tag("SELECT");
            end.extend(ready());
            end.extend(select_answer("42"));
            w.write_all(&end).unwrap();
        });
        let mut it = c.query_iter("SELECT a FROM t").unwrap();
        assert!(it.next().unwrap().is_ok());
        let t0 = std::time::Instant::now();
        it.finish().expect("a slow but live drain must not fail");
        assert!(t0.elapsed() > std::time::Duration::from_millis(800), "the rest took longer than the limit");
        assert!(!c.closed);
        assert_eq!(first_value(c.query("SELECT 42")), "42");
        drop(server);
    }

    /// (#816) A silent server after an early end: the drain fails after the
    /// drain_timeout, the connection closes, the error says what the server
    /// may still do, and NO cancel request goes out.
    #[cfg(unix)]
    #[test]
    fn query_iter_drain_silent_server_closes_no_cancel_816() {
        use std::io::Write;
        let (mut server, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        // A guard against a hang when the limit is missing: the socket read
        // fails after 5 s, without the text that the test asserts.
        cli.set_read_timeout(Some(std::time::Duration::from_secs(5))).unwrap();
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        l.set_nonblocking(true).unwrap();
        let mut c = fake_timed(cli, l.local_addr().unwrap());
        c.set_drain_timeout(std::time::Duration::from_millis(300)).unwrap();
        let mut first = one_int_column();
        first.extend(int_rows(1, 2));
        server.write_all(&first).unwrap();
        let mut it = c.query_iter("SELECT a FROM t").unwrap();
        assert!(it.next().unwrap().is_ok());
        let e = it.finish().expect_err("a silent server must fail the drain");
        let m = e.message();
        assert!(m.contains("drain_timeout") && m.contains("may still run the statement")
                && m.contains("rolls back an open transaction"), "{m}");
        assert!(c.closed, "the driver must close the connection");
        assert!(l.accept().is_err(), "an early end must never send a cancel");
        drop(server);
    }

    /// (#816) The option: default 60 s, a set value, and zero refused.
    #[cfg(unix)]
    #[test]
    fn drain_timeout_option_816() {
        assert_eq!(ConnectOpts::default().drain_timeout, std::time::Duration::from_secs(60));
        assert_eq!(ConnectOpts::new_kerberos("h", "d", "u").drain_timeout, std::time::Duration::from_secs(60));
        let o = ConnectOpts { drain_timeout: std::time::Duration::ZERO, ..ConnectOpts::new("127.0.0.1", "d", "u", "p") };
        let e = Connection::connect(&o).err().expect("zero must be refused");
        assert!(e.message().contains("drain_timeout"), "{}", e.message());
        let (_s, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut c = fake_timed(cli, "127.0.0.1:9".parse().unwrap());
        assert_eq!(c.drain_timeout(), std::time::Duration::from_secs(60));
        c.set_drain_timeout(std::time::Duration::from_secs(5)).unwrap();
        assert_eq!(c.drain_timeout(), std::time::Duration::from_secs(5));
        assert!(c.set_drain_timeout(std::time::Duration::ZERO).is_err());
    }

    /// A server error in the middle of the rows ends the iterator with the
    /// error (with its SQLSTATE), and the connection stays in step.
    #[cfg(unix)]
    #[test]
    fn query_iter_error_mid_stream_816() {
        let mut input = one_int_column();
        input.extend(int_rows(1, 2));
        input.extend(error("ERROR:  Divide by 0"));
        input.extend(ready());
        input.extend(select_answer("42"));
        let (_server, mut c) = scripted(&input);
        let mut it = c.query_iter("SELECT 1/(a-3) FROM t").unwrap();
        assert!(it.next().unwrap().is_ok());
        assert!(it.next().unwrap().is_ok());
        let e = it.next().unwrap().expect_err("the error must reach the caller");
        assert_eq!(e.sqlstate(), Some("22012"), "{}", e.message());
        assert!(it.next().is_none());
        drop(it);
        assert_eq!(first_value(c.query("SELECT 42")), "42");
    }

    /// The iterator streams ONE result set. SQL with two gives an error
    /// after the rows of the first, as query() does, and stays in step.
    #[cfg(unix)]
    #[test]
    fn query_iter_refuses_second_result_set_816() {
        let mut input = select_answer("1");
        input.truncate(input.len() - ready().len());
        input.extend(one_int_column());
        input.extend(int_rows(2, 2));
        input.extend(tag("SELECT"));
        input.extend(ready());
        input.extend(select_answer("42"));
        let (_server, mut c) = scripted(&input);
        let got: Vec<Result<Vec<Option<String>>>> = c.query_iter("SELECT 1; SELECT 2").unwrap().collect();
        assert_eq!(got.len(), 2, "{got:?}");
        assert_eq!(got[0].as_ref().unwrap()[0].as_deref(), Some("1"));
        assert!(got[1].as_ref().unwrap_err().message().contains("2 result sets"), "{got:?}");
        assert_eq!(first_value(c.query("SELECT 42")), "42");
    }

    /// A statement with no rows gives an empty iterator and its tag; the
    /// client-side refusals send nothing.
    #[cfg(unix)]
    #[test]
    fn query_iter_no_rows_and_refusals_816() {
        let mut input = answer(&["INSERT 0 3"]);
        input.extend(select_answer("42"));
        let (server, mut c) = scripted(&input);
        assert!(c.query_iter("   ").is_err());
        let mut it = c.query_iter("INSERT INTO t SELECT 1").unwrap();
        assert!(it.columns().is_empty());
        assert!(it.next().is_none());
        drop(it);
        assert_eq!(c.last_update_count, 3);
        assert_eq!(first_value(c.query("SELECT 42")), "42");
        assert_eq!(sent_queries(server, c), ["INSERT INTO t SELECT 1", "SELECT 42"]);
    }

    /// (#816 review) The link is lost after the COMMIT tag of a single
    /// COMMIT. The server committed (#247), so query() gives Ok. query_iter
    /// must give the same outcome and never panic.
    #[cfg(unix)]
    #[test]
    fn query_iter_commit_tag_then_lost_link_816() {
        let (_s1, mut a) = scripted(&tag("COMMIT"));
        a.in_tx = true;
        let whole = a.query("COMMIT");
        let (_s2, mut b) = scripted(&tag("COMMIT"));
        b.in_tx = true;
        let it = b.query_iter("COMMIT");
        assert_eq!(whole.is_ok(), it.is_ok(), "query: {whole:?}");
        let mut it = it.expect("a committed COMMIT is no error");
        assert!(it.next().is_none());
        drop(it);
        assert!(b.closed && a.closed, "the link is lost");
    }

    /// finish() drains the rest and gives the outcome of the statement.
    #[cfg(unix)]
    #[test]
    fn query_iter_finish_reports_816() {
        let mut input = one_int_column();
        input.extend(int_rows(1, 5));
        input.extend(error("ERROR:  Divide by 0"));
        input.extend(ready());
        let (_server, mut c) = scripted(&input);
        let mut it = c.query_iter("SELECT a FROM t").unwrap();
        it.next().unwrap().unwrap();
        let e = it.finish().expect_err("the drain met the server error");
        assert_eq!(e.sqlstate(), Some("22012"));
        assert!(!c.closed);
    }

    // ---- (#817) SQLSTATE of a server error ----------------------------------

    /// NPS sends no SQLSTATE in its error frame. The driver maps the text
    /// with the rows of error-rules.json, so a caller can tell a missing
    /// table from a value that is too long without a parse of English text.
    #[cfg(unix)]
    #[test]
    fn server_error_carries_sqlstate_817() {
        let mut input = failed_answer("ERROR:  relation does not exist SWTEST.ADMIN.NO_SUCH_TAB_XYZ");
        input.extend(failed_answer("ERROR:  Divide by 0"));
        input.extend(failed_answer("ERROR:  something with no rule"));
        input.extend(select_answer("1"));
        let (_server, mut c) = scripted(&input);
        let e = c.query("select * from no_such_tab_xyz").expect_err("must fail");
        assert_eq!(e.sqlstate(), Some("42P01"), "{}", e.message());
        // The text stays exactly as the server sent it: the code is beside it.
        assert_eq!(e.to_string(), "ERROR:  relation does not exist SWTEST.ADMIN.NO_SUCH_TAB_XYZ");
        assert_eq!(e.message(), e.to_string());
        let e = c.query("select 1/0").expect_err("must fail");
        assert_eq!(e.sqlstate(), Some("22012"), "{}", e.message());
        // A text that no rule matches has no code: never a guessed one.
        let e = c.query("select x").expect_err("must fail");
        assert_eq!(e.sqlstate(), None, "{}", e.message());
        assert_eq!(first_value(c.query("SELECT 1")), "1");
    }

    // ---- (#158 B) transactions ---------------------------------------------

    fn answer(tags: &[&str]) -> Vec<u8> {
        let mut f = Vec::new();
        for t in tags { f.extend(tag(t)); }
        f.extend(ready());
        f
    }
    fn failed_answer(msg: &str) -> Vec<u8> {
        let mut f = error(msg);
        f.extend(ready());
        f
    }

    /// After an error in a transaction NPS ignores every statement (tag
    /// *ABORT STATE*, no error) and answers COMMIT with "COMMIT" but rolls
    /// back. The driver must refuse the statements (25P02, not sent) and
    /// turn COMMIT into ROLLBACK plus an error (40000).
    #[cfg(unix)]
    #[test]
    fn statements_after_a_transaction_error_are_refused() {
        let mut input = answer(&["BEGIN"]);
        input.extend(answer(&["INSERT 0 1"]));
        input.extend(failed_answer("ERROR:  Divide by 0"));
        input.extend(answer(&["ROLLBACK"]));      // the answer to the ROLLBACK the driver sends
        input.extend(select_answer("6"));
        let (server, mut c) = scripted(&input);
        c.execute("BEGIN").unwrap();
        c.execute("INSERT INTO t VALUES (1)").unwrap();
        assert!(c.query("SELECT 1/0").is_err());
        for sql in ["SELECT 5", "INSERT INTO t VALUES (2)", " /* c */ select 7"] {
            let e = c.query(sql).expect_err("a statement in an aborted transaction must fail");
            assert!(e.message().starts_with("[25P02]"), "{sql}: {}", e.message());
        }
        let e = c.execute("COMMIT").expect_err("COMMIT of a failed transaction must fail");
        assert!(e.message().starts_with("[40000]"), "{}", e.message());
        assert_eq!(first_value(c.query("SELECT 6")), "6", "the rollback ended the failed state");
        assert_eq!(sent_queries(server, c),
                   ["BEGIN", "INSERT INTO t VALUES (1)", "SELECT 1/0", "ROLLBACK", "SELECT 6"]);
    }

    /// A statement that comes back with the *ABORT STATE* tag was ignored
    /// by the server: it must be an error, never Ok.
    #[cfg(unix)]
    #[test]
    fn abort_state_tag_is_an_error() {
        let mut input = answer(&["BEGIN"]);
        input.extend(answer(&["*ABORT STATE*"]));
        input.extend(answer(&["ROLLBACK"]));
        input.extend(select_answer("1"));
        let (_server, mut c) = scripted(&input);
        c.execute("BEGIN").unwrap();
        let e = c.query("SELECT 5").expect_err("*ABORT STATE* must not read as success");
        assert!(e.message().starts_with("[25P02]"), "{}", e.message());
        c.execute("ROLLBACK").expect("ROLLBACK is allowed in a failed transaction");
        assert_eq!(first_value(c.query("SELECT 1")), "1");
    }

    /// "BEGIN; <bad>" in one call: BEGIN applied, then the error. The
    /// transaction is open AND failed.
    #[cfg(unix)]
    #[test]
    fn begin_then_error_in_one_call_leaves_a_failed_transaction() {
        let mut input = tag("BEGIN");
        input.extend(failed_answer("ERROR:  bad"));
        let (server, mut c) = scripted(&input);
        assert!(c.query("BEGIN; SELECT bad").is_err());
        assert!(c.query("SELECT 1").unwrap_err().message().starts_with("[25P02]"));
        assert_eq!(sent_queries(server, c), ["BEGIN; SELECT bad"]);
    }

    /// begin/commit/rollback are real and repeatable on one connection: the
    /// second and third transaction after a commit are real too (#146).
    #[cfg(unix)]
    #[test]
    fn transaction_api_is_repeatable() {
        let mut input = Vec::new();
        for end in ["COMMIT", "ROLLBACK", "COMMIT"] {
            input.extend(answer(&["BEGIN"]));
            input.extend(answer(&["INSERT 0 1"]));
            input.extend(answer(&[end]));
        }
        let (server, mut c) = scripted(&input);
        for (i, end) in ["COMMIT", "ROLLBACK", "COMMIT"].iter().enumerate() {
            assert!(!c.in_transaction());
            c.begin().unwrap();
            assert!(c.in_transaction(), "transaction {i}");
            assert_eq!(c.execute("INSERT INTO t VALUES (1)").unwrap(), 1);
            if *end == "COMMIT" { c.commit().unwrap() } else { c.rollback().unwrap() }
            assert!(!c.in_transaction() && !c.transaction_failed());
        }
        // commit with no open transaction is an error; rollback is a no-op
        assert_eq!(c.commit().unwrap_err().sqlstate(), Some("25000"));
        c.rollback().unwrap();
        assert_eq!(sent_queries(server, c), ["BEGIN", "INSERT INTO t VALUES (1)", "COMMIT",
            "BEGIN", "INSERT INTO t VALUES (1)", "ROLLBACK",
            "BEGIN", "INSERT INTO t VALUES (1)", "COMMIT"]);
    }

    /// commit() of a failed transaction sends ROLLBACK and returns 40000.
    #[cfg(unix)]
    #[test]
    fn commit_of_a_failed_transaction_rolls_back() {
        let mut input = answer(&["BEGIN"]);
        input.extend(failed_answer("ERROR:  Divide by 0"));
        input.extend(answer(&["ROLLBACK"]));
        let (server, mut c) = scripted(&input);
        c.begin().unwrap();
        assert!(c.query("SELECT 1/0").is_err());
        assert!(c.transaction_failed());
        assert_eq!(c.query("SELECT 5").unwrap_err().sqlstate(), Some("25P02"));
        assert_eq!(c.begin().unwrap_err().sqlstate(), Some("25P02"));
        assert_eq!(c.commit().unwrap_err().sqlstate(), Some("40000"));
        assert!(!c.in_transaction() && !c.transaction_failed());
        assert_eq!(sent_queries(server, c), ["BEGIN", "SELECT 1/0", "ROLLBACK"]);
    }

    /// A nested begin() is refused and sends nothing.
    #[cfg(unix)]
    #[test]
    fn nested_begin_is_refused() {
        let (server, mut c) = scripted(&answer(&["BEGIN"]));
        c.begin().unwrap();
        assert_eq!(c.begin().unwrap_err().sqlstate(), Some("25001"));
        assert!(c.in_transaction());
        assert_eq!(sent_queries(server, c), ["BEGIN"]);
    }

    /// The Transaction guard rolls back when it is dropped without commit,
    /// and commit() through the guard commits.
    #[cfg(unix)]
    #[test]
    fn transaction_guard_rolls_back_on_drop() {
        let mut input = answer(&["BEGIN"]);
        input.extend(answer(&["INSERT 0 1"]));
        input.extend(answer(&["ROLLBACK"]));
        input.extend(answer(&["BEGIN"]));
        input.extend(answer(&["INSERT 0 1"]));
        input.extend(answer(&["COMMIT"]));
        let (server, mut c) = scripted(&input);
        {
            let mut tx = c.transaction().unwrap();
            tx.execute("INSERT INTO t VALUES (1)").unwrap();
            // dropped here: no commit
        }
        assert!(!c.in_transaction());
        let mut tx = c.transaction().unwrap();
        tx.execute("INSERT INTO t VALUES (2)").unwrap();
        tx.commit().unwrap();
        assert!(!c.in_transaction());
        assert_eq!(sent_queries(server, c), ["BEGIN", "INSERT INTO t VALUES (1)", "ROLLBACK",
            "BEGIN", "INSERT INTO t VALUES (2)", "COMMIT"]);
    }

    #[test]
    fn first_keyword_detection() {
        for (sql, kw, want) in [("ROLLBACK", "ROLLBACK", true), ("  rollback work", "ROLLBACK", true),
            ("-- x\n/* y */ Rollback;", "ROLLBACK", true), ("ROLLBACKX", "ROLLBACK", false),
            ("/* open", "ROLLBACK", false), ("SELECT 1; ROLLBACK", "ROLLBACK", false),
            ("commit", "COMMIT", true), ("COMMIT_X", "COMMIT", false), ("", "COMMIT", false)] {
            assert_eq!(first_keyword_is(sql, kw), want, "{sql:?}");
        }
    }

    // ---- (#158 review) ------------------------------------------------------

    /// A client-side refusal sends nothing, so it must not fail the
    /// server transaction (review item 1).
    #[cfg(unix)]
    #[test]
    fn client_refusal_does_not_fail_the_transaction() {
        let mut input = answer(&["BEGIN"]);
        input.extend(answer(&["COMMIT"]));
        let (server, mut c) = scripted(&input);
        c.begin().unwrap();
        assert!(c.query("   ").is_err());
        assert!(!c.transaction_failed(), "nothing was sent, the transaction is healthy");
        c.commit().expect("the healthy transaction commits");
        assert_eq!(sent_queries(server, c), ["BEGIN", "COMMIT"]);
    }

    fn refused_unload(path: &str) -> Vec<u8> {
        let mut f = vec![b'u', 0, 0, 0, 0];
        f.extend_from_slice(&[0u8; 26]);
        f.extend_from_slice(&(path.len() as i32).to_be_bytes());
        f.extend_from_slice(path.as_bytes());
        f
    }
    fn contained(c: &mut Connection) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("sw158_{}_{}", std::process::id(),
            std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()));
        std::fs::create_dir_all(&d).unwrap();
        c.local_data_dir = Some(d.to_string_lossy().into_owned());
        d
    }

    /// A refused unload: the server statement succeeded, so the transaction
    /// stays healthy and commits.
    #[cfg(unix)]
    #[test]
    fn ext_refusal_in_a_transaction_keeps_it_healthy() {
        let mut input = answer(&["BEGIN"]);
        input.extend(refused_unload("/etc/swr158_out.dat"));
        input.extend(answer(&["INSERT 0 0"]));
        input.extend(answer(&["COMMIT"]));
        let (server, mut c) = scripted(&input);
        let d = contained(&mut c);
        c.begin().unwrap();
        let e = c.execute("CREATE EXTERNAL TABLE '/etc/swr158_out.dat' ...").expect_err("refused");
        assert!(e.message().contains("refused"), "{}", e.message());
        assert!(!c.transaction_failed());
        c.commit().expect("the server statement succeeded, the transaction commits");
        let _ = std::fs::remove_dir_all(d);
        assert_eq!(sent_queries(server, c).last().map(String::as_str), Some("COMMIT"));
    }

    /// A refused unload whose server statement then fails: the server error
    /// is returned, the transaction fails, and the refusal does not leak
    /// into the next query.
    #[cfg(unix)]
    #[test]
    fn ext_refusal_then_server_error_does_not_leak() {
        let mut input = answer(&["BEGIN"]);
        input.extend(refused_unload("/etc/swr158_out.dat"));
        input.extend(failed_answer("ERROR:  unload failed"));
        input.extend(answer(&["ROLLBACK"]));
        input.extend(select_answer("1"));
        let (_server, mut c) = scripted(&input);
        let d = contained(&mut c);
        c.begin().unwrap();
        let e = c.execute("CREATE EXTERNAL TABLE ...").expect_err("must fail");
        assert!(e.message().contains("unload failed"), "{}", e.message());
        assert!(c.transaction_failed());
        c.rollback().expect("ROLLBACK must not get the old refusal");
        assert_eq!(first_value(c.query("SELECT 1")), "1");
        let _ = std::fs::remove_dir_all(d);
    }

    /// query() refusing multi-set SQL: the statements ran, so the error
    /// says so and the results stay readable (review item 2).
    #[cfg(unix)]
    #[test]
    fn query_refusal_of_many_sets_keeps_the_results() {
        let mut input = tag("INSERT 0 1");
        input.extend(two_selects());
        let (_server, mut c) = scripted(&input);
        let e = c.query("INSERT ...; SELECT 1; SELECT 2").expect_err("two sets");
        assert!(e.message().contains("executed"), "{}", e.message());
        let r = c.take_partial_results();
        assert_eq!(r.len(), 3);
        assert_eq!(r[0].update_count, 1);
    }

    /// Every error that leaves the stream before 'Z' closes the connection
    /// and clears the transaction state (review items 3 and 7).
    #[cfg(unix)]
    #[test]
    fn error_before_ready_closes_and_clears_the_transaction() {
        let cases: Vec<(&str, Vec<u8>)> = vec![
            ("'D' before 'T'", frame(b'D', &[0x80, 0, 0, 0, 5, b'1'])),
            ("unexpected message type", vec![0x01, 0, 0, 0, 0]),
            ("io:", Vec::new()),                                  // EOF
            (MALFORMED, { let mut f = vec![b'N', 0, 0, 0, 0]; f.extend_from_slice(&i32::MAX.to_be_bytes()); f }),
        ];
        for (want, tail) in cases {
            let mut input = answer(&["BEGIN"]);
            let eof = tail.is_empty();
            input.extend(tail);
            if !eof { input.extend(select_answer("1")); }   // must never be read as the next answer
            let (_server, mut c) = scripted(&input);
            c.begin().unwrap();
            let e = c.query("SELECT 1").expect_err(want);
            assert!(e.message().contains(want), "want {want:?}: {}", e.message());
            assert!(c.closed, "{want}: the connection must close");
            assert!(!c.in_transaction() && !c.transaction_failed(), "{want}: tx state cleared");
            assert_eq!(c.query("SELECT 1").unwrap_err().message(), "connection closed", "{want}");
        }
    }

    /// A parser abort ('x') is part of the answer: the server goes on with
    /// 'e', 'E' and 'Z' (measured on NPS 11.2 when the bad rows of a load
    /// reach MAXERRORS). The call fails, and the connection stays in step.
    /// A return at 'x' closed the socket mid-answer, which restarts NPS 7.2.
    #[cfg(unix)]
    #[test]
    fn parser_abort_reads_on_to_ready_and_keeps_the_connection() {
        let x = || vec![b'x', 0, 0, 0, 0, 0, 0, 0, 0];
        // 'x', then the server error, then 'Z'.
        let mut input = answer(&["BEGIN"]);
        input.extend(x());
        input.extend(error("ERROR:  External Table : count of bad input rows reached maxerrors limit"));
        input.extend(ready());
        input.extend(answer(&["ROLLBACK"]));
        input.extend(select_answer("7"));
        let (_server, mut c) = scripted(&input);
        c.begin().unwrap();
        let e = c.query("INSERT INTO t SELECT * FROM EXTERNAL '/f' USING (REMOTESOURCE 'odbc')").unwrap_err();
        assert!(e.message().contains("maxerrors"), "{}", e.message());
        assert!(!c.closed && c.transaction_failed(), "the connection stays open, the transaction is aborted");
        c.rollback().unwrap();
        assert_eq!(c.query("SELECT 7").unwrap().unwrap().rows, [[Some("7".to_string())]]);
        // 'x' and no 'E': a tag after it never reads as success.
        let mut input = x();
        input.extend(tag("INSERT 0 2"));
        input.extend(ready());
        input.extend(select_answer("8"));
        let (_server, mut c) = scripted(&input);
        let e = c.query("INSERT INTO t SELECT * FROM EXTERNAL '/f' USING (REMOTESOURCE 'odbc')").unwrap_err();
        assert!(e.message().contains("parser abort") && e.message().contains("outcome of the statement is unknown"),
                "{}", e.message());
        assert!(!c.closed);
        assert_eq!(c.query("SELECT 8").unwrap().unwrap().rows, [[Some("8".to_string())]]);
    }

    /// The frame 'e' (a log file) as the server sends it: an empty log
    /// stream, so only the layout matters.
    #[cfg(unix)]
    fn drain_log_frame() -> Vec<u8> {
        let mut f = vec![b'e', 0xFF, 0xFF, 0xFF, 0xFF];
        let dir = std::env::temp_dir().to_string_lossy().into_owned();
        f.extend_from_slice(&((dir.len() + 1) as i32).to_be_bytes());
        f.extend_from_slice(dir.as_bytes());
        f.push(0);
        f.extend_from_slice(b"rs_drain_e_log\0");
        f.extend_from_slice(&1i32.to_be_bytes());
        f.extend_from_slice(&0i32.to_be_bytes());
        f
    }

    /// (DRAIN AFTER E and DRAIN TYPES, contract 7.5 rules 14 and 16) The
    /// drain after an 'E' reads 'e' and 'x' with their real layouts, through
    /// to 'Z', and the connection stays usable. Read as length-framed
    /// messages, 'e' and 'x' lose the position.
    #[cfg(unix)]
    #[test]
    fn drain_after_an_error_reads_log_and_abort_frames() {
        let x = || vec![b'x', 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 1];   // a non-zero field
        for (what, frames) in [("E e Z", drain_log_frame()), ("E x Z", x()), ("E e x Z", [drain_log_frame(), x()].concat())] {
            let mut input = error("ERROR:  boom");
            input.extend(frames);
            input.extend(ready());
            input.extend(select_answer("9"));
            let (_server, mut c) = scripted(&input);
            let e = c.query("SELECT 1").unwrap_err();
            assert!(e.message().contains("boom"), "{what}: {}", e.message());
            assert!(!c.closed, "{what}: the connection closed mid-answer");
            assert_eq!(c.query("SELECT 9").unwrap().unwrap().rows, [[Some("9".to_string())]], "{what}");
            let _ = std::fs::remove_file(std::env::temp_dir().join("rs_drain_e_log.nzlog"));
        }
    }

    /// A log path outside the work directory, refused in the drain after an
    /// 'E', must not fail the next statement.
    #[cfg(unix)]
    #[test]
    fn refused_log_in_the_drain_does_not_fail_the_next_statement() {
        let work = std::env::temp_dir().join(format!("sw-drain-refuse-{}", std::process::id()));
        std::fs::create_dir_all(&work).unwrap();
        let mut input = error("ERROR:  boom");
        input.extend(drain_log_frame());   // its directory is the temp dir, not `work`
        input.extend(ready());
        input.extend(select_answer("9"));
        let (_server, mut c) = scripted(&input);
        c.load_expect = Some(LoadExpect { file: work.join("f"), dir: work.clone(), served: false,
                                          warnings: Vec::new(), memory_logs: Vec::new() });
        let e = c.query("SELECT 1").unwrap_err();
        assert!(e.message().contains("boom"), "{}", e.message());
        c.load_expect = None;
        assert_eq!(c.query("SELECT 9").unwrap().unwrap().rows, [[Some("9".to_string())]]);
        let _ = std::fs::remove_dir_all(&work);
    }

    /// (LATE FILE REQUEST, contract 7.5 rule 19) A file request that comes
    /// after the error is answered with the 12-byte error frame (and the
    /// client version), never with the file, and the drain reads on to 'Z'.
    #[cfg(unix)]
    #[test]
    fn late_file_request_in_the_drain_gets_the_error_frame() {
        use std::io::Read;
        let mut input = error("ERROR:  Query was cancelled.");
        input.extend(load_request("/etc/hostname"));
        input.extend(ready());
        input.extend(select_answer("9"));
        let (mut server, mut c) = scripted(&input);
        let e = c.query("SELECT 1").unwrap_err();
        assert!(e.message().contains("cancelled"), "{}", e.message());
        assert!(!c.closed);
        assert_eq!(c.query("SELECT 9").unwrap().unwrap().rows, [[Some("9".to_string())]]);
        // The client wrote its version (4 bytes) and the error frame, and
        // no file data (the data block header is 0,0,0,1 + length).
        drop(c);
        let mut got = Vec::new();
        server.set_read_timeout(Some(std::time::Duration::from_millis(500))).unwrap();
        let _ = server.read_to_end(&mut got);
        let mut want = 1i32.to_be_bytes().to_vec();
        want.extend_from_slice(&EXTAB_ERROR_FRAME);
        assert!(got.windows(want.len()).any(|w| w == want.as_slice()), "no error frame in {got:?}");
        assert!(!got.windows(9).any(|w| w == b"localhost"), "the file was sent");
    }

    /// Guard drop when the ROLLBACK fails: the connection closes.
    #[cfg(unix)]
    #[test]
    fn guard_drop_with_failed_rollback_closes_the_connection() {
        let (_server, mut c) = scripted(&answer(&["BEGIN"]));   // then EOF
        {
            let _tx = c.transaction().unwrap();
        }
        assert!(c.closed);
        assert!(!c.in_transaction());
        assert_eq!(c.query("SELECT 1").unwrap_err().message(), "connection closed");
    }

    /// Guard drop in a failed transaction sends ROLLBACK.
    #[cfg(unix)]
    #[test]
    fn guard_drop_in_a_failed_transaction_rolls_back() {
        let mut input = answer(&["BEGIN"]);
        input.extend(failed_answer("ERROR:  Divide by 0"));
        input.extend(answer(&["ROLLBACK"]));
        let (server, mut c) = scripted(&input);
        {
            let mut tx = c.transaction().unwrap();
            assert!(tx.query("SELECT 1/0").is_err());
            assert!(tx.transaction_failed());
        }
        assert!(!c.in_transaction() && !c.transaction_failed());
        assert_eq!(sent_queries(server, c), ["BEGIN", "SELECT 1/0", "ROLLBACK"]);
    }

    /// commit() when the server answers COMMIT with 'E': ROLLBACK, 40000.
    #[cfg(unix)]
    #[test]
    fn commit_with_server_error_rolls_back() {
        let mut input = answer(&["BEGIN"]);
        input.extend(failed_answer("ERROR:  commit refused"));
        input.extend(answer(&["ROLLBACK"]));
        let (server, mut c) = scripted(&input);
        c.begin().unwrap();
        let e = c.commit().unwrap_err();
        assert_eq!(e.sqlstate(), Some("40000"), "{}", e.message());
        assert!(e.message().contains("commit refused"), "{}", e.message());
        assert!(!c.in_transaction() && !c.transaction_failed());
        assert_eq!(sent_queries(server, c), ["BEGIN", "COMMIT", "ROLLBACK"]);
    }

    // ---- (#247) COMMIT outcome ---------------------------------------------

    /// (#247) The server closes the socket after it reads COMMIT. Nobody
    /// knows whether the COMMIT landed: the error is 08007 "commit outcome
    /// unknown", never 40000 "rolled back", and no ROLLBACK is sent.
    #[cfg(unix)]
    #[test]
    fn commit_with_lost_connection_is_outcome_unknown() {
        for api in [true, false] {
            let (server, mut c) = scripted(&answer(&["BEGIN"]));   // then EOF
            c.begin().unwrap();
            let e = if api { c.commit().unwrap_err() } else { c.execute("commit work").unwrap_err() };
            assert_eq!(e.sqlstate(), Some("08007"), "api={api}: {}", e.message());
            assert!(e.message().contains("commit outcome unknown"), "api={api}: {}", e.message());
            assert!(!e.message().contains("rolled back"), "api={api}: {}", e.message());
            assert!(c.closed && !c.in_transaction());
            let want = if api { "COMMIT" } else { "commit work" };
            assert_eq!(sent_queries(server, c), ["BEGIN", want], "api={api}: no ROLLBACK on a dead socket");
        }
    }

    /// (#247) The COMMIT tag arrived and THEN the link was lost (before
    /// 'Z'): the server committed, so commit() and a text COMMIT succeed.
    #[cfg(unix)]
    #[test]
    fn commit_tag_before_lost_connection_is_success() {
        for api in [true, false] {
            let mut input = answer(&["BEGIN"]);
            input.extend(tag("COMMIT"));                          // then EOF, no 'Z'
            let (_server, mut c) = scripted(&input);
            c.begin().unwrap();
            if api { c.commit().expect("the server committed") } else { c.execute("COMMIT;").map(|_| ()).expect("committed") }
            assert!(c.closed && !c.in_transaction());
        }
        // More text after the COMMIT: the COMMIT landed, the rest is unknown.
        let mut input = answer(&["BEGIN"]);
        input.extend(tag("COMMIT"));
        let (_server, mut c) = scripted(&input);
        c.begin().unwrap();
        let e = c.query_all("COMMIT; INSERT INTO t VALUES (1)").unwrap_err();
        assert_eq!(e.sqlstate(), Some("08006"), "{}", e.message());
        assert!(e.message().contains("committed"), "{}", e.message());
    }

    /// (#247) The server answers COMMIT with the tag ROLLBACK: 40000
    /// "rolled back, not committed", for commit() and for SQL text. The
    /// connection stays usable and no extra ROLLBACK is sent.
    #[cfg(unix)]
    #[test]
    fn commit_answered_with_rollback_is_an_error() {
        for sql in [None, Some("COMMIT"), Some("Commit Work"), Some("/* c */ commit")] {
            let mut input = answer(&["BEGIN"]);
            input.extend(answer(&["ROLLBACK"]));
            input.extend(select_answer("7"));
            let (server, mut c) = scripted(&input);
            c.begin().unwrap();
            let e = match sql { None => c.commit().unwrap_err(), Some(s) => c.execute(s).unwrap_err() };
            assert_eq!(e.sqlstate(), Some("40000"), "{sql:?}: {}", e.message());
            assert!(e.message().contains("rolled back, not committed"), "{sql:?}: {}", e.message());
            assert!(!c.in_transaction() && !c.transaction_failed() && !c.closed, "{sql:?}");
            assert_eq!(first_value(c.query("SELECT 7")), "7", "{sql:?}: in step");
            let sent = sent_queries(server, c);
            assert_eq!(sent.len(), 3, "{sql:?}: no extra ROLLBACK: {sent:?}");
        }
        // Only the answer of the COMMIT counts: "COMMIT; ROLLBACK" is fine,
        // and a ROLLBACK statement is no COMMIT.
        let mut input = answer(&["BEGIN"]);
        input.extend(answer(&["COMMIT", "ROLLBACK"]));
        input.extend(answer(&["BEGIN"]));
        input.extend(answer(&["ROLLBACK"]));
        let (_server, mut c) = scripted(&input);
        c.begin().unwrap();
        c.query_all("COMMIT; ROLLBACK").expect("the COMMIT got its COMMIT tag");
        c.begin().unwrap();
        c.execute("ROLLBACK").expect("a ROLLBACK statement is no COMMIT");
    }

    // ---- (#282) the notice "COMMIT ignored" ---------------------------------

    /// The exact notice that NPS 7.2 and 11.2 send with the tag COMMIT when
    /// the server aborted the transaction (measured live).
    const COMMIT_IGNORED_282: &str = "NOTICE:  transaction is aborted, COMMIT ignored; now accepting queries";

    /// (#282) The tag COMMIT with the notice "COMMIT ignored": the server
    /// rolled back. commit() and a text COMMIT give 40000 with the notice
    /// text; the match ignores case; the connection stays usable.
    #[cfg(unix)]
    #[test]
    fn commit_with_commit_ignored_notice_is_rolled_back() {
        for n in [COMMIT_IGNORED_282, "notice: transaction is aborted, commit IGNORED"] {
            for sql in [None, Some("COMMIT"), Some("commit work")] {
                let mut input = answer(&["BEGIN"]);
                input.extend(notice(n));
                input.extend(answer(&["COMMIT"]));
                input.extend(select_answer("8"));
                let (server, mut c) = scripted(&input);
                c.begin().unwrap();
                let e = match sql { None => c.commit().unwrap_err(), Some(s) => c.execute(s).unwrap_err() };
                assert_eq!(e.sqlstate(), Some("40000"), "{sql:?}: {}", e.message());
                assert!(e.message().contains("rolled back, not committed") && e.message().contains(n), "{sql:?}: {}", e.message());
                assert!(!c.in_transaction() && !c.transaction_failed() && !c.closed, "{sql:?}");
                assert_eq!(c.notices(), [n], "{sql:?}: the notice stays readable");
                assert_eq!(first_value(c.query("SELECT 8")), "8", "{sql:?}: in step");
                assert_eq!(sent_queries(server, c).len(), 3, "{sql:?}: no extra ROLLBACK");
            }
        }
    }

    /// (#282) In multi-statement text the notice counts only for the
    /// statement it belongs to: a notice of a statement before a COMMIT
    /// does not fail the COMMIT; the notice of the second COMMIT fails the
    /// text.
    #[cfg(unix)]
    #[test]
    fn commit_ignored_notice_is_scoped_to_its_statement() {
        let mut input = answer(&["BEGIN"]);
        input.extend(notice("NOTICE:  something about COMMIT ignored"));  // belongs to the INSERT
        input.extend(tag("INSERT 0 1"));
        input.extend(tag("COMMIT"));
        input.extend(answer(&["BEGIN"]));
        let (_server, mut c) = scripted(&input);
        c.begin().unwrap();
        c.query_all("INSERT INTO t VALUES (1); COMMIT; BEGIN").expect("the COMMIT has no notice of its own");

        let mut input = answer(&["BEGIN"]);
        input.extend(tag("COMMIT"));
        input.extend(tag("BEGIN"));
        input.extend(notice(COMMIT_IGNORED_282));
        input.extend(tag("COMMIT"));
        input.extend(ready());
        let (_server, mut c) = scripted(&input);
        c.begin().unwrap();
        let e = c.query_all("COMMIT; BEGIN; COMMIT").unwrap_err();
        assert_eq!(e.sqlstate(), Some("40000"), "{}", e.message());
        assert!(e.message().contains("COMMIT ignored"), "{}", e.message());
        assert_eq!(c.take_partial_results().len(), 3, "every statement ran");
    }

    /// (#282) The notice arrived and then the link was lost: the server
    /// told the driver that it rolled back, so 40000, not 08007.
    #[cfg(unix)]
    #[test]
    fn commit_ignored_notice_then_lost_link_is_rolled_back() {
        let mut input = answer(&["BEGIN"]);
        input.extend(notice(COMMIT_IGNORED_282));              // then EOF
        let (_server, mut c) = scripted(&input);
        c.begin().unwrap();
        let e = c.commit().unwrap_err();
        assert_eq!(e.sqlstate(), Some("40000"), "{}", e.message());
        assert!(e.message().contains("COMMIT ignored"), "{}", e.message());
    }

    // ---- (#247, #282 review of PR #289) -------------------------------------

    /// The COMMIT answer said "rolled back", a later statement failed, and
    /// the link was lost during the drain of that error. The known rollback
    /// must survive: 40000, never 08006 "committed" or 08007 "unknown".
    #[cfg(unix)]
    #[test]
    fn rolled_back_commit_survives_a_lost_link_after_a_later_error() {
        for (what, commit_answer) in [("notice", { let mut f = notice(COMMIT_IGNORED_282); f.extend(tag("COMMIT")); f }),
                                      ("ROLLBACK tag", tag("ROLLBACK"))] {
            let mut input = answer(&["BEGIN"]);
            input.extend(commit_answer);
            input.extend(error("ERROR:  Attribute 'X' not found"));   // then EOF, no 'Z'
            let (_server, mut c) = scripted(&input);
            c.begin().unwrap();
            let e = c.query_all("COMMIT; SELECT x").unwrap_err();
            assert_eq!(e.sqlstate(), Some("40000"), "{what}: {}", e.message());
            assert!(e.message().contains("rolled back, not committed"), "{what}: {}", e.message());
            assert!(c.closed, "{what}");
        }
    }

    /// A known rollback of a COMMIT that is not the first statement is
    /// reported when the link is lost later in the same call.
    #[cfg(unix)]
    #[test]
    fn rolled_back_commit_later_in_the_text_survives_a_lost_link() {
        let mut input = answer(&["BEGIN"]);
        input.extend(tag("INSERT 0 1"));
        input.extend(notice(COMMIT_IGNORED_282));
        input.extend(tag("COMMIT"));                               // then EOF
        let (_server, mut c) = scripted(&input);
        c.begin().unwrap();
        let e = c.query_all("INSERT INTO t VALUES (1); COMMIT").unwrap_err();
        assert_eq!(e.sqlstate(), Some("40000"), "{}", e.message());
        assert!(e.message().contains("COMMIT ignored"), "{}", e.message());
    }

    /// A connection that closed BEFORE the call sends nothing: a text COMMIT
    /// then gives "connection closed", never 08007; commit() says so too
    /// instead of 25000.
    #[cfg(unix)]
    #[test]
    fn commit_on_a_connection_closed_before_sends_nothing() {
        let (_server, mut c) = scripted(&answer(&["BEGIN"]));      // then EOF
        c.begin().unwrap();
        assert!(c.query("SELECT 1").is_err());
        assert!(c.closed);
        let e = c.execute("COMMIT").unwrap_err();
        assert_eq!(e.message(), "connection closed");
        let e = c.commit().unwrap_err();
        assert_eq!(e.message(), "connection closed");
    }

    /// A "COMMIT ignored" notice of the SECOND statement before a lost link
    /// does not belong to the first COMMIT, which got its own COMMIT tag:
    /// the first COMMIT landed (08006), it was not rolled back.
    #[cfg(unix)]
    #[test]
    fn notice_of_a_later_statement_before_a_lost_link_is_not_the_first_commits() {
        let mut input = answer(&["BEGIN"]);
        input.extend(tag("COMMIT"));
        input.extend(notice(COMMIT_IGNORED_282));                  // then EOF
        let (_server, mut c) = scripted(&input);
        c.begin().unwrap();
        let e = c.query_all("COMMIT; COMMIT").unwrap_err();
        assert_eq!(e.sqlstate(), Some("08006"), "{}", e.message());
    }

    /// A notice counts only when the tag of ITS statement is COMMIT: an
    /// earlier COMMIT tag in the same text does not make it count.
    #[cfg(unix)]
    #[test]
    fn notice_after_an_earlier_commit_tag_belongs_to_its_own_statement() {
        let mut input = tag("BEGIN");
        input.extend(tag("COMMIT"));
        input.extend(notice("NOTICE:  a text that says COMMIT ignored"));
        input.extend(tag("INSERT 0 1"));
        input.extend(ready());
        let (_server, mut c) = scripted(&input);
        c.query_all("BEGIN; COMMIT; INSERT INTO t VALUES (1)").expect("the notice belongs to the INSERT");
    }

    /// (#293) A statement after COMMIT that sends rows ('T') or an empty
    /// answer ('I') and no 'C' tag must end the scope of the COMMIT tag. Its
    /// own "commit ignored" text is a user notice, not the COMMIT's answer.
    #[cfg(unix)]
    #[test]
    fn notice_after_a_statement_without_a_tag_is_not_the_commits() {
        let mut rows_frames = one_int_column();
        rows_frames.extend(select_rows(&["1"]));
        for (what, between) in [("rows without tag", rows_frames), ("empty query", empty_query())] {
            let mut input = tag("BEGIN");
            input.extend(tag("COMMIT"));
            input.extend(between);
            input.extend(notice("NOTICE:  a user text that says COMMIT ignored"));
            input.extend(ready());
            let (_server, mut c) = scripted(&input);
            c.query_all("BEGIN; COMMIT; SELECT 1")
                .unwrap_or_else(|e| panic!("{what}: the notice is not the COMMIT's: {}", e.message()));
        }
    }

    /// The notice after the COMMIT tag (the other order) is checked at 'Z'.
    #[cfg(unix)]
    #[test]
    fn commit_ignored_notice_after_the_tag_is_checked_at_ready() {
        let mut input = answer(&["BEGIN"]);
        input.extend(tag("COMMIT"));
        input.extend(notice(COMMIT_IGNORED_282));
        input.extend(ready());
        let (_server, mut c) = scripted(&input);
        c.begin().unwrap();
        let e = c.commit().unwrap_err();
        assert_eq!(e.sqlstate(), Some("40000"), "{}", e.message());
    }

    /// A rolled-back COMMIT and an external-table refusal in the same call:
    /// the error reports both, the COMMIT failure first.
    #[cfg(unix)]
    #[test]
    fn rolled_back_commit_is_reported_with_an_ext_refusal() {
        let mut input = answer(&["BEGIN"]);
        input.extend(notice(COMMIT_IGNORED_282));
        input.extend(tag("COMMIT"));
        input.extend(refused_unload("/etc/swr247_out.dat"));
        input.extend(answer(&["INSERT 0 0"]));
        let (_server, mut c) = scripted(&input);
        let d = contained(&mut c);
        c.begin().unwrap();
        let e = c.query_all("COMMIT; CREATE EXTERNAL TABLE '/etc/swr247_out.dat' ...").unwrap_err();
        let _ = std::fs::remove_dir_all(d);
        assert_eq!(e.sqlstate(), Some("40000"), "{}", e.message());
        assert!(e.message().contains("refused"), "{}", e.message());
    }

    /// A bare COMMIT with comments is still one COMMIT statement.
    #[test]
    fn single_commit_detection_skips_comments() {
        for (sql, want) in [("COMMIT", true), (" commit work ; ", true), ("/* c */ COMMIT -- end\n", true),
            ("-- x\nCOMMIT /* y */ WORK;", true), ("COMMIT; SELECT 1", false), ("COMMIT /* open", false),
            ("COMMIT; -- only a comment", true), ("COMMIT; COMMIT", false)] {
            assert_eq!(is_single_commit(sql), want, "{sql:?}");
        }
    }

    /// (#282) Live, on each appliance in SMARTWIRE_TEST_HOSTS (user and
    /// password in SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD, database
    /// SMARTWIRE_TEST_DB or SWTEST). The test hides a failed statement from
    /// the driver (it resets `tx_failed`), so the COMMIT reaches the server,
    /// as after a server-side abort that the driver did not see. NPS must
    /// answer with the real "COMMIT ignored" notice, the driver must return
    /// 40000, and a second session must see no row. Run:
    /// `cargo test live_282 -- --ignored --nocapture`.
    #[test]
    #[ignore = "live: needs SMARTWIRE_TEST_HOSTS and an NPS appliance"]
    fn live_282_commit_ignored_notice() {
        let env = |k: &str| std::env::var(k).unwrap_or_default();
        let hosts = env("SMARTWIRE_TEST_HOSTS");
        assert!(!hosts.is_empty(), "set SMARTWIRE_TEST_HOSTS");
        let db = Some(env("SMARTWIRE_TEST_DB")).filter(|d| !d.is_empty()).unwrap_or_else(|| "SWTEST".into());
        const T: &str = "SW247_T282";
        for host in hosts.split(',') {
            let opts = ConnectOpts::new(host, &db, &env("SMARTWIRE_TEST_USER"), &env("SMARTWIRE_TEST_PASSWORD"));
            let mut c = Connection::connect(&opts).unwrap();
            let mut other = Connection::connect(&opts).unwrap();
            c.execute(&format!("DROP TABLE {T} IF EXISTS")).unwrap();
            c.execute(&format!("CREATE TABLE {T} (A INT)")).unwrap();
            for api in [true, false] {
                c.begin().unwrap();
                c.execute(&format!("INSERT INTO {T} VALUES (1)")).unwrap();
                assert!(c.query("SELECT 1/0").is_err(), "{host}: the division must fail");
                assert!(c.transaction_failed(), "{host}");
                c.tx_failed = false;   // hide the failure: COMMIT goes to the server
                let e = if api { c.commit().unwrap_err() } else { c.execute("COMMIT").unwrap_err() };
                println!("[{host}] api={api}: {}", e.message());
                assert_eq!(e.sqlstate(), Some("40000"), "{host} api={api}: {}", e.message());
                assert!(e.message().to_ascii_lowercase().contains("commit ignored"), "{host} api={api}: {}", e.message());
                assert!(!c.in_transaction() && !c.closed, "{host} api={api}");
                let n = other.query(&format!("SELECT COUNT(*) FROM {T}")).unwrap().unwrap();
                assert_eq!(n.rows[0][0].as_deref(), Some("0"), "{host} api={api}: no row is committed");
                assert_eq!(first_value(c.query("SELECT 1")), "1", "{host} api={api}: usable");
            }
            c.execute(&format!("DROP TABLE {T}")).unwrap();
            println!("[{host}] PASS: 40000 with the real notice, no row committed, {T} dropped");
        }
    }

    /// Notices also have a byte cap per call (review item 6).
    #[cfg(unix)]
    #[test]
    fn notices_have_a_byte_cap() {
        let big = "a".repeat(600 << 10);
        let mut input = notice(&format!("1{big}"));
        input.extend(notice(&format!("2{big}")));
        input.extend(notice(&format!("3{big}")));
        input.extend(tag("SHOW"));
        input.extend(ready());
        input.extend(notice(&"b".repeat(3 << 20)));
        input.extend(tag("SHOW"));
        input.extend(ready());
        let (_server, mut c) = scripted(&input);
        c.query("SHOW X").unwrap();
        let total: usize = c.notices().iter().map(String::len).sum();
        assert!(total <= MAX_NOTICE_BYTES, "{total}");
        assert!(c.notices().last().unwrap().starts_with('3'), "the newest is kept");
        c.query("SHOW Y").unwrap();
        assert_eq!(c.notices().len(), 1);
        assert!(c.notices()[0].len() <= MAX_NOTICE_BYTES);
    }

    // ---- (#158 re-review) ---------------------------------------------------

    /// The measured 'I' frame has a length and a body. Reading no length
    /// left "00 00 00 01 00" in the stream: "unexpected message type 0x00".
    #[cfg(unix)]
    #[test]
    fn empty_query_response_with_measured_bytes() {
        let mut input = empty_query();
        input.extend(measured_ready());
        input.extend(select_answer("42"));
        input.extend(error("ERROR:  x"));          // an error, then 'I' while draining
        input.extend(empty_query());
        input.extend(measured_ready());
        input.extend(select_answer("43"));
        let (_server, mut c) = scripted(&input);
        assert!(c.query("SELECT ''").expect("'I' is no error").is_none());
        assert_eq!(first_value(c.query("SELECT 42")), "42");
        assert!(c.query("SELECT x").unwrap_err().message().contains("ERROR:  x"));
        assert!(!c.closed, "the drain read the 'I' frame");
        assert_eq!(first_value(c.query("SELECT 43")), "43");
    }

    /// The server ends the SQL text at a NUL byte, so "SELECT 1\0; DROP .."
    /// would run only a part of what the caller wrote. Refuse, send nothing.
    #[cfg(unix)]
    #[test]
    fn sql_with_a_nul_byte_is_refused_and_not_sent() {
        let (server, mut c) = scripted(&select_answer("1"));
        for sql in ["\0", "SELECT 1\0; SELECT 2"] {
            let e = c.query(sql).expect_err("NUL must be refused");
            assert!(e.message().contains("NUL"), "{sql:?}: {}", e.message());
        }
        assert_eq!(first_value(c.query("SELECT 1")), "1");
        assert_eq!(sent_queries(server, c), ["SELECT 1"]);
    }

    /// Every public call starts with no notices, also when it is refused
    /// before anything is sent.
    #[cfg(unix)]
    #[test]
    fn refused_calls_do_not_keep_old_notices() {
        let mut input = Vec::new();
        for _ in 0..4 {
            input.extend(notice("NOTICE:  old"));
            input.extend(tag("SHOW"));
            input.extend(ready());
        }
        input.extend(answer(&["BEGIN"]));
        input.extend(notice("NOTICE:  old"));
        input.extend(tag("SHOW"));
        input.extend(ready());
        let (_server, mut c) = scripted(&input);
        c.query("SHOW A").unwrap();
        assert!(c.commit().is_err(), "no transaction");
        assert!(c.notices().is_empty(), "commit() refusal");
        c.query("SHOW A").unwrap();
        assert!(c.query("  ").is_err());
        assert!(c.notices().is_empty(), "empty SQL refusal");
        c.query("SHOW A").unwrap();
        c.rollback().unwrap();
        assert!(c.notices().is_empty(), "rollback() with nothing to do");
        c.query("SHOW A").unwrap();
        c.begin().unwrap();
        c.query("SHOW A").unwrap();
        assert!(c.begin().is_err(), "nested begin");
        assert!(c.notices().is_empty(), "begin() refusal");
        c.closed = true;
        c.notices.push("NOTICE:  old".into());
        assert_eq!(c.query("SELECT 1").unwrap_err().message(), "connection closed");
        assert!(c.notices().is_empty(), "connection closed refusal");
    }

    /// Guard drop: the ROLLBACK fails with a server error while the
    /// connection is still open. The drop must close the connection.
    #[cfg(unix)]
    #[test]
    fn guard_drop_closes_when_rollback_gets_a_server_error() {
        let mut input = answer(&["BEGIN"]);
        input.extend(failed_answer("ERROR:  rollback refused"));
        input.extend(select_answer("1"));
        let (_server, mut c) = scripted(&input);
        {
            let _tx = c.transaction().unwrap();
        }
        assert!(c.closed, "the drop must close after a failed ROLLBACK");
        assert!(!c.in_transaction());
        assert_eq!(c.query("SELECT 1").unwrap_err().message(), "connection closed");
    }

    // ---- (#134) require_forward_secrecy: nothing after the handshake ----------

    /// A fake appliance: it answers the plaintext steps up to SSL_CONNECT,
    /// then relays the TLS bytes to `openssl s_server` and records the TLS
    /// records the client sends. Returns the number of application-data
    /// records (type 23) the client sent after the handshake: the USER
    /// message and every later message travel in them.
    #[cfg(unix)]
    #[cfg(feature = "tls")]
    fn app_records_after_tls(server_args: &[&str], require_fs: bool) -> (Result<Connection>, usize) {
        let (r, app, _, _) = app_records_after_tls_at(server_args, require_fs, 3);
        (r, app)
    }

    /// As `app_records_after_tls`, at a given security level. Also returns
    /// the level the client asked for and whether the client closed the
    /// socket (EOF at the relay within 5 s).
    #[cfg(unix)]
    #[cfg(feature = "tls")]
    fn app_records_after_tls_at(server_args: &[&str], require_fs: bool, level: i32)
                                -> (Result<Connection>, usize, i32, bool) {
        use std::io::Read;
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = l.local_addr().unwrap().port();
        let args: Vec<String> = server_args.iter().map(|s| s.to_string()).collect();
        let relay = std::thread::spawn(move || -> (usize, i32, bool) {
            let (mut cli, _) = l.accept().unwrap();
            cli.set_read_timeout(Some(std::time::Duration::from_secs(5))).unwrap();
            // CLIENT_BEGIN, database and SSL_NEGOTIATE get 'N', 'N', 'S';
            // SSL_CONNECT gets no answer: TLS starts.
            let mut asked = -1;
            for (i, answer) in [&b"N"[..], b"N", b"S", b""].into_iter().enumerate() {
                let f = read_frame(&mut cli).expect("handshake frame");
                if i == 2 { asked = i32::from_be_bytes(f[f.len() - 4..].try_into().unwrap()); }
                cli.write_all(answer).unwrap();
            }
            let a: Vec<&str> = args.iter().map(String::as_str).collect();
            let (mut srv, up) = crate::tls::tests::s_server(&a);
            let (mut up_r, mut cli_w) = (up.try_clone().unwrap(), cli.try_clone().unwrap());
            let down = std::thread::spawn(move || { let _ = std::io::copy(&mut up_r, &mut cli_w); });
            // client -> server: copy and parse the TLS records
            let mut up_w = up;
            let (mut buf, mut app, mut eof) = (Vec::new(), 0usize, false);
            let mut chunk = [0u8; 16384];
            'outer: loop {
                let k = match cli.read(&mut chunk) {
                    Ok(0) => { eof = true; break }
                    Err(_) => break,
                    Ok(k) => k,
                };
                if up_w.write_all(&chunk[..k]).is_err() { break; }
                buf.extend_from_slice(&chunk[..k]);
                while buf.len() >= 5 {
                    let len = u16::from_be_bytes([buf[3], buf[4]]) as usize;
                    if buf.len() < 5 + len { break; }
                    if buf[0] == 23 {
                        app += 1;
                        break 'outer;   // auth bytes left the client: stop here
                    }
                    buf.drain(..5 + len);
                }
            }
            let _ = cli.shutdown(std::net::Shutdown::Both);
            let _ = up_w.shutdown(std::net::Shutdown::Both);
            let _ = down.join();
            let _ = srv.kill();
            let _ = srv.wait();
            (app, asked, eof)
        });
        let mut o = ConnectOpts::new("127.0.0.1", "SWTEST", "SWPW", "not-a-real-password");
        o.port = port;
        o.security_level = level;
        o.require_forward_secrecy = require_fs;
        let r = Connection::connect(&o);
        let (app, asked, eof) = relay.join().unwrap();
        (r, app, asked, eof)
    }

    #[cfg(unix)]
    #[cfg(feature = "tls")]
    #[test]
    fn require_forward_secrecy_refuses_before_any_auth_bytes() {
        if std::process::Command::new("openssl").arg("version").output().is_err() {
            eprintln!("SKIP: no openssl CLI"); return;
        }
        let (dir, key, cert) = crate::tls::tests::make_cert("fsc", 2048, "sha256");
        let rsa = ["-key", key.as_str(), "-cert", cert.as_str(), "-tls1_2", "-cipher", "AES256-SHA256"];
        let ecdhe = ["-key", key.as_str(), "-cert", cert.as_str(), "-tls1_2", "-cipher", "ECDHE-RSA-AES256-GCM-SHA384"];
        // RSA key exchange + option: refused, and NO application data left the client
        let (r, app) = app_records_after_tls(&rsa, true);
        let e = r.err().expect("must be refused");
        assert!(e.message().contains("TLSv1.2") && e.message().contains("AES256-SHA256"), "{}", e.message());
        assert_eq!(app, 0, "no authentication message may be sent");
        // control: without the option the client goes on and sends USER
        let (_r, app) = app_records_after_tls(&rsa, false);
        assert!(app > 0, "the test must see the auth bytes when they are sent");
        // ECDHE + option: the session is accepted and the client goes on
        let (_r, app) = app_records_after_tls(&ecdhe, true);
        assert!(app > 0, "a forward-secret session is not refused");
        // (AMENDMENT 2) the default level 0 + option asks for TLS (level 2)
        // and connects over TLS to a server that offers it
        let (_r, app, asked, _) = app_records_after_tls_at(&ecdhe, true, 0);
        assert_eq!(asked, 2, "prefer unsecured + option must ask for TLS");
        assert!(app > 0, "the session is TLS and the client goes on");
        // a refusal (RSA key exchange) closes the socket: EOF at the server
        for level in [0, 2, 3] {
            let (r, app, _, eof) = app_records_after_tls_at(&rsa, true, level);
            assert!(r.is_err() && app == 0, "{level}: refused before any auth byte");
            assert!(eof, "{level}: the refusal must close the socket");
        }
        let _ = std::fs::remove_dir_all(dir);
    }

    /// Bytes that arrived in the same read as an earlier message sit in the
    /// read buffer, where poll(2) on the socket cannot see them. A late 'E'
    /// and the idle check must still find them.
    #[cfg(unix)]
    fn buffered_pair() -> (std::os::unix::net::UnixStream, Connection) {
        let (srv, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let mut c = fake_timed(cli, l.local_addr().unwrap());
        c.in_tx = true;
        (srv, c)
    }

    #[cfg(unix)]
    #[test]
    fn late_error_in_the_read_buffer_is_found_1143() {
        use std::io::Write;
        let (mut srv, mut c) = buffered_pair();
        let mut all = frame(b'C', b"SELECT\0");
        all.extend(frame(b'E', b"late\0"));
        all.extend(frame(b'Z', b""));
        srv.write_all(&all).unwrap();   // one write: one read fills the buffer
        c.read_byte().unwrap(); c.read_n(4).unwrap(); c.read_body().unwrap();
        c.late_cancel = true;
        assert!(c.take_late_error().is_some(), "the late 'E' in the buffer must be found");
    }

    #[cfg(unix)]
    #[test]
    fn idle_check_sees_bytes_in_the_read_buffer_1143() {
        use std::io::Write;
        let (mut srv, mut c) = buffered_pair();
        let mut all = frame(b'C', b"SELECT\0");
        all.extend(frame(b'N', b"stray\0"));
        srv.write_all(&all).unwrap();
        c.read_byte().unwrap(); c.read_n(4).unwrap(); c.read_body().unwrap();
        assert!(c.idle_check().is_err(), "unread bytes mean the session is not idle");
    }

    // ---- (#188) cancel and drain, never a socket close mid-query ------------

    /// The connection of a cancel test: `cli` is the query channel, and
    /// cancel requests go to `cancel_addr` with pid 77 and key 4242. The
    /// drain deadline is 1 s, so the trickle test is short.
    #[cfg(unix)]
    fn fake_timed(cli: std::os::unix::net::UnixStream, cancel_addr: std::net::SocketAddr) -> Connection {
        let ctl = cli.try_clone().unwrap();
        let mut c = fake_conn(cli);
        c.cancel_target = Some(crate::cancel::CancelTarget { addr: cancel_addr, pid: 77, key: 4242 });
        c.install_timer(Some(Box::new(ctl)));
        c.timer.as_ref().unwrap().borrow_mut().drain = std::time::Duration::from_secs(1);
        c
    }
    /// (review of PR #1127, S2) `fake_timed` over a loopback TCP socket whose
    /// reader and control share one handle: the transport of the product on
    /// Windows (cancel::SharedTcp). Not gated on Unix, so the timeout path
    /// runs offline on Windows too. Returns the server side and the client.
    fn fake_timed_tcp(cancel_addr: std::net::SocketAddr) -> (std::net::TcpStream, Connection) {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let cli = std::net::TcpStream::connect(l.local_addr().unwrap()).unwrap();
        let (srv, _) = l.accept().unwrap();
        cli.set_nodelay(true).unwrap();
        srv.set_nodelay(true).unwrap();
        let (reader, ctl) = crate::cancel::SharedTcp::pair(cli);
        let mut c = fake_conn_on(Box::new(reader));
        c.cancel_target = Some(crate::cancel::CancelTarget { addr: cancel_addr, pid: 77, key: 4242 });
        c.install_timer(Some(Box::new(ctl)));
        c.timer.as_ref().unwrap().borrow_mut().drain = std::time::Duration::from_secs(1);
        (srv, c)
    }
    /// Read one simple-query message from the client: 'P', marker, SQL, NUL.
    fn read_p(srv: &mut impl std::io::Read) -> String {
        let mut head = [0u8; 5];
        srv.read_exact(&mut head).unwrap();
        assert_eq!(head[0], b'P');
        let mut sql = Vec::new();
        let mut b = [0u8; 1];
        loop {
            srv.read_exact(&mut b).unwrap();
            if b[0] == 0 { break; }
            sql.push(b[0]);
        }
        String::from_utf8(sql).unwrap()
    }
    /// Accept one cancel request and return its 16 bytes as 4 integers.
    fn accept_cancel(l: &std::net::TcpListener) -> (std::net::TcpStream, [i32; 4]) {
        use std::io::Read;
        let (mut cs, _) = l.accept().unwrap();
        let mut req = [0u8; 16];
        cs.read_exact(&mut req).unwrap();
        let f = |i: usize| i32::from_be_bytes(req[i..i + 4].try_into().unwrap());
        (cs, [f(0), f(4), f(8), f(12)])
    }
    const CANCEL_REQ: [i32; 4] = [16, 80877102, 77, 4242];

    /// (#822) The query timeout counts only the wait for the server. The
    /// server sends the whole answer at once; the caller takes 50 ms per
    /// row for 20 rows (1 s) under a 200 ms timeout. Every row arrives, and
    /// the driver sends no cancel request.
    #[cfg(unix)]
    #[test]
    fn query_iter_slow_consumer_keeps_rows_822() {
        let (mut srv, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        l.set_nonblocking(true).unwrap();
        let mut c = fake_timed(cli, l.local_addr().unwrap());
        c.set_query_timeout(Some(std::time::Duration::from_millis(200)));
        let h = std::thread::spawn(move || {
            read_p(&mut srv);
            let mut f = one_int_column();
            f.extend(int_rows(1, 20));
            f.extend(tag("SELECT"));
            f.extend(ready());
            srv.write_all(&f).unwrap();
            srv
        });
        let mut n = 0;
        for r in c.query_iter("SELECT a FROM t").unwrap() {
            r.expect("a slow consumer must not time out");
            n += 1;
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        assert_eq!(n, 20);
        let _srv = h.join().unwrap();
        assert!(l.accept().is_err(), "no cancel request may be sent");
    }

    /// (#822) A real server stall in the middle of the rows still times
    /// out: the driver cancels, drains, and the iterator ends with 57014.
    #[cfg(unix)]
    #[test]
    fn query_iter_server_stall_times_out_822() {
        let (srv, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let c = fake_timed(cli, l.local_addr().unwrap());
        query_iter_server_stall_times_out_822_on(srv, c, l);
    }
    /// (review of PR #1127, S2) The same over the Windows transport.
    #[test]
    fn query_iter_server_stall_times_out_822_shared_tcp() {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let (srv, c) = fake_timed_tcp(l.local_addr().unwrap());
        query_iter_server_stall_times_out_822_on(srv, c, l);
    }
    fn query_iter_server_stall_times_out_822_on<S: std::io::Read + std::io::Write + Send + 'static>(mut srv: S, mut c: Connection, l: std::net::TcpListener) {
        c.set_query_timeout(Some(std::time::Duration::from_millis(200)));
        let h = std::thread::spawn(move || {
            read_p(&mut srv);
            let mut f = one_int_column();
            f.extend(int_rows(1, 2));
            srv.write_all(&f).unwrap();                 // then the server stalls
            let (cs, req) = accept_cancel(&l);
            drop(cs);
            srv.write_all(&failed_answer("ERROR:  Query was cancelled.")).unwrap();
            (srv, req)
        });
        let t = std::time::Instant::now();
        let got: Vec<_> = c.query_iter("SELECT a FROM t").unwrap().collect();
        assert_eq!(got.len(), 3, "{got:?}");
        assert!(got[0].is_ok() && got[1].is_ok());
        let e = got[2].as_ref().unwrap_err();
        assert_eq!(e.sqlstate(), Some("57014"), "{}", e.message());
        assert!(t.elapsed() < std::time::Duration::from_secs(3));
        let (_srv, req) = h.join().unwrap();
        assert_eq!(req, CANCEL_REQ);
        assert!(!c.closed, "a cancel never closes the connection");
    }

    /// A query timeout sends the CancelRequest on a new socket, then drains
    /// the cancelled query to 'Z'. The connection stays open and in step.
    #[cfg(unix)]
    #[test]
    fn timeout_cancels_and_drains_mid_query() {
        let (srv, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let c = fake_timed(cli, l.local_addr().unwrap());
        timeout_cancels_and_drains_mid_query_on(srv, c, l);
    }
    /// (review of PR #1127, S2) The same over the Windows transport.
    #[test]
    fn timeout_cancels_and_drains_mid_query_shared_tcp() {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let (srv, c) = fake_timed_tcp(l.local_addr().unwrap());
        timeout_cancels_and_drains_mid_query_on(srv, c, l);
    }
    fn timeout_cancels_and_drains_mid_query_on<S: std::io::Read + std::io::Write + Send + 'static>(mut srv: S, mut c: Connection, l: std::net::TcpListener) {
        let h = std::thread::spawn(move || {
            let p1 = read_p(&mut srv);
            let (cs, req) = accept_cancel(&l);
            drop(cs);                                   // the server applied the cancel
            srv.write_all(&failed_answer("ERROR:  Query was cancelled.")).unwrap();
            let p2 = read_p(&mut srv);
            srv.write_all(&select_answer("42")).unwrap();
            (p1, p2, req)
        });
        c.set_query_timeout(Some(std::time::Duration::from_millis(300)));
        let e = c.query("CALL SWR_SPIN()").expect_err("the timeout must fail the query");
        assert_eq!(e.sqlstate(), Some("57014"), "{}", e.message());
        assert!(e.message().contains("Query was cancelled"), "{}", e.message());
        assert!(!c.closed, "cancel and drain, never close");
        assert_eq!(first_value(c.query("SELECT 42")), "42");
        let (p1, p2, req) = h.join().unwrap();
        assert_eq!((p1.as_str(), p2.as_str()), ("CALL SWR_SPIN()", "SELECT 42"));
        assert_eq!(req, CANCEL_REQ, "length, cancel code, pid, key");
    }

    /// (DRAIN TYPES and LATE FILE REQUEST, contract 7.5 rules 14 and 19) After
    /// a timeout cancel, the server sends a late 'l' (file request), then 'e'
    /// and 'x', then the error and 'Z'. The driver answers 'l' with the error
    /// frame and no file, reads every frame to 'Z', raises the cancel error
    /// (57014) and keeps the connection.
    #[cfg(unix)]
    #[test]
    fn timeout_then_late_file_request_log_and_abort_frames() {
        use std::io::Read;
        let (mut srv, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let mut c = fake_timed(cli, l.local_addr().unwrap());
        let h = std::thread::spawn(move || {
            read_p(&mut srv);
            let (cs, _) = accept_cancel(&l);
            drop(cs);
            srv.write_all(&load_request("/etc/hostname")).unwrap();
            let mut reply = [0u8; 16];
            srv.read_exact(&mut reply).unwrap();   // client version + the error frame
            let mut f = drain_log_frame();
            f.extend([b'x', 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 1]);
            f.extend(failed_answer("ERROR:  Query was cancelled."));
            srv.write_all(&f).unwrap();
            read_p(&mut srv);
            srv.write_all(&select_answer("42")).unwrap();
            reply
        });
        c.set_query_timeout(Some(std::time::Duration::from_millis(300)));
        let e = c.query("CALL SWR_SPIN()").expect_err("the timeout must fail the query");
        assert_eq!(e.sqlstate(), Some("57014"), "{}", e.message());
        assert!(!c.closed, "cancel and drain, never close");
        assert_eq!(first_value(c.query("SELECT 42")), "42");
        let reply = h.join().unwrap();
        assert_eq!(&reply[..4], &1i32.to_be_bytes());
        assert_eq!(&reply[4..], &EXTAB_ERROR_FRAME, "a late file request gets the error frame, not data");
        let _ = std::fs::remove_file(std::env::temp_dir().join("rs_drain_e_log.nzlog"));
    }

    /// The second server answer is accepted too.
    #[cfg(unix)]
    #[test]
    fn timeout_accepts_the_aborted_block_answer() {
        let (mut srv, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let mut c = fake_timed(cli, l.local_addr().unwrap());
        let h = std::thread::spawn(move || {
            read_p(&mut srv);
            let (cs, _) = accept_cancel(&l);
            drop(cs);
            let mut f = notice("NOTICE:  Error occurred while executing PL/pgSQL function SWR_SPIN");
            f.extend(failed_answer("ERROR:  Current transaction block is aborted. Must issue ROLLBACK to continue."));
            srv.write_all(&f).unwrap();
            read_p(&mut srv);
            srv.write_all(&select_answer("42")).unwrap();
        });
        c.set_query_timeout(Some(std::time::Duration::from_millis(300)));
        let e = c.query("CALL SWR_SPIN()").unwrap_err();
        assert_eq!(e.sqlstate(), Some("57014"), "{}", e.message());
        assert!(!c.closed && !c.in_transaction());
        assert_eq!(first_value(c.query("SELECT 42")), "42");
        h.join().unwrap();
    }

    /// A late cancel: the query ends on its own just as the timeout fires,
    /// and the server applies the cancel late. The driver waits for the
    /// server to close the cancel socket, so the cancel cannot hit the next
    /// statement: the next statement gets its own answer.
    #[cfg(unix)]
    #[test]
    fn late_cancel_does_not_hit_the_next_statement() {
        let (mut srv, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let mut c = fake_timed(cli, l.local_addr().unwrap());
        let h = std::thread::spawn(move || {
            read_p(&mut srv);
            let (cs, req) = accept_cancel(&l);
            srv.write_all(&select_answer("1")).unwrap();     // the query ended on its own
            let applied = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
            let a2 = applied.clone();
            let late = std::thread::spawn(move || {
                std::thread::sleep(std::time::Duration::from_millis(400));
                a2.store(true, std::sync::atomic::Ordering::SeqCst);
                drop(cs);                                     // applied, then closed
            });
            let p2 = read_p(&mut srv);
            if applied.load(std::sync::atomic::Ordering::SeqCst) {
                srv.write_all(&select_answer("42")).unwrap();
            } else {
                srv.write_all(&failed_answer("ERROR:  Query was cancelled.")).unwrap();
            }
            late.join().unwrap();
            (p2, req)
        });
        c.set_query_timeout(Some(std::time::Duration::from_millis(200)));
        let r = c.query("SELECT slow()");
        assert!(matches!(&r, Ok(Some(_))), "the query completed on its own: {r:?}");
        assert_eq!(first_value(c.query("SELECT 42")), "42", "the next statement gets its own answer");
        let (p2, req) = h.join().unwrap();
        assert_eq!(p2, "SELECT 42");
        assert_eq!(req, CANCEL_REQ);
    }

    /// A trickling server: the drain has ONE absolute deadline. It ends at
    /// the deadline although bytes keep arriving, and only then the driver
    /// closes the connection.
    #[cfg(unix)]
    #[test]
    fn trickling_drain_ends_at_the_deadline_and_closes() {
        let (mut srv, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let mut c = fake_timed(cli, l.local_addr().unwrap());
        let h = std::thread::spawn(move || {
            read_p(&mut srv);
            let (cs, _) = accept_cancel(&l);
            drop(cs);
            for _ in 0..40 {                                   // 8 s of notices, one each 200 ms
                if srv.write_all(&notice("NOTICE:  still running")).is_err() { break; }
                std::thread::sleep(std::time::Duration::from_millis(200));
            }
        });
        c.set_query_timeout(Some(std::time::Duration::from_millis(200)));
        let t = std::time::Instant::now();
        let e = c.query("CALL SWR_SPIN()").expect_err("the drain must give up");
        let took = t.elapsed();
        assert_eq!(e.sqlstate(), Some("57014"), "{}", e.message());
        assert!(e.message().contains("closed"), "{}", e.message());
        assert!(c.closed, "the drain failed, so the connection closes");
        assert!(took >= std::time::Duration::from_millis(1100) && took < std::time::Duration::from_secs(3),
                "timeout 0.2 s + drain deadline 1 s, got {took:?}");
        drop(c);
        h.join().unwrap();
    }

    /// A cancel that lands after BEGIN of the same call: after the drain a
    /// transaction is open, so the driver rolls it back.
    #[cfg(unix)]
    #[test]
    fn cancel_after_begin_rolls_the_transaction_back() {
        let (srv, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let c = fake_timed(cli, l.local_addr().unwrap());
        cancel_after_begin_rolls_the_transaction_back_on(srv, c, l);
    }
    /// (review of PR #1127, S2) The same over the Windows transport.
    #[test]
    fn cancel_after_begin_rolls_the_transaction_back_shared_tcp() {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let (srv, c) = fake_timed_tcp(l.local_addr().unwrap());
        cancel_after_begin_rolls_the_transaction_back_on(srv, c, l);
    }
    fn cancel_after_begin_rolls_the_transaction_back_on<S: std::io::Read + std::io::Write + Send + 'static>(mut srv: S, mut c: Connection, l: std::net::TcpListener) {
        let h = std::thread::spawn(move || {
            read_p(&mut srv);
            srv.write_all(&tag("BEGIN")).unwrap();
            let (cs, _) = accept_cancel(&l);
            drop(cs);
            srv.write_all(&failed_answer("ERROR:  Query was cancelled.")).unwrap();
            let p2 = read_p(&mut srv);
            srv.write_all(&answer(&["ROLLBACK"])).unwrap();
            let p3 = read_p(&mut srv);
            srv.write_all(&select_answer("42")).unwrap();
            (p2, p3)
        });
        c.set_query_timeout(Some(std::time::Duration::from_millis(300)));
        let e = c.query("BEGIN; CALL SWR_SPIN()").unwrap_err();
        assert_eq!(e.sqlstate(), Some("57014"), "{}", e.message());
        assert!(e.message().contains("rolled back"), "{}", e.message());
        assert!(!c.in_transaction() && !c.transaction_failed());
        assert_eq!(first_value(c.query("SELECT 42")), "42");
        assert_eq!(h.join().unwrap(), ("ROLLBACK".to_string(), "SELECT 42".to_string()));
    }

    /// CancelHandle cancels from another thread; the query gets the server
    /// error, and the connection stays open.
    #[cfg(unix)]
    #[test]
    fn cancel_handle_from_another_thread() {
        let (mut srv, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let mut c = fake_timed(cli, l.local_addr().unwrap());
        let handle = c.cancel_handle().expect("a cancel handle");
        let h = std::thread::spawn(move || {
            read_p(&mut srv);
            let (cs, req) = accept_cancel(&l);
            drop(cs);
            srv.write_all(&failed_answer("ERROR:  Query was cancelled.")).unwrap();
            read_p(&mut srv);
            srv.write_all(&select_answer("42")).unwrap();
            req
        });
        let canceller = std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(200));
            handle.cancel()
        });
        let e = c.query("CALL SWR_SPIN()").unwrap_err();
        assert!(e.message().contains("Query was cancelled"), "{}", e.message());
        assert!(!c.closed);
        assert!(canceller.join().unwrap().expect("the cancel request was sent and confirmed"));
        assert_eq!(first_value(c.query("SELECT 42")), "42");
        assert_eq!(h.join().unwrap(), CANCEL_REQ);
    }

    /// (#199 review) A CancelHandle that fires when no statement runs sends
    /// nothing, so it cannot stop the next statement.
    #[cfg(unix)]
    #[test]
    fn idle_cancel_sends_nothing() {
        let (mut srv, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let mut c = fake_timed(cli, l.local_addr().unwrap());
        let handle = c.cancel_handle().expect("a cancel handle");
        let sent = handle.cancel();
        assert!(matches!(sent, Ok(false)), "{sent:?}");
        l.set_nonblocking(true).unwrap();
        assert!(l.accept().is_err(), "no cancel request may be sent when no statement runs: {sent:?}");
        let h = std::thread::spawn(move || {
            read_p(&mut srv);
            srv.write_all(&select_answer("42")).unwrap();
        });
        assert_eq!(first_value(c.query("SELECT 42")), "42");
        h.join().unwrap();
    }

    /// (#199 review) Two threads: a CancelHandle cancel is in flight when
    /// the query ends on its own, and the server applies it late. The end of
    /// the call waits for the server to close the cancel socket, so the
    /// cancel cannot hit the next statement.
    #[cfg(unix)]
    #[test]
    fn handle_cancel_in_flight_does_not_hit_the_next_statement() {
        let (mut srv, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let mut c = fake_timed(cli, l.local_addr().unwrap());
        let handle = c.cancel_handle().expect("a cancel handle");
        let h = std::thread::spawn(move || {
            read_p(&mut srv);
            let (cs, req) = accept_cancel(&l);               // the cancel is in flight
            srv.write_all(&select_answer("1")).unwrap();     // the query ended on its own
            let applied = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
            let a2 = applied.clone();
            let late = std::thread::spawn(move || {
                std::thread::sleep(std::time::Duration::from_millis(400));
                a2.store(true, std::sync::atomic::Ordering::SeqCst);
                drop(cs);                                     // applied, then closed
            });
            let p2 = read_p(&mut srv);
            if applied.load(std::sync::atomic::Ordering::SeqCst) {
                srv.write_all(&select_answer("42")).unwrap();
            } else {
                srv.write_all(&failed_answer("ERROR:  Query was cancelled.")).unwrap();
            }
            late.join().unwrap();
            (p2, req)
        });
        let canceller = std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(150));
            handle.cancel()
        });
        let r = c.query("SELECT slow()");
        assert!(matches!(&r, Ok(Some(_))), "the query completed on its own: {r:?}");
        assert_eq!(first_value(c.query("SELECT 42")), "42", "the next statement gets its own answer");
        assert!(matches!(canceller.join().unwrap(), Ok(true)));
        let (p2, req) = h.join().unwrap();
        assert_eq!(p2, "SELECT 42");
        assert_eq!(req, CANCEL_REQ);
    }

    /// (#199 review) A CancelHandle cancel after BEGIN of the same call also
    /// rolls the open transaction back.
    #[cfg(unix)]
    #[test]
    fn handle_cancel_after_begin_rolls_back() {
        let (mut srv, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let mut c = fake_timed(cli, l.local_addr().unwrap());
        let handle = c.cancel_handle().expect("a cancel handle");
        let h = std::thread::spawn(move || {
            read_p(&mut srv);
            srv.write_all(&tag("BEGIN")).unwrap();
            let (cs, _) = accept_cancel(&l);
            drop(cs);
            srv.write_all(&failed_answer("ERROR:  Query was cancelled.")).unwrap();
            let p2 = read_p(&mut srv);
            srv.write_all(&answer(&["ROLLBACK"])).unwrap();
            p2
        });
        let canceller = std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(200));
            handle.cancel()
        });
        let e = c.query("BEGIN; CALL SWR_SPIN()").unwrap_err();
        assert!(e.message().contains("rolled back"), "{}", e.message());
        assert!(!c.in_transaction());
        assert!(matches!(canceller.join().unwrap(), Ok(true)));
        assert_eq!(h.join().unwrap(), "ROLLBACK");
    }

    /// (#199 review) The ROLLBACK after a cancel fits the one drain deadline
    /// of the cancelled call: a ROLLBACK that never answers does not get a
    /// new query timeout plus a new drain.
    #[cfg(unix)]
    #[test]
    fn rollback_after_cancel_fits_the_drain_deadline() {
        let (srv, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let c = fake_timed(cli, l.local_addr().unwrap());
        rollback_after_cancel_fits_the_drain_deadline_on(srv, c, l);
    }
    /// (review of PR #1127, S2) The same over the Windows transport.
    #[test]
    fn rollback_after_cancel_fits_the_drain_deadline_shared_tcp() {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let (srv, c) = fake_timed_tcp(l.local_addr().unwrap());
        rollback_after_cancel_fits_the_drain_deadline_on(srv, c, l);
    }
    fn rollback_after_cancel_fits_the_drain_deadline_on<S: std::io::Read + std::io::Write + Send + 'static>(mut srv: S, mut c: Connection, l: std::net::TcpListener) {
        let h = std::thread::spawn(move || {
            read_p(&mut srv);
            srv.write_all(&tag("BEGIN")).unwrap();
            let (cs, _) = accept_cancel(&l);
            drop(cs);
            srv.write_all(&failed_answer("ERROR:  Query was cancelled.")).unwrap();
            let p2 = read_p(&mut srv);                         // ROLLBACK: no answer
            let _second = l.accept();                          // its cancel: never closed
            let mut b = [0u8; 64];
            while srv.read(&mut b).map(|n| n > 0).unwrap_or(false) {}
            p2
        });
        c.set_query_timeout(Some(std::time::Duration::from_millis(300)));
        let t = std::time::Instant::now();
        let e = c.query("BEGIN; CALL SWR_SPIN()").unwrap_err();
        let took = t.elapsed();
        assert!(e.message().contains("ROLLBACK of the open transaction failed"), "{}", e.message());
        assert!(took < std::time::Duration::from_millis(2000),
                "timeout 0.3 s + one drain deadline of 1 s, got {took:?}");
        drop(c);
        assert_eq!(h.join().unwrap(), "ROLLBACK");
    }

    /// (review of PR #1127, S2) Stress over the Windows transport: a large
    /// answer comes in bursts. The cuts fall in the middle of messages, and
    /// the gaps (8 to 12 ms) fall near the end of the read slice (10 ms for
    /// this test), over many statements. Each row must arrive byte-exact: a
    /// lost or doubled byte breaks the frames or a value.
    #[test]
    fn bursts_near_slice_ends_keep_frames_exact_shared_tcp() {
        const ITER: usize = 100;
        const ROWS: usize = 3000;
        crate::cancel::test_hook::SLICE.with(|h| h.set(Some(std::time::Duration::from_millis(10))));
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let (mut srv, mut c) = fake_timed_tcp(l.local_addr().unwrap());
        c.set_query_timeout(Some(std::time::Duration::from_secs(60)));
        let h = std::thread::spawn(move || {
            let mut f = one_int_column();
            f.extend(int_rows(1, ROWS));
            f.extend(tag("SELECT"));
            f.extend(ready());
            let mut bursts = 0usize;
            for i in 0..ITER {
                assert_eq!(read_p(&mut srv), format!("SELECT {i}"));
                let (mut off, mut k) = (0usize, 0usize);
                while off < f.len() {
                    let step = 1 + (i * 7919 + k * 104_729) % (f.len() / 3);
                    let end = (off + step).min(f.len());
                    srv.write_all(&f[off..end]).unwrap();
                    off = end;
                    k += 1;
                    if off < f.len() {
                        std::thread::sleep(std::time::Duration::from_millis(8 + ((i + k) % 5) as u64));
                    }
                }
                bursts += k;
            }
            (srv, bursts)
        });
        for i in 0..ITER {
            let rows = c.query(&format!("SELECT {i}")).unwrap().expect("rows");
            assert_eq!(rows.rows.len(), ROWS, "statement {i}");
            for (n, r) in rows.rows.iter().enumerate() {
                assert_eq!(r[0].as_deref(), Some((n + 1).to_string().as_str()), "statement {i}, row {n}");
            }
        }
        let (_srv, bursts) = h.join().unwrap();
        crate::cancel::test_hook::SLICE.with(|h| h.set(None));
        assert!(bursts >= 3 * ITER, "the answers must come in bursts: {bursts}");
        l.set_nonblocking(true).unwrap();
        assert!(l.accept().is_err(), "no cancel request may be sent");
        assert!(!c.closed);
    }

    /// (#199 review) Dial, write and the EOF read of one cancel request share
    /// ONE deadline.
    #[test]
    fn send_cancel_has_one_deadline() {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let t = crate::cancel::CancelTarget { addr: l.local_addr().unwrap(), pid: 1, key: 2 };
        let keep = std::thread::spawn(move || { let s = l.accept(); std::thread::sleep(std::time::Duration::from_secs(2)); drop(s); });
        let start = std::time::Instant::now();
        let e = crate::cancel::send_cancel(&t, std::time::Duration::from_millis(300)).unwrap_err();
        assert_eq!(e.kind(), std::io::ErrorKind::TimedOut);
        assert!(start.elapsed() < std::time::Duration::from_millis(700), "{:?}", start.elapsed());
        keep.join().unwrap();
    }

    /// Accept one cancel request within `wait`; `None` when none came.
    fn accept_cancel_within(l: &std::net::TcpListener, wait: std::time::Duration)
                            -> Option<(std::net::TcpStream, [i32; 4])> {
        l.set_nonblocking(true).unwrap();
        let end = std::time::Instant::now() + wait;
        loop {
            match l.accept() {
                Ok((cs, _)) => {
                    use std::io::Read;
                    cs.set_nonblocking(false).unwrap();
                    let mut cs = cs;
                    let mut req = [0u8; 16];
                    cs.read_exact(&mut req).unwrap();
                    let f = |i: usize| i32::from_be_bytes(req[i..i + 4].try_into().unwrap());
                    return Some((cs, [f(0), f(4), f(8), f(12)]));
                }
                Err(_) if std::time::Instant::now() < end => std::thread::sleep(std::time::Duration::from_millis(10)),
                Err(_) => return None,
            }
        }
    }

    /// (F2 addendum 4) A LOST cancel: the server ignores the first cancel
    /// request, and the query runs on. At about half the drain deadline the
    /// driver sends the cancel once more; the server obeys it. The call ends
    /// with the cancel error, and the connection stays open: no close under
    /// a running query.
    #[cfg(unix)]
    #[test]
    fn lost_cancel_is_sent_again_before_the_drain_deadline() {
        let (mut srv, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let mut c = fake_timed(cli, l.local_addr().unwrap());
        let h = std::thread::spawn(move || {
            read_p(&mut srv);
            let wait = std::time::Duration::from_secs(3);
            let (cs1, req1) = accept_cancel_within(&l, wait).expect("the first cancel");
            drop(cs1);                                        // ignored: the query runs on
            let t1 = std::time::Instant::now();
            let second = accept_cancel_within(&l, wait);
            let gap = t1.elapsed();
            let Some((cs2, req2)) = second else { return (None, gap, req1, None) };
            drop(cs2);                                        // obeyed
            srv.write_all(&failed_answer("ERROR:  Query was cancelled.")).unwrap();
            let p2 = read_p(&mut srv);
            srv.write_all(&select_answer("42")).unwrap();
            (Some(p2), gap, req1, Some(req2))
        });
        c.set_query_timeout(Some(std::time::Duration::from_millis(300)));
        let e = c.query("CALL SWR_SPIN()").expect_err("the call ends with the cancel error");
        assert!(!c.closed, "a lost cancel must not close the connection mid-query: {}", e.message());
        assert_eq!(e.sqlstate(), Some("57014"), "{}", e.message());
        assert!(e.message().contains("Query was cancelled"), "{}", e.message());
        assert_eq!(first_value(c.query("SELECT 42")), "42");
        let (p2, gap, req1, req2) = h.join().unwrap();
        assert_eq!(p2.as_deref(), Some("SELECT 42"));
        assert_eq!((req1, req2), (CANCEL_REQ, Some(CANCEL_REQ)), "same pid and key");
        assert!(gap >= std::time::Duration::from_millis(300) && gap < std::time::Duration::from_millis(900),
                "the second cancel comes at about half the 1 s drain deadline: {gap:?}");
    }

    /// (F2 addendum 4) Only a cancel that was really sent counts: a
    /// CancelHandle whose request fails does not mark the call cancelled,
    /// so the driver does not roll back a transaction on its own.
    #[cfg(unix)]
    #[test]
    fn failed_handle_cancel_does_not_count() {
        let (mut srv, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let dead = { let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap(); l.local_addr().unwrap() };
        let mut c = fake_timed(cli, dead);                    // nothing listens there
        let handle = c.cancel_handle().expect("a cancel handle");
        let (tx, rx) = std::sync::mpsc::channel::<()>();
        let h = std::thread::spawn(move || {
            read_p(&mut srv);
            srv.write_all(&tag("BEGIN")).unwrap();
            rx.recv().unwrap();                               // the cancel attempt ended
            srv.write_all(&failed_answer("ERROR:  boom")).unwrap();
            srv.set_read_timeout(Some(std::time::Duration::from_millis(500))).unwrap();
            let mut b = [0u8; 1];
            use std::io::Read;
            matches!(srv.read(&mut b), Ok(n) if n > 0)        // did a ROLLBACK arrive?
        });
        let canceller = std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(200));
            let r = handle.cancel();
            tx.send(()).unwrap();
            r
        });
        let e = c.query("BEGIN; CALL SWR_SPIN()").unwrap_err();
        assert!(canceller.join().unwrap().is_err(), "the cancel request failed");
        assert!(!e.message().contains("rolled back"), "{}", e.message());
        assert!(c.in_transaction() && c.transaction_failed(), "the caller keeps the failed transaction");
        assert!(!h.join().unwrap(), "no ROLLBACK may be sent for a cancel that was not sent");
    }

    /// (#1014) The connection is `Send`, so a pool (r2d2) can move it to
    /// another thread between two calls. It is NOT `Sync`: no two threads
    /// share one `&Connection`. A close or drop still cannot happen while
    /// a query runs (F2 addendum 4): every call holds `&mut Connection`,
    /// so the borrow checker refuses a drop until the call returned and
    /// the answer was read to 'Z'. This fails to compile if `Connection`
    /// stops being `Send` or becomes `Sync`.
    #[test]
    fn connection_is_send_and_not_sync_1014() {
        fn send<T: Send>() {}
        send::<Connection>();
        trait AmbiguousIfSync<A> { fn check() {} }
        impl<T: ?Sized> AmbiguousIfSync<()> for T {}
        impl<T: ?Sized + Sync> AmbiguousIfSync<u8> for T {}
        <Connection as AmbiguousIfSync<_>>::check();
    }

    /// (#1014, #1025 class) A CancelHandle request that starts after the
    /// driver read 'Z' sends nothing: the session is idle (here in an open
    /// transaction), and a cancel would abort that transaction.
    #[cfg(unix)]
    #[test]
    fn no_cancel_after_ready_for_query_1014() {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = l.local_addr().unwrap();
        l.set_nonblocking(true).unwrap();
        let (server, mut c) = scripted(&[answer(&["BEGIN"]), answer(&["INSERT 0 1"])].concat());
        c.cancel_target = Some(CancelTarget { addr, pid: 1, key: 2 });
        let h = c.cancel_handle().unwrap();
        c.begin().unwrap();
        // Accept and close every cancel socket on another thread, so that a
        // request that the guard lets through returns at once.
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let (stop2, seen) = (stop.clone(), std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0)));
        let seen2 = seen.clone();
        let acceptor = std::thread::spawn(move || while !stop2.load(std::sync::atomic::Ordering::SeqCst) {
            if let Ok((s, _)) = l.accept() { seen2.fetch_add(1, std::sync::atomic::Ordering::SeqCst); drop(s); }
            std::thread::sleep(std::time::Duration::from_millis(5));
        });
        let got = std::sync::Arc::new(std::sync::Mutex::new(None));
        let got2 = got.clone();
        crate::cancel::test_hook::AFTER_READY.with(|f| *f.borrow_mut() = Some(Box::new(move || {
            *got2.lock().unwrap() = Some(h.cancel().map_err(|e| e.message().to_string()));
        })));
        assert_eq!(c.execute("INSERT INTO t VALUES (1)").unwrap(), 1);
        stop.store(true, std::sync::atomic::Ordering::SeqCst);
        acceptor.join().unwrap();
        assert_eq!(*got.lock().unwrap(), Some(Ok(false)), "the late cancel must send nothing");
        assert_eq!(seen.load(std::sync::atomic::Ordering::SeqCst), 0, "no cancel socket may open");
        assert!(c.in_transaction() && !c.transaction_failed());
        drop(server);
    }

    // ---- (#1014) pool checkin and checkout ----------------------------------

    /// A connection on one end of a socket pair with the deadline stream
    /// (so the idle check has a socket handle). The test writes the answers.
    /// A server that answers each query with the next answer, only after
    /// the query came, so the socket is quiet between two calls. It then
    /// keeps the socket open until the test ends. Gives the queries.
    #[cfg(unix)]
    fn respond(mut server: std::os::unix::net::UnixStream, answers: Vec<Vec<u8>>)
        -> std::thread::JoinHandle<Vec<String>> {
        std::thread::spawn(move || {
            let mut got = Vec::new();
            for a in answers {
                got.push(read_p(&mut server));
                server.write_all(&a).unwrap();
            }
            let mut rest = Vec::new();
            let _ = std::io::Read::read_to_end(&mut server, &mut rest);
            got
        })
    }
    #[cfg(unix)]
    fn pooled_pair() -> (std::os::unix::net::UnixStream, Connection) {
        let (server, client) = std::os::unix::net::UnixStream::pair().unwrap();
        let ctl = client.try_clone().unwrap();
        let mut c = fake_conn(client);
        c.install_timer(Some(Box::new(ctl)));
        (server, c)
    }

    /// (#1014) A statement that can change the session marks the
    /// connection, and recycle() then refuses the reuse. A clean statement
    /// leaves it reusable. mark_session_dirty() marks it too.
    #[cfg(unix)]
    #[test]
    fn session_change_blocks_the_reuse_1014() {
        let (server, mut c) = pooled_pair();
        let _h = respond(server, vec![answer(&["INSERT 0 1"]), answer(&["SET VARIABLE"])]);
        c.execute("INSERT INTO t VALUES (1)").unwrap();
        assert!(!c.session_changed());
        c.recycle().expect("a clean session is reused");
        c.execute("SET TIME ZONE 'UTC'").unwrap();
        assert!(c.session_changed());
        let e = c.recycle().unwrap_err();
        assert!(e.message().contains("changed the session"), "{}", e.message());
        let (_server2, mut c2) = pooled_pair();
        c2.mark_session_dirty();
        assert!(c2.recycle().is_err());
    }

    /// (#1014) recycle() rolls back an open transaction and restores the
    /// query timeout of the connect for the next borrower.
    #[cfg(unix)]
    #[test]
    fn recycle_rolls_back_and_restores_the_settings_1014() {
        let (server, mut c) = pooled_pair();
        let h = respond(server, vec![answer(&["BEGIN"]), answer(&["INSERT 0 1"]), answer(&["ROLLBACK"])]);
        c.begin().unwrap();
        c.execute("INSERT INTO t VALUES (1)").unwrap();
        c.set_query_timeout(Some(std::time::Duration::from_secs(5)));
        c.set_drain_timeout(std::time::Duration::from_secs(3)).unwrap();
        c.recycle().expect("recycle");
        assert!(!c.in_transaction() && !c.is_closed());
        assert_eq!((c.query_timeout(), c.drain_timeout()), (None, crate::cancel::DEFAULT_DRAIN_TIMEOUT));
        drop(c);
        assert_eq!(h.join().unwrap(), ["BEGIN", "INSERT INTO t VALUES (1)", "ROLLBACK"]);
    }

    /// (#1014) A ROLLBACK that fails at checkin closes the connection, so
    /// the server rolls back and no borrower gets a transaction of unknown
    /// state.
    #[cfg(unix)]
    #[test]
    fn failed_rollback_at_checkin_closes_1014() {
        let (server, mut c) = pooled_pair();
        let _h = respond(server, vec![answer(&["BEGIN"]), failed_answer("ERROR:  no")]);
        c.begin().unwrap();
        let e = c.recycle().unwrap_err();
        assert!(e.message().contains("the ROLLBACK of the open transaction failed"), "{}", e.message());
        assert!(c.is_closed() && !c.in_transaction());
    }

    /// (#1014) The idle check: a session with a byte to read, or at EOF, is
    /// not reused, and the driver closes it. A quiet socket passes.
    #[cfg(unix)]
    #[test]
    fn idle_check_finds_a_dead_session_1014() {
        let (server, mut c) = pooled_pair();
        c.recycle().expect("a quiet session passes");
        drop(server);   // the server ended the session
        assert!(c.recycle().unwrap_err().message().contains("ended the session"));
        assert!(c.is_closed());
        let (mut server, mut c) = pooled_pair();
        server.write_all(&error("FATAL:  terminating connection")).unwrap();
        assert!(c.ping().unwrap_err().message().contains("ended the session"));
        assert!(c.is_closed());
        let (server, mut c) = pooled_pair();
        let h = respond(server, vec![select_answer("1")]);
        c.ping().expect("ping");
        drop(c);
        assert_eq!(h.join().unwrap(), ["SELECT 1"]);
    }

    /// (#1014) The bootstrap and the session settings of the connect do not
    /// mark the session: a fresh connection is reusable.
    #[test]
    fn a_fresh_connect_is_clean_1014() {
        let (port, _rx) = serve_login_recording(SESSION_STATEMENTS + 1, Vec::new());
        let mut o = opts_for(port);
        o.session = vec![("client_name".into(), "app".into())];
        let c = Connection::connect(&o).expect("connect");
        assert!(!c.session_changed());
    }

    /// The pid and key of BackendKeyData 'K' are kept at connect.
    #[test]
    fn backend_key_data_is_kept() {
        let mut tail = Vec::new();
        tail.push(b'R'); tail.extend_from_slice(&0i32.to_be_bytes());           // AUTH_REQ_OK
        tail.extend_from_slice(&[b'K', 0, 0, 0, 0]); tail.extend_from_slice(&8i32.to_be_bytes());
        tail.extend_from_slice(&1234i32.to_be_bytes()); tail.extend_from_slice(&987654i32.to_be_bytes());
        tail.extend_from_slice(&[b'Z', 0, 0, 0, 0]); tail.extend_from_slice(&0i32.to_be_bytes());
        for _ in 0..SESSION_STATEMENTS { tail.extend(answer(&["SET VARIABLE"])); } // the session bootstrap
        let port = serve_auth(tail);
        let c = Connection::connect(&opts_for(port)).expect("connect");
        let t = c.cancel_target.expect("BackendKeyData kept");
        assert_eq!((t.pid, t.key, t.addr.port()), (1234, 987654, port));
    }

    // ---- (#134 amendment) require_forward_secrecy demands TLS ----------------

    /// Serve the handshake up to an 'N' answer to SSL_NEGOTIATE. Returns the
    /// security level the client asked for, the bytes it sent after the
    /// answer, and whether the client closed the socket (EOF) within 3 s.
    fn serve_ssl_answer_eof() -> (u16, std::thread::JoinHandle<(i32, Vec<u8>, bool)>) {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = l.local_addr().unwrap().port();
        let h = std::thread::spawn(move || {
            let (mut s, _) = l.accept().unwrap();
            let mut level = -1;
            for i in 0..3 {               // CLIENT_BEGIN, DB, SSL_NEGOTIATE
                let f = read_frame(&mut s).unwrap();
                if i == 2 { level = i32::from_be_bytes(f[f.len() - 4..].try_into().unwrap()); }
                s.write_all(b"N").unwrap();
            }
            s.set_read_timeout(Some(std::time::Duration::from_secs(3))).unwrap();
            let mut rest = Vec::new();
            let eof = s.read_to_end(&mut rest).is_ok();
            (level, rest, eof)
        });
        (port, h)
    }

    /// The server declines TLS ('N'): with the option, the connect fails, no
    /// login byte (USER and later) reaches the server, and the client closes
    /// the socket (EOF at the server). With the option, "prefer unsecured"
    /// (0) ASKS for TLS like "prefer secured" (2). Without the option, the
    /// client asks as configured and goes on in cleartext as before.
    #[test]
    fn require_forward_secrecy_refuses_a_cleartext_session() {
        for level in [0, 2] {
            let (port, h) = serve_ssl_answer_eof();
            let mut o = opts_for(port);
            o.security_level = level;
            o.require_forward_secrecy = true;
            let e = Connection::connect(&o).err().expect("cleartext must be refused");
            assert!(e.message().contains("require_forward_secrecy needs a TLS session"), "{level}: {}", e.message());
            let (asked, rest, eof) = h.join().unwrap();
            assert_eq!(asked, 2, "{level}: the option asks for TLS (prefer secured)");
            assert!(rest.is_empty(), "{level}: no login byte may reach the server");
            assert!(eof, "{level}: the refusal must close the socket");
        }
        let (port, h) = serve_ssl_answer_eof();
        let _ = Connection::connect(&opts_for(port));
        let (asked, rest, _) = h.join().unwrap();
        assert_eq!(asked, 0, "without the option the level is sent as configured");
        assert!(!rest.is_empty(), "without the option the client carries on");
    }

    /// security_level 1 never attempts TLS: refuse before any network I/O.
    #[test]
    fn require_forward_secrecy_with_level_1_refuses_before_any_io() {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        l.set_nonblocking(true).unwrap();
        let mut o = opts_for(l.local_addr().unwrap().port());
        o.security_level = 1;
        o.require_forward_secrecy = true;
        let e = Connection::connect(&o).err().expect("refused");
        assert!(e.message().contains("require_forward_secrecy needs a TLS session"), "{}", e.message());
        assert!(l.accept().is_err(), "no connection was even opened");
    }

    /// (#752) A certificate check at security_level 1 is refused before any
    /// network I/O, with a configuration error (no on-path attacker text).
    #[test]
    fn certificate_check_with_level_1_refuses_before_any_io() {
        for (verify, root) in [("ca", None), ("full", None), ("none", Some("/x.pem"))] {
            let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            l.set_nonblocking(true).unwrap();
            let mut o = opts_for(l.local_addr().unwrap().port());
            o.security_level = 1;
            o.ssl_verify = verify.into();
            o.ssl_root_cert = root.map(String::from);
            let e = Connection::connect(&o).err().expect("refused");
            assert!(e.message().contains("needs TLS, but security_level=1"), "{}", e.message());
            assert!(!e.message().contains("on-path"), "{}", e.message());
            assert!(l.accept().is_err(), "no connection was even opened");
        }
    }

    /// (#752) A certificate check at level 0 asks for TLS (prefer secured),
    /// as require_forward_secrecy does, or the server answers 'N'.
    #[test]
    fn certificate_check_at_level_0_asks_for_tls() {
        let (port, h) = serve_ssl_answer_eof();
        let mut o = opts_for(port);
        o.ssl_verify = "ca".into();
        let _ = Connection::connect(&o);
        let (asked, _, _) = h.join().unwrap();
        assert_eq!(asked, 2, "the certificate check must ask for TLS");
    }

    // ---- (#234) ---------------------------------------------------------------

    /// (#234) A security_level outside 0..3 is refused before any network
    /// I/O, with an error that names the allowed values. Before, 9 failed
    /// with a misleading "malformed server message" and -1 connected in
    /// cleartext.
    #[test]
    fn invalid_security_level_is_refused_before_any_io() {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        l.set_nonblocking(true).unwrap();
        for level in [-1, 4, 9, i32::MIN, i32::MAX] {
            let mut o = opts_for(l.local_addr().unwrap().port());
            o.security_level = level;
            // In a thread with a time limit: without the check, the driver
            // connects and waits for an answer that never comes.
            let (tx, rx) = std::sync::mpsc::channel();
            std::thread::spawn(move || { let _ = tx.send(Connection::connect(&o).err()); });
            let e = rx.recv_timeout(std::time::Duration::from_secs(3))
                .unwrap_or_else(|_| panic!("{level}: connect did not refuse at once"))
                .expect("refused");
            assert!(e.message().contains("security_level") && e.message().contains("0 to 3") && e.message().contains(&level.to_string()),
                    "{level}: {}", e.message());
            assert!(l.accept().is_err(), "{level}: no connection was opened");
        }
    }

    /// A cancel test server: it reads the query, accepts the cancel, then
    /// writes `answer`, then answers `SELECT 42`.
    #[cfg(unix)]
    fn cancelled_with(answer_after_cancel: Vec<u8>, timeout: bool, in_tx: bool, sql: &str) -> (Error, Connection) {
        let (mut srv, cli) = std::os::unix::net::UnixStream::pair().unwrap();
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let mut c = fake_timed(cli, l.local_addr().unwrap());
        c.in_tx = in_tx;
        let handle = c.cancel_handle().expect("a cancel handle");
        std::thread::spawn(move || {
            read_p(&mut srv);
            let (cs, _) = accept_cancel(&l);
            drop(cs);
            srv.write_all(&answer_after_cancel).unwrap();
            read_p(&mut srv);
            srv.write_all(&select_answer("42")).unwrap();
        });
        if timeout {
            c.set_query_timeout(Some(std::time::Duration::from_millis(200)));
        } else {
            std::thread::spawn(move || {
                std::thread::sleep(std::time::Duration::from_millis(200));
                handle.cancel()
            });
        }
        let e = c.query(sql).unwrap_err();
        (e, c)
    }

    /// (#234) After a cancel with no transaction open, NPS 11.2 can answer
    /// "Current transaction block is aborted. Must issue ROLLBACK". The
    /// error must say that the query was cancelled (57014) and that no
    /// transaction is open; the server text is only a detail.
    #[cfg(unix)]
    #[test]
    fn cancel_error_says_cancelled_and_the_transaction_state() {
        const HINT: &str = "ERROR:  Current transaction block is aborted.  Must issue ROLLBACK to continue.";
        for timeout in [false, true] {
            let (e, mut c) = cancelled_with(failed_answer(HINT), timeout, false, "CALL SW234_SPIN()");
            assert_eq!(e.sqlstate(), Some("57014"), "timeout={timeout}: {}", e.message());
            assert!(e.message().contains("cancel"), "timeout={timeout}: {}", e.message());
            assert!(e.message().contains("no transaction is open, so no ROLLBACK is needed"), "timeout={timeout}: {}", e.message());
            assert!(e.message().contains("Server detail: ERROR:  Current transaction block"), "timeout={timeout}: {}", e.message());
            assert!(!c.in_transaction() && !c.closed);
            assert_eq!(first_value(c.query("SELECT 42")), "42");
        }
        // The caller's own transaction: the cancel aborted it.
        for timeout in [false, true] {
            let (e, c) = cancelled_with(failed_answer("ERROR:  Query was cancelled."), timeout, true, "CALL SW234_SPIN()");
            assert_eq!(e.sqlstate(), Some("57014"), "timeout={timeout}: {}", e.message());
            assert!(e.message().contains("the open transaction is aborted: roll it back"), "timeout={timeout}: {}", e.message());
            assert!(c.in_transaction() && c.transaction_failed());
        }
    }

    /// (#234) Live, on each appliance in SMARTWIRE_TEST_HOSTS (see
    /// `live_282_commit_ignored_notice`). An invalid security_level is
    /// refused; a CancelHandle cancel and a 1 s query timeout of a NZPLSQL
    /// loop (no table data) in autocommit give 57014, say "cancel" and that
    /// no transaction is open, and the connection stays usable. The driver
    /// cancels and drains, so no socket closes under a running query (#188).
    /// Run: `cargo test live_234 -- --ignored --nocapture`.
    #[test]
    #[ignore = "live: needs SMARTWIRE_TEST_HOSTS and an NPS appliance"]
    fn live_234_security_level_and_cancel_text() {
        let env = |k: &str| std::env::var(k).unwrap_or_default();
        let hosts = env("SMARTWIRE_TEST_HOSTS");
        assert!(!hosts.is_empty(), "set SMARTWIRE_TEST_HOSTS");
        let db = Some(env("SMARTWIRE_TEST_DB")).filter(|d| !d.is_empty()).unwrap_or_else(|| "SWTEST".into());
        const PROC: &str = "CREATE OR REPLACE PROCEDURE SW247_SPIN(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS BEGIN_PROC
DECLARE n ALIAS FOR $1; i INTEGER; s INTEGER;
BEGIN
  i := 0; s := 0;
  WHILE i < n LOOP i := i + 1; s := s + (i % 7); END LOOP;
  RETURN s;
END;
END_PROC;";
        for host in hosts.split(',') {
            let opts = ConnectOpts::new(host, &db, &env("SMARTWIRE_TEST_USER"), &env("SMARTWIRE_TEST_PASSWORD"));
            for level in [-1, 9] {
                let mut o = opts.clone();
                o.security_level = level;
                let e = Connection::connect(&o).err().expect("refused");
                assert!(e.message().contains("0 to 3"), "{host} {level}: {}", e.message());
            }
            let mut c = Connection::connect(&opts).unwrap();
            c.execute(PROC).unwrap();
            let t = std::time::Instant::now();
            c.query("CALL SW247_SPIN(20000)").unwrap();
            let per = t.elapsed().as_secs_f64().max(0.01) / 20000.0;
            let n = ((4.0 / per) as i64).clamp(20000, 20_000_000);   // about 4 s per call
            for timeout in [false, true] {
                if timeout {
                    c.set_query_timeout(Some(std::time::Duration::from_secs(1)));
                } else {
                    let h = c.cancel_handle().unwrap();
                    std::thread::spawn(move || {
                        std::thread::sleep(std::time::Duration::from_millis(800));
                        h.cancel()
                    });
                }
                let e = c.query(&format!("CALL SW247_SPIN({n})")).unwrap_err();
                c.set_query_timeout(None);
                println!("[{host}] timeout={timeout}: {}", e.message());
                assert_eq!(e.sqlstate(), Some("57014"), "{host} timeout={timeout}: {}", e.message());
                assert!(e.message().contains("cancel") && e.message().contains("no transaction is open"), "{host}: {}", e.message());
                assert!(!c.in_transaction() && !c.closed, "{host}");
                assert_eq!(first_value(c.query("SELECT 42")), "42", "{host}: usable");
            }
            c.execute("DROP PROCEDURE SW247_SPIN(INTEGER)").unwrap();
            println!("[{host}] PASS: level refused, cancel texts right, SW247_SPIN dropped");
        }
    }

    /// (#134 review) Callers build ConnectOpts with `..Default::default()`,
    /// so a new field does not break them; the defaults equal new().
    #[test]
    fn connect_opts_default_matches_new() {
        let o = ConnectOpts { host: "h".into(), database: "d".into(), user: "u".into(),
                              password: "p".into(), ..Default::default() };
        let n = ConnectOpts::new("h", "d", "u", "p");
        assert_eq!(format!("{o:?}"), format!("{n:?}"));
        assert_eq!((o.port, o.security_level, o.ssl_verify.as_str(), o.require_forward_secrecy),
                   (5480, 0, "none", false));
    }

    /// Empty or blank SQL is refused on the client and nothing is sent.
    #[cfg(unix)]
    #[test]
    fn empty_and_blank_sql_are_refused_and_not_sent() {
        let mut input = select_answer("42");
        input.extend(select_answer("43"));
        let (server, mut c) = scripted(&input);
        for sql in ["", "   ", "\n\t "] {
            let e = c.query(sql).expect_err("empty SQL must be refused");
            assert!(e.message().contains("empty"), "{sql:?}: {}", e.message());
            assert!(c.execute(sql).is_err(), "{sql:?}: execute");
        }
        assert_eq!(first_value(c.query("SELECT 42")), "42");
        assert_eq!(first_value(c.query("SELECT 43")), "43");
        assert_eq!(sent_queries(server, c), ["SELECT 42", "SELECT 43"]);
    }

    // ---- (#947) char_varchar_encoding --------------------------------------

    /// "€uro Š ž œ Ÿ" as LATIN9 bytes.
    const EURO_L9: &[u8] = b"\xa4uro \xa6 \xb8 \xbd \xbe";

    /// The rows of one text column "V" in dbos format: 'T', 'X', one 'Y'
    /// per value. `ftype` NZ_VARCHAR (length-prefixed) or NZ_CHAR (fixed,
    /// every value `size` bytes).
    fn dbos_text_rows(ftype: i32, size: i32, vals: &[&[u8]]) -> Vec<u8> {
        let mut t = 1i16.to_be_bytes().to_vec();
        t.extend_from_slice(b"V\0");
        t.extend_from_slice(&1043i32.to_be_bytes());
        t.extend_from_slice(&(-1i16).to_be_bytes());
        t.extend_from_slice(&(-1i32).to_be_bytes());
        t.push(0);
        let mut f = frame(b'T', &t);
        let fixed = (ftype == NZ_CHAR) as i32;
        f.extend(dbos_desc(1, &[[ftype, size, size, 0, 0, 0, 0, fixed, 0]]));
        for v in vals {
            let mut rec = if fixed == 1 { Vec::new() } else { ((v.len() + 2) as u16).to_le_bytes().to_vec() };
            rec.extend_from_slice(v);
            let mut body = (rec.len() as i32).to_be_bytes().to_vec();
            body.extend(rec);
            f.extend(frame(b'Y', &body));
        }
        f
    }
    fn dbos_text_answer(ftype: i32, size: i32, vals: &[&[u8]]) -> Vec<u8> {
        let mut f = dbos_text_rows(ftype, size, vals);
        f.extend(tag("SELECT"));
        f.extend(ready());
        f
    }
    #[cfg(unix)]
    fn conn_with(enc: &str, input: &[u8]) -> (std::os::unix::net::UnixStream, Connection) {
        let (server, mut c) = scripted(input);
        c.char_enc = latin9::CharEncoding::parse(enc).unwrap();
        (server, c)
    }

    /// (#947) Each value decodes CHAR and VARCHAR with its own table. The
    /// issue's live values: LATIN9 gives the text unchanged, LATIN1 gives
    /// the LATIN1 characters of the same bytes.
    #[cfg(unix)]
    #[test]
    fn char_varchar_encoding_each_value_947() {
        let utf8 = "€uro Š ž œ Ÿ".as_bytes();
        for (enc, bytes, want) in [
            ("latin9", EURO_L9, "€uro Š ž œ Ÿ"),
            ("latin1", EURO_L9, "¤uro ¦ ¸ ½ ¾"),
            ("utf8", utf8, "€uro Š ž œ Ÿ"),
        ] {
            for ftype in [NZ_VARCHAR, NZ_CHAR] {
                let (_s, mut c) = conn_with(enc, &dbos_text_answer(ftype, bytes.len() as i32, &[bytes]));
                assert_eq!(first_value(c.query("SELECT V FROM T")), want, "{enc} type {ftype}");
            }
        }
        // The default is LATIN9.
        assert_eq!(ConnectOpts::default().char_varchar_encoding, "latin9");
        let (_s, mut c) = scripted(&dbos_text_answer(NZ_VARCHAR, 20, &[EURO_L9]));
        assert_eq!(c.char_varchar_encoding(), "latin9");
        assert_eq!(first_value(c.query("SELECT V FROM T")), "€uro Š ž œ Ÿ");
    }

    /// (#980) The untyped type 18 decodes like VARCHAR through
    /// char_varchar_encoding: LATIN9 bytes read as LATIN9 text, and only
    /// the "utf8" option refuses bytes that are not UTF-8, with the
    /// option named in the error. A type the decoder does not know (99)
    /// keeps strict UTF-8.
    #[cfg(unix)]
    #[test]
    fn unknown_type_18_decodes_like_varchar_980() {
        for (enc, want) in [("latin9", "€uro Š ž œ Ÿ"), ("latin1", "¤uro ¦ ¸ ½ ¾")] {
            let (_s, mut c) = conn_with(enc, &dbos_text_answer(NZ_UNKNOWN, 20, &[EURO_L9]));
            assert_eq!(first_value(c.query("SELECT V")), want, "{enc}");
        }
        let (_s, mut c) = conn_with("utf8", &dbos_text_answer(NZ_UNKNOWN, 20, &["café".as_bytes()]));
        assert_eq!(first_value(c.query("SELECT V")), "café");
        let mut input = dbos_text_answer(NZ_UNKNOWN, 3, &[b"\xc3(x"]);
        input.extend(select_answer("42"));
        let (_s, mut c) = conn_with("utf8", &input);
        let e = c.query("SELECT V").expect_err("not UTF-8 under utf8");
        assert_eq!(e.sqlstate(), Some("22021"), "{}", e.message());
        assert!(e.message().contains("char_varchar_encoding"), "{}", e.message());
        assert!(!c.closed && !c.transaction_failed());
        assert_eq!(first_value(c.query("SELECT 42")), "42");
        let (_s, mut c) = scripted(&dbos_text_answer(99, 20, &[EURO_L9]));
        assert_eq!(c.query("SELECT V").unwrap_err().sqlstate(), Some("22021"));
    }

    /// (#947) An unknown value is refused before any network I/O. A silent
    /// fall-back to LATIN9 would give wrong text in every row.
    #[test]
    fn unknown_char_varchar_encoding_is_refused_before_any_io_947() {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        l.set_nonblocking(true).unwrap();
        for enc in ["", "latin2", "cp1252", "utf-16", "ebcdic"] {
            let mut o = opts_for(l.local_addr().unwrap().port());
            o.char_varchar_encoding = enc.into();
            let (tx, rx) = std::sync::mpsc::channel();
            std::thread::spawn(move || { let _ = tx.send(Connection::connect(&o).err()); });
            let e = rx.recv_timeout(std::time::Duration::from_secs(3))
                .unwrap_or_else(|_| panic!("{enc:?}: connect did not refuse at once"))
                .expect("refused");
            assert!(e.message().contains("char_varchar_encoding") && e.message().contains("not valid")
                    && e.message().contains("no connection was opened"), "{enc:?}: {}", e.message());
            assert!(l.accept().is_err(), "{enc:?}: no connection was opened");
        }
        // Each accepted spelling passes the check and opens the socket.
        for enc in ["latin9", "LATIN-9", "iso-8859-15", "latin1", "Latin", "ISO-8859-1", "utf8", "UTF-8"] {
            let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let mut o = opts_for(l.local_addr().unwrap().port());
            o.char_varchar_encoding = enc.into();
            std::thread::spawn(move || { let _ = Connection::connect(&o); });
            let (s, _) = l.accept().unwrap_or_else(|e| panic!("{enc}: no connection: {e}"));
            drop(s);
        }
    }

    /// (#947) utf8 and bytes that are not UTF-8: the query fails with
    /// 22021 and the column. No row, NULL or replacement character comes
    /// back. The driver reads the answer to 'Z', so the connection stays
    /// open and in step.
    #[cfg(unix)]
    #[test]
    fn invalid_utf8_fails_the_query_and_keeps_the_connection_947() {
        for ftype in [NZ_VARCHAR, NZ_CHAR] {
            let good: &[u8] = b"ok ";
            let bad: &[u8] = b"\xa4ur";
            let mut input = dbos_text_answer(ftype, 3, &[good, bad, good]);
            input.extend(select_answer("42"));
            let (_s, mut c) = conn_with("utf8", &input);
            let e = c.query("SELECT V FROM T").expect_err("bytes that are not UTF-8 must fail");
            assert_eq!(e.sqlstate(), Some("22021"), "{}", e.message());
            assert!(e.message().contains("column 1 (V)") && e.message().contains("utf8"), "{}", e.message());
            assert!(!c.closed, "the connection must stay open");
            assert!(c.take_partial_results().is_empty(), "no incomplete result set");
            assert_eq!(first_value(c.query("SELECT 42")), "42", "the connection must stay in step");
        }
    }

    /// (#947) The same in stream mode: the good row before the bad one
    /// comes back, then the error, then the end. No later row comes back.
    #[cfg(unix)]
    #[test]
    fn invalid_utf8_fails_the_stream_947() {
        let mut input = dbos_text_answer(NZ_VARCHAR, 3, &[b"one", b"\xff\xfe", b"two"]);
        input.extend(select_answer("42"));
        let (_s, mut c) = conn_with("utf-8", &input);
        {
            let mut it = c.query_iter("SELECT V FROM T").expect("stream starts");
            assert_eq!(it.next().unwrap().unwrap()[0].as_deref(), Some("one"));
            let e = it.next().expect("an error item").expect_err("the bad value must fail");
            assert_eq!(e.sqlstate(), Some("22021"), "{}", e.message());
            assert!(it.next().is_none(), "no row after the error");
        }
        assert!(!c.closed);
        assert_eq!(first_value(c.query("SELECT 42")), "42");
    }

    /// (#947) Two statements: the result of the first stays a partial
    /// result, the incomplete set of the second does not.
    #[cfg(unix)]
    #[test]
    fn invalid_utf8_keeps_earlier_results_only_947() {
        let mut input = one_int_column();
        input.extend(select_rows(&["7"]));
        input.extend(tag("SELECT"));
        input.extend(dbos_text_rows(NZ_VARCHAR, 3, &[b"\xa4"]));
        input.extend(tag("SELECT"));
        input.extend(ready());
        let (_s, mut c) = conn_with("utf8", &input);
        assert!(c.query_all("SELECT 7; SELECT V FROM T").is_err());
        let partial = c.take_partial_results();
        assert_eq!(partial.len(), 1, "only the complete first result");
        assert_eq!(partial[0].rows.as_ref().unwrap().rows[0][0].as_deref(), Some("7"));
    }

    /// (#947) A server error after the bad value: one error that carries
    /// both, and the record does not fail the NEXT query.
    #[cfg(unix)]
    #[test]
    fn invalid_utf8_then_server_error_947() {
        let mut input = dbos_text_rows(NZ_VARCHAR, 3, &[b"\xa4"]);
        input.extend(error("ERROR:  division by zero"));
        input.extend(ready());
        input.extend(select_answer("42"));
        let (_s, mut c) = conn_with("utf8", &input);
        let e = c.query("SELECT V, 1/0 FROM T").expect_err("must fail");
        assert!(e.message().contains("division by zero") && e.message().contains("22021"), "{}", e.message());
        assert_eq!(first_value(c.query("SELECT 42")), "42");
    }

    // ---- (#964) NCHAR, NVARCHAR, JSON and text rows are strict UTF-8 -----

    /// Text-format ('D') rows with raw value bytes: one int4 column.
    fn text_rows_raw(vals: &[&[u8]]) -> Vec<u8> {
        let mut f = one_int_column();
        for v in vals {
            let mut body = vec![0x80];
            body.extend_from_slice(&((v.len() + 4) as i32).to_be_bytes());
            body.extend_from_slice(v);
            f.extend(frame(b'D', &body));
        }
        f
    }

    /// (#964) Valid UTF-8 in NCHAR, NVARCHAR and JSON reads unchanged.
    #[cfg(unix)]
    #[test]
    fn valid_utf8_national_values_read_unchanged_964() {
        for text in ["€uro Š ž œ Ÿ", "café ż €"] {
            for ftype in [NZ_NVARCHAR, NZ_JSON, 99] {
                let b = text.as_bytes();
                let (_s, mut c) = scripted(&dbos_text_answer(ftype, 40, &[b]));
                assert_eq!(first_value(c.query("SELECT V FROM T")), text, "type {ftype}");
            }
        }
    }

    /// (#964) Bytes that are not UTF-8 in an NCHAR, NVARCHAR or
    /// unknown-type value fail the query with 22021 and the column, for
    /// every char_varchar_encoding: the server sends these types as UTF-8.
    /// No replacement character comes back. The driver reads the answer to
    /// 'Z', so the connection stays open and in step.
    #[cfg(unix)]
    #[test]
    fn invalid_utf8_in_nvarchar_json_fails_the_query_964() {
        for enc in ["latin9", "latin1", "utf8"] {
            // (#1063) The JSON types left this list: contract 9.11.
            for ftype in [NZ_NVARCHAR, NZ_NCHAR, 99] {
                let mut input = dbos_text_answer(ftype, 3, &[b"ok ", b"\xc3(x", b"ok "]);
                input.extend(select_answer("42"));
                let (_s, mut c) = conn_with(enc, &input);
                let e = c.query("SELECT V FROM T").expect_err("bytes that are not UTF-8 must fail");
                assert_eq!(e.sqlstate(), Some("22021"), "{enc} {ftype}: {}", e.message());
                assert!(e.message().contains("column 1 (V)") && e.message().contains("not valid UTF-8"),
                        "{enc} {ftype}: {}", e.message());
                assert!(!e.message().contains("char_varchar_encoding"), "the option cannot help: {}", e.message());
                assert!(!c.closed, "the connection must stay open");
                assert!(c.take_partial_results().is_empty(), "no incomplete result set");
                assert_eq!(first_value(c.query("SELECT 42")), "42", "the connection must stay in step");
            }
        }
    }

    /// (#964) The same for a text-format row (a query with no FROM).
    #[cfg(unix)]
    #[test]
    fn invalid_utf8_in_text_row_fails_the_query_964() {
        let mut input = text_rows_raw(&[b"ok", b"\xffbad", b"ok"]);
        input.extend(tag("SELECT"));
        input.extend(ready());
        input.extend(select_answer("42"));
        let (_s, mut c) = scripted(&input);
        let e = c.query("SELECT 'x'").expect_err("bytes that are not UTF-8 must fail");
        assert_eq!(e.sqlstate(), Some("22021"), "{}", e.message());
        assert!(e.message().contains("column 1 (a)") && e.message().contains("not valid UTF-8"), "{}", e.message());
        assert!(!c.closed);
        assert!(c.take_partial_results().is_empty(), "no incomplete result set");
        assert_eq!(first_value(c.query("SELECT 42")), "42");
    }

    /// (#964) Stream mode, text rows: the good row before the bad one
    /// comes back, then the error, then the end.
    #[cfg(unix)]
    #[test]
    fn invalid_utf8_in_text_row_fails_the_stream_964() {
        let mut input = text_rows_raw(&[b"one", b"\xed\xa0\x80", b"two"]);
        input.extend(tag("SELECT"));
        input.extend(ready());
        input.extend(select_answer("42"));
        let (_s, mut c) = scripted(&input);
        {
            let mut it = c.query_iter("SELECT 'x'").expect("stream starts");
            assert_eq!(it.next().unwrap().unwrap()[0].as_deref(), Some("one"));
            let e = it.next().expect("an error item").expect_err("the bad value must fail");
            assert_eq!(e.sqlstate(), Some("22021"), "{}", e.message());
            assert!(it.next().is_none(), "no row after the error");
        }
        assert!(!c.closed);
        assert_eq!(first_value(c.query("SELECT 42")), "42");
    }

    /// (#964) Stream mode, NVARCHAR: the same.
    #[cfg(unix)]
    #[test]
    fn invalid_utf8_in_nvarchar_fails_the_stream_964() {
        let mut input = dbos_text_answer(NZ_NVARCHAR, 3, &[b"one", b"\xa4ur", b"two"]);
        input.extend(select_answer("42"));
        let (_s, mut c) = scripted(&input);
        {
            let mut it = c.query_iter("SELECT V FROM T").expect("stream starts");
            assert_eq!(it.next().unwrap().unwrap()[0].as_deref(), Some("one"));
            let e = it.next().expect("an error item").expect_err("the bad value must fail");
            assert_eq!(e.sqlstate(), Some("22021"), "{}", e.message());
            assert!(it.next().is_none(), "no row after the error");
        }
        assert!(!c.closed);
        assert_eq!(first_value(c.query("SELECT 42")), "42");
    }

    /// (#1070) The late-cancel rules of contract 9.10.1.
    #[cfg(unix)]
    mod late_cancel_1070;
    /// (#1063) The decode of JSON, JSONB and JSONPATH, contract 9.11.
    mod json_1063;
    /// (#1013) The catalog reader and the DDL renderer.
    mod catalog_1013;
    /// The catalog extension and the DDL export (CATALOG-AND-LOAD.md sections 3 to 5).
    mod catalog_ext;
    mod small_api_b1;
    /// The LINE END rule: a `--` comment ends at the first CR or LF.
    mod line_end_b2;
    /// The bulk load (CATALOG-AND-LOAD.md section 7).
    mod bulk_load_b2;
    /// The cross-driver rules of the reviews after the bulk load.
    mod load_rules_fu;
}

/// Adapter that lets the TLS layer own the pre-upgrade stream box (keeping
/// the socket fd alive) while satisfying its Read+Write bound.
#[cfg(feature = "tls")]
struct BoxKeeper(Box<dyn Stream>);
#[cfg(feature = "tls")]
impl std::io::Read for BoxKeeper {
    fn read(&mut self, b: &mut [u8]) -> std::io::Result<usize> { self.0.read(b) }
}
#[cfg(feature = "tls")]
impl std::io::Write for BoxKeeper {
    fn write(&mut self, b: &[u8]) -> std::io::Result<usize> { self.0.write(b) }
    fn flush(&mut self) -> std::io::Result<()> { self.0.flush() }

}
