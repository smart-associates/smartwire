//! Bulk load for NPS: [`Connection::load_rows`], [`Connection::load_maps`]
//! and [`Connection::load_csv`] (CATALOG-AND-LOAD.md section 7; the Python
//! module `smartwire/load.py` is the reference).
//!
//! Each load runs ONE external-table statement,
//! `INSERT INTO t (...) SELECT * FROM EXTERNAL '<file>' (...) USING (...)`,
//! from a private temporary client file. The file goes up through the
//! driver's own external-table code (`REMOTESOURCE 'odbc'`, the value for
//! the ODBC client type that this driver announces), so the load works on
//! NPS 7.2 and NPS 11.2.
//!
//! Every rule is DATA: `bulk-load.json` in this crate, a byte-equal copy of
//! `smartwire-drivers/bulk-load.json`. The SQL text, the USING options, the
//! type of a new column, the CSV reading of a value, the encoding of a
//! column and the escaping of a value come from the file. The only list in
//! this module is the map from a [`Value`] variant to a kind
//! ([`value_kind`]).
//!
//! Rules:
//!
//! * Names follow the SQL identifier rules (contract 5.1): a plain table,
//!   schema or column name folds to the `identifier_case` of the server
//!   with the catalog fold [`crate::catalog::fold_name`], the one name
//!   parser of the driver. A name in double quotes keeps its case, with
//!   `""` for one double quote. The SQL quotes every resolved name.
//! * `inserted` comes from the command tag of the INSERT, never from the
//!   number of rows sent. A load never drops a row in silence.
//! * `max_errors` 0 (the default): one bad row fails the whole load.
//! * The load runs in the caller's transaction and never commits it. With
//!   no open transaction the helper runs CREATE TABLE and the INSERT in one
//!   transaction of its own. A table that the helper created does not stay
//!   after a failed load.
//! * The temporary directory (mode 0700) and file (mode 0600) are deleted in
//!   every case; with `local_data_dir` set they are inside it. During the
//!   INSERT the driver serves only that file, takes log files only into
//!   that directory, and refuses every other file request and every unload.

use std::collections::BTreeSet;
use std::io::{BufRead, Write};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use super::{fmt_float, f64_digits, Connection, Error, LoadExpect, Result, Value};
use crate::catalog;
use crate::minire::Regex;
use crate::sqlstate::Json;

/// The `version` of the file layout that this reader knows.
const SUPPORTED_FILE_VERSION: u32 = 1;
/// The rules file. `packaging/bulk_load.py` finds the copies by the file
/// name `bulk-load.json` and checks that each is byte-equal to the master.
const RULES_JSON: &str = include_str!("../bulk-load.json");

// SQLSTATE codes of the load errors (the code is in the text, in brackets).
/// A wrong argument or row shape (Python ProgrammingError).
const E_ARG: &str = "22023";
/// A name that the load cannot use.
const E_NAME: &str = "42602";
/// A column name given twice.
const E_DUP: &str = "42701";
/// The target is not a table.
const E_KIND: &str = "42809";
/// The table has no such column.
const E_COLUMN: &str = "42703";
/// The table does not exist and `create` is `Never`.
const E_NO_TABLE: &str = "42P01";
/// A value that cannot load, or rows that the server refused.
const E_DATA: &str = "22000";
/// A character that the column encoding cannot hold.
const E_ENCODE: &str = "22P05";
/// A CSV file that is not valid CSV.
const E_CSV: &str = "22P04";
/// A CSV file that is not UTF-8.
const E_UTF8: &str = "22021";
/// The rules file is not usable or has no rule for a case.
const E_RULES: &str = "F0000";
/// The server answered outside the protocol of the load.
const E_PROTOCOL: &str = "08P01";
/// A client file or directory could not be created or read.
const E_IO: &str = "58030";

fn fail(code: &str, msg: impl std::fmt::Display) -> Error { Error::new(format!("[{code}] {msg}")) }

// ---------------------------------------------------------------- the API

/// Whether a load may create a missing table.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Create {
    /// Create the table when it does not exist (the default).
    #[default]
    IfMissing,
    /// A missing table is an error (`42P01`).
    Never,
}

/// One column of a load: a name, and for a new table an optional SQL type.
/// For an existing table the type of the table decides.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LoadColumn {
    pub name: String,
    pub sql_type: Option<String>,
}

impl From<&str> for LoadColumn {
    fn from(n: &str) -> Self { LoadColumn { name: n.to_string(), sql_type: None } }
}
impl From<String> for LoadColumn {
    fn from(n: String) -> Self { LoadColumn { name: n, sql_type: None } }
}
impl From<(&str, &str)> for LoadColumn {
    fn from((n, t): (&str, &str)) -> Self { LoadColumn { name: n.to_string(), sql_type: Some(t.to_string()) } }
}
impl From<(String, String)> for LoadColumn {
    fn from((n, t): (String, String)) -> Self { LoadColumn { name: n, sql_type: Some(t) } }
}

/// The options of a load. `LoadOptions::default()` loads into the current
/// schema, creates a missing table, and fails on the first bad row.
#[derive(Debug, Clone, Default)]
pub struct LoadOptions {
    /// The loaded columns, in the order of the values. `None`: the names of
    /// the table (rows), of the first row (maps) or of the CSV header.
    pub columns: Option<Vec<LoadColumn>>,
    /// The schema; `None` is the current schema of the session.
    pub schema: Option<String>,
    pub create: Create,
    /// How many bad rows the load may leave out (default 0: one bad row
    /// fails the load). Each one is counted and named in the result.
    pub max_errors: u64,
}

impl LoadOptions {
    pub fn new() -> Self { Self::default() }
    /// The loaded columns: names, or `(name, type)` pairs.
    pub fn columns<C: Into<LoadColumn>>(mut self, cols: impl IntoIterator<Item = C>) -> Self {
        self.columns = Some(cols.into_iter().map(Into::into).collect());
        self
    }
    pub fn schema(mut self, schema: impl Into<String>) -> Self { self.schema = Some(schema.into()); self }
    pub fn create(mut self, create: Create) -> Self { self.create = create; self }
    pub fn max_errors(mut self, n: u64) -> Self { self.max_errors = n; self }
}

/// How [`Connection::load_csv`] reads its file. The default: a header
/// line, `,` between fields, `"` around a quoted field.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CsvFormat {
    /// The first record names the columns. `LoadOptions::columns` replaces
    /// those names.
    pub header: bool,
    pub delimiter: char,
    /// `None`: no field is quoted.
    pub quote: Option<char>,
}

impl Default for CsvFormat {
    fn default() -> Self { CsvFormat { header: true, delimiter: ',', quote: Some('"') } }
}

/// One row that the server refused, from the `.nzlog` file of the load.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BadRow {
    /// The 1-based row of the load.
    pub row: u64,
    /// The CSV line where the record starts (load_csv only).
    pub line: Option<u64>,
    /// The column name, or the column number when the log names no column
    /// of the load.
    pub column: String,
    /// The column type as the server logged it.
    pub column_type: String,
    pub reason: String,
}

/// The result of a load.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LoadResult {
    /// `"SCHEMA"."TABLE"`, quoted as in the SQL.
    pub table: String,
    /// The rows written to the file.
    pub sent: u64,
    /// The rows that the server inserted, from the INSERT command tag.
    pub inserted: u64,
    /// `sent - inserted`.
    pub rejected: u64,
    /// True when the helper created the table.
    pub created: bool,
    /// The rows that the server logged as bad.
    pub bad_rows: Vec<BadRow>,
}

impl Connection {
    /// Load rows of values into `table` (CATALOG-AND-LOAD.md 7.1). Each row
    /// has one value per loaded column. For a new table a column without a
    /// type takes it from the type rules of `bulk-load.json`: every value
    /// counts, never a sample. Returns the counts; a bad row fails the load
    /// unless `opts.max_errors` allows it.
    ///
    /// ```no_run
    /// # use smartwire_rs::{Connection, ConnectOpts, Value, LoadOptions};
    /// # let mut conn = Connection::connect(&ConnectOpts::new("h", "d", "u", "p")).unwrap();
    /// let rows = vec![vec![Value::Int(1), Value::Text("a".into())],
    ///                 vec![Value::Int(2), Value::Null]];
    /// let res = conn.load_rows("orders", &rows, &LoadOptions::new().columns(["id", "name"])).unwrap();
    /// assert_eq!(res.inserted, 2);
    /// ```
    pub fn load_rows<R: AsRef<[Value]>>(&mut self, table: &str, rows: &[R], opts: &LoadOptions) -> Result<LoadResult> {
        let doc = document()?;
        self.load_rows_with(doc, table, rows, opts)
    }

    /// `load_rows` with a given rules document (the tests prove with it
    /// that a new data row changes the result with no code change).
    pub(crate) fn load_rows_with<R: AsRef<[Value]>>(&mut self, doc: &Json, table: &str, rows: &[R], opts: &LoadOptions)
        -> Result<LoadResult> {
        let mut src = RowsSource { label: "load_rows", rows: Rows::Lists(rows.iter().map(AsRef::as_ref).collect()) };
        self.load_with(doc, "load_rows", table, opts, None, &mut src)
    }

    /// Load rows of `(column, value)` pairs. The names come from the first
    /// row (unless `opts.columns` gives them), and every row must have
    /// exactly these names: an extra name would be a value that the load
    /// drops.
    pub fn load_maps<K: AsRef<str>, R: AsRef<[(K, Value)]>>(&mut self, table: &str, rows: &[R], opts: &LoadOptions)
        -> Result<LoadResult> {
        let doc = document()?;
        let maps: Vec<Vec<(&str, &Value)>> = rows.iter()
            .map(|r| r.as_ref().iter().map(|(k, v)| (k.as_ref(), v)).collect()).collect();
        let names = if opts.columns.is_none() {
            maps.first().map(|r| r.iter().map(|(k, _)| k.to_string()).collect())
        } else { None };
        let mut src = RowsSource { label: "load_maps", rows: Rows::Maps(maps) };
        self.load_with(doc, "load_maps", table, opts, names, &mut src)
    }

    /// Load a CSV file (UTF-8, a BOM is removed) into `table`. An unquoted
    /// empty field is NULL and a quoted empty field (`""`) is the empty
    /// string. For a new table the type of each column comes from the text
    /// rules and the type rules of `bulk-load.json`, read from EVERY row.
    /// The values go to the server as their CSV text. A bad row names its
    /// CSV line.
    ///
    /// ```no_run
    /// # use smartwire_rs::{Connection, ConnectOpts, CsvFormat, LoadOptions};
    /// # let mut conn = Connection::connect(&ConnectOpts::new("h", "d", "u", "p")).unwrap();
    /// let res = conn.load_csv("orders", "/data/orders.csv", &CsvFormat::default(), &LoadOptions::new()).unwrap();
    /// println!("{} of {} rows inserted", res.inserted, res.sent);
    /// ```
    pub fn load_csv(&mut self, table: &str, path: impl AsRef<Path>, format: &CsvFormat, opts: &LoadOptions)
        -> Result<LoadResult> {
        let doc = document()?;
        self.load_csv_with(doc, table, path.as_ref(), format, opts)
    }

    fn load_csv_with(&mut self, doc: &Json, table: &str, path: &Path, format: &CsvFormat, opts: &LoadOptions)
        -> Result<LoadResult> {
        let label = "load_csv";
        for (what, ch) in [("delimiter", Some(format.delimiter)), ("quote", format.quote)] {
            if matches!(ch, Some('\r' | '\n')) {
                return Err(fail(E_ARG, format!("{label}: the {what} must not be CR or LF")));
            }
        }
        if format.quote == Some(format.delimiter) {
            return Err(fail(E_ARG, format!("{label}: the quote and the delimiter must differ")));
        }
        let rules = CsvRules::from_doc(doc)?;
        let reader = CsvReader { path: path.to_path_buf(), delimiter: format.delimiter, quote: format.quote, rules };
        let mut names = None;
        if format.header {
            let first = reader.first()?
                .ok_or_else(|| fail(E_CSV, format!("{label}: {path:?} has no header line")))?;
            if opts.columns.is_none() {
                let mut v = Vec::new();
                for n in first.1 {
                    match n {
                        Some(n) if !n.is_empty() => v.push(n),
                        _ => return Err(fail(E_CSV, format!("{label}: the header on line {} has an empty name", first.0))),
                    }
                }
                names = Some(v);
            }
        }
        let mut src = CsvSource { reader, header: format.header, line_of: Vec::new(), text_rules: None };
        self.load_with(doc, label, table, opts, names, &mut src)
    }

    /// The common load (Python `_load` and `_execute`).
    fn load_with(&mut self, doc: &Json, label: &str, table: &str, opts: &LoadOptions,
                            names: Option<Vec<String>>, src: &mut dyn Source) -> Result<LoadResult> {
        check_document(doc)?;
        check_name(label, "table", table)?;
        if let Some(s) = &opts.schema { check_name(label, "schema", s)?; }
        let given = parse_columns(label, opts.columns.as_deref())?;
        let version = self.catalog().nps_version()?;
        // Contract 5.1: ONE name rule. The catalog reads identifier_case once
        // for each connection; an unknown value is the catalog error, here,
        // before any CREATE, INSERT or BEGIN.
        let case = self.catalog().identifier_case()?;
        let table = resolve_name(label, "table", table, &case)?;
        let schema = match &opts.schema { Some(s) => Some(resolve_name(label, "schema", s, &case)?), None => None };
        // The given names, resolved; two names that are one column are an
        // error (owner rule 4), never a choice.
        let mut by_resolved: Vec<(String, String)> = Vec::new();
        let mut resolve_col = |n: &str| -> Result<String> {
            let r = resolve_name(label, "a column name", n, &case)?;
            if let Some((_, first)) = by_resolved.iter().find(|(x, _)| *x == r) {
                if first != n {
                    return Err(fail(E_DUP, format!("{label}: the column names {first:?} and {n:?} are the same name {}",
                                                    ident(&r))));
                }
            }
            by_resolved.push((r.clone(), n.to_string()));
            Ok(r)
        };
        let given: Option<Vec<(String, Option<String>)>> = match given {
            Some(g) => Some(g.into_iter().map(|(n, t)| Ok((resolve_col(&n)?, t))).collect::<Result<_>>()?),
            None => None,
        };
        let names: Option<Vec<String>> = match (&given, names) {
            (None, Some(ns)) => Some(ns.iter().map(|n| resolve_col(n)).collect::<Result<_>>()?),
            _ => None,
        };
        let (schema, existing) = self.load_resolve(doc, &version, label, &table, schema)?;
        if existing.is_none() && opts.create == Create::Never {
            return Err(fail(E_NO_TABLE, format!("{label}: the table {schema}.{table} does not exist and create is Never")));
        }
        let mut cols = plan(label, names, given, existing.as_deref(), &schema, &table)?;
        for c in &mut cols {
            c.key = by_resolved.iter().find(|(r, _)| *r == c.name).map_or(c.name.clone(), |(_, k)| k.clone());
        }
        let qualified = format!("{}.{}", ident(&schema), ident(&table));
        let mut create_sql = None;
        if existing.is_none() {
            if cols.iter().any(|c| c.sql_type.is_none()) {
                // Every value of the rows or of the file, never a sample.
                let seen = src.pass1(doc, &version, &mut cols)?;
                if seen == 0 {
                    if let Some(c) = cols.iter().find(|c| c.sql_type.is_none()) {
                        // Review of PR #1110 (N5): no row, so no rule can
                        // choose the type; never a silent NVARCHAR(1).
                        return Err(fail(E_ARG, format!(
                            "{label}: the load has no row, so column {} has no value to take its type from; give its \
                             type in columns, for example (\"{}\", \"INTEGER\")", c.name, c.name)));
                    }
                }
                let conflict = src.conflict_kind(doc)?;
                for c in &mut cols {
                    if c.sql_type.is_none() {
                        let kind = merge_kind(doc, &version, c, conflict.as_deref(), label)?;
                        c.sql_type = Some(type_for(doc, &version, c, &kind, label)?);
                    }
                }
            }
            let defs: Vec<String> = cols.iter().map(|c| format!("{} {}", ident(&c.name), c.ty())).collect();
            create_sql = Some(statement(doc, &version, "create_table",
                                        &[("table", &qualified), ("columns", &defs.join(", "))])?);
        }
        for c in &mut cols { c.bind_rules(doc, &version)?; }
        let writer = Writer::new(doc)?;

        let work = self.load_work_dir(label)?;
        let result = (|| {
            let data = work.join("rows.txt");
            let file = create_private_file(&data)
                .map_err(|e| fail(E_IO, format!("{label}: cannot create the data file {data:?}: {e}")))?;
            let mut out = std::io::BufWriter::new(file);
            let sent = src.pass2(&cols, &writer, &mut out)?;
            out.flush().map_err(|e| fail(E_IO, format!("{label}: cannot write the data file {data:?}: {e}")))?;
            drop(out);
            self.load_execute(doc, &version, label, &qualified, &cols, create_sql.as_deref(), &data, &work, sent,
                              opts.max_errors, src)
        })();
        // A directory that is gone already (a log problem, reported above) is
        // not a second warning.
        if let Err(e) = std::fs::remove_dir_all(&work).or_else(|e| {
            if e.kind() == std::io::ErrorKind::NotFound { Ok(()) } else { Err(e) }
        }) {
            self.load_warning(format!("{label}: cannot remove the temporary directory {work:?}: {e}"));
        }
        result
    }

    /// A WARNING: on stderr, as a notice of the call, and through `log`.
    fn load_warning(&mut self, msg: String) {
        eprintln!("WARNING: smartwire: {msg}");
        #[cfg(feature = "log")]
        log::warn!(target: "smartwire", "{msg}");
        self.push_notice(format!("WARNING: {msg}"));
    }

    /// The private work directory (mode 0700): inside the real path of
    /// `local_data_dir` when it is set, so that the containment checks of
    /// the external-table code pass unchanged; else in the temp directory.
    fn load_work_dir(&mut self, label: &str) -> Result<PathBuf> {
        let base = match &self.local_data_dir {
            Some(r) => std::fs::canonicalize(r)
                .map_err(|e| fail(E_IO, format!("{label}: local_data_dir {r:?} cannot be resolved: {e}")))?,
            None => std::env::temp_dir(),
        };
        static COUNTER: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_nanos());
        let mut last = None;
        for _ in 0..100 {
            let n = COUNTER.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            let dir = base.join(format!("smartwire-load-{}-{nanos:x}-{n}", std::process::id()));
            #[cfg_attr(not(unix), allow(unused_mut))]
            let mut b = std::fs::DirBuilder::new();
            #[cfg(unix)]
            std::os::unix::fs::DirBuilderExt::mode(&mut b, 0o700);
            match b.create(&dir) {
                // The path goes into the SQL text (file and LOGDIR) and comes
                // back from the server in the log exchange. On Windows,
                // canonicalize() gives the verbatim form \\?\C:\..., which
                // the server and a '/' join do not treat as a plain path.
                Ok(()) => return std::fs::canonicalize(&dir).map(plain_path).map_err(|e| {
                    let _ = std::fs::remove_dir(&dir);
                    fail(E_IO, format!("{label}: cannot resolve the temporary directory {dir:?}: {e}"))
                }),
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => last = Some(e),
                Err(e) => return Err(fail(E_IO, format!("{label}: cannot create the temporary directory in {base:?}: {e}"))),
            }
        }
        Err(fail(E_IO, format!("{label}: cannot create a temporary directory in {base:?}: {}",
                                last.map_or_else(String::new, |e| e.to_string()))))
    }

    /// (schema, the (name, FORMAT_TYPE) columns, or `None` when the table
    /// does not exist), from the catalog `columns` query.
    fn load_resolve(&mut self, doc: &Json, version: &[u32], label: &str, table: &str, schema: Option<String>)
        -> Result<(String, Option<Vec<(String, String)>>)> {
        let schema = match schema {
            Some(s) => s,
            None => {
                let sql = statement(doc, version, "current_schema", &[])?;
                let rows = self.query(&sql)?;
                match rows.as_ref().and_then(|r| r.rows.first()).and_then(|r| r.first().cloned().flatten()) {
                    Some(s) if !s.is_empty() => s,
                    other => return Err(fail(E_PROTOCOL, format!("{label}: the server gave no current schema ({other:?})"))),
                }
            }
        };
        let Some(rows) = self.catalog().query_found("columns", &[("schema", &schema), ("relation", table)])? else {
            return Ok((schema, None));
        };
        let kind = rows.row(0).and_then(|r| r.get("relation_type")).unwrap_or("").to_string();
        if !jarr(doc, "target_relation_types").iter().any(|t| matches!(t, Json::Str(s) if *s == kind)) {
            return Err(fail(E_KIND, format!("{label}: {schema}.{table} is a {kind}, not a table")));
        }
        let mut cols = Vec::with_capacity(rows.len());
        for r in rows.iter() {
            match (r.get("attname"), r.get("format_type")) {
                (Some(n), Some(t)) => cols.push((n.to_string(), t.to_uppercase())),
                _ => return Err(fail(E_PROTOCOL, format!("{label}: a column row of {schema}.{table} has no name or type"))),
            }
        }
        Ok((schema, Some(cols)))
    }

    #[allow(clippy::too_many_arguments)]
    fn load_execute(&mut self, doc: &Json, version: &[u32], label: &str, qualified: &str, cols: &[Col],
                    create_sql: Option<&str>, data: &Path, work: &Path, sent: u64, max_errors: u64,
                    src: &dyn Source) -> Result<LoadResult> {
        // NPS fails the statement when the bad count REACHES MAXERRORS, and
        // MAXERRORS 0 means no limit: send max_errors + 1 (bulk-load.json).
        let maxerrors = max_errors.checked_add(1)
            .ok_or_else(|| fail(E_ARG, format!("{label}: max_errors {max_errors} is too large")))?.to_string();
        let data_text = data.to_str().ok_or_else(|| fail(E_IO, format!("{label}: the data path {data:?} is not UTF-8")))?;
        let work_text = work.to_str().ok_or_else(|| fail(E_IO, format!("{label}: the work path {work:?} is not UTF-8")))?;
        let mut options = Vec::new();
        let mut seen = BTreeSet::new();
        for r in active(jarr(doc, "using_options"), version)? {
            let opt = jstr(r, "option").ok_or_else(|| rules_err("a using_options row has no option"))?;
            if !seen.insert(opt.to_string()) { continue; }
            let value = fill(jstr(r, "value").unwrap_or(""), "using_options", &[("maxerrors", &maxerrors),
                                                                               ("logdir", &literal(work_text))])?;
            options.push(format!("{opt} {value}"));
        }
        let target: Vec<String> = cols.iter().map(|c| ident(&c.name)).collect();
        let external: Vec<String> = cols.iter().map(|c| format!("{} {}", ident(&c.name), c.ty())).collect();
        let insert_sql = statement(doc, version, "insert", &[
            ("table", qualified), ("target_columns", &target.join(", ")), ("file", &literal(data_text)),
            ("external_columns", &external.join(", ")), ("options", &options.join(" "))])?;
        let canon_data = std::fs::canonicalize(data)
            .map_err(|e| fail(E_IO, format!("{label}: cannot resolve the data file {data:?}: {e}")))?;
        // With no open transaction the helper owns one for CREATE TABLE and
        // the INSERT: a failure leaves neither a table nor rows. In the
        // caller's transaction it never commits.
        let own_tx = !self.in_transaction();
        let kept = if own_tx { "; the load is rolled back" }
                   else { "; the INSERT ran in your open transaction: call rollback()" };
        let mut created = false;
        // True once the INSERT was sent: from then on the server may have
        // inserted rows.
        let insert_ran = std::cell::Cell::new(false);
        // Warnings of the body are written after the transaction ends: the
        // COMMIT or ROLLBACK is a new call and clears notices().
        let mut warns: Vec<String> = Vec::new();
        let body = |c: &mut Connection, created: &mut bool, warns: &mut Vec<String>| -> Result<(u64, Vec<BadRow>)> {
            if let Some(sql) = create_sql {
                c.execute(sql)?;
                *created = true;
            }
            if sent == 0 { return Ok((0, Vec::new())); }
            // (GH #122) Windows with local_data_dir: keep the work directory
            // open, so that the server's log (the bad rows) is written into it
            // relative to the handle. A directory that is not the one the
            // driver created fails the load before the INSERT.
            #[cfg(windows)]
            let work_dir = match &c.local_data_dir {
                Some(root) => Some(crate::extopen::WorkDir::open(work, root).map_err(|e| fail(E_IO, format!(
                    "{label}: cannot open the work directory {work:?}: {}",
                    match e { crate::extopen::OpenFail::Violation(w) => w, crate::extopen::OpenFail::Io(e) => e.to_string() })))?),
                None => None,
            };
            c.load_expect = Some(LoadExpect { file: canon_data.clone(), dir: work.to_path_buf(), served: false,
                                              warnings: Vec::new(), #[cfg(windows)] work: work_dir,
                                              memory_logs: Vec::new() });
            insert_ran.set(true);
            let r = c.query(&insert_sql);
            let expect = c.load_expect.take();
            let served = expect.as_ref().is_some_and(|e| e.served);
            // A log file that could not be written is a WARNING of the load.
            let mut memory_logs = Vec::new();
            if let Some(e) = expect {
                warns.extend(e.warnings.into_iter().map(|w| format!("{label}: {w}")));
                memory_logs = e.memory_logs;
            }
            if let Err(mut e) = r {
                let bad = logged_bad_rows(label, work, &memory_logs, cols, src, warns);
                // MAXERRORS is max_errors + 1, so only more bad rows than
                // max_errors identify the MAXERRORS failure. Any other
                // server error (a cancel, a disk full) keeps its own text and
                // SQLSTATE; the logged rows go with it.
                if (bad.len() as u64) <= max_errors {
                    e.bad_rows = bad;
                    return Err(e);
                }
                #[cfg(feature = "log")]
                log::debug!(target: "smartwire", "{label}: bad rows: {}", describe_full(&bad));
                let mut err = fail(E_DATA, format!(
                    "{label}: the server refused {} of {sent} rows, and max_errors is {max_errors}, so nothing is \
                     loaded: {}; server: {}", bad.len(), describe(&bad), e.message()));
                err.bad_rows = bad;
                return Err(err);
            }
            if !served {
                // A count from a file that the driver did not send is no proof of a load.
                return Err(fail(E_PROTOCOL, format!("{label}: the server did not read the client file of the load{kept}")));
            }
            let tag = c.status_message().unwrap_or("").to_string();
            let inserted = insert_count(&tag).ok_or_else(|| fail(E_PROTOCOL, format!(
                "{label}: the INSERT gave the command tag {tag:?}, not 'INSERT 0 <rows>'{kept}")))?;
            if inserted > sent {
                return Err(fail(E_PROTOCOL, format!("{label}: the server inserted {inserted} rows, but {sent} were sent{kept}")));
            }
            let bad = logged_bad_rows(label, work, &memory_logs, cols, src, warns);
            if sent - inserted > max_errors {
                // MAXERRORS should have failed the statement; a load never
                // drops a row in silence.
                let shown = if bad.is_empty() { "no bad row is logged".to_string() } else { describe(&bad) };
                let mut err = fail(E_DATA, format!(
                    "{label}: the server inserted {inserted} of {sent} rows, and max_errors is {max_errors}: {shown}{kept}"));
                err.bad_rows = bad;
                return Err(err);
            }
            Ok((inserted, bad))
        };
        let outcome = if own_tx {
            let mut tx = self.transaction()?;
            match body(&mut tx, &mut created, &mut warns) {
                Ok(v) => tx.commit().map(|()| v),
                Err(e) => {
                    if let Err(re) = tx.rollback() {
                        self.load_warning(format!("{label}: the ROLLBACK after the failed load failed: {re}"));
                    }
                    Err(e)
                }
            }
        } else {
            let r = body(self, &mut created, &mut warns);
            if r.is_err() && created {
                let drop_sql = statement(doc, version, "drop_table", &[("table", qualified)])?;
                self.drop_created(label, qualified, &drop_sql);
            }
            // (FAILED LOAD IN CALLER TX, contract 7.5 rule 18) The driver
            // failed the load after the server's INSERT may have run (the log
            // outside the work directory, MAXERRORS ignored, the file never
            // read, a count above the rows sent, any other check). Rows may
            // be in the table, so the caller's transaction must not commit:
            // only ROLLBACK may run, and COMMIT throws. WHY: the error alone
            // is easy to ignore, and a later COMMIT would keep the rows of a
            // load that the driver called failed.
            if r.is_err() && insert_ran.get() && self.in_tx { self.tx_failed = true; }
            r
        };
        for w in warns { self.load_warning(w); }
        let (inserted, bad) = outcome?;
        let rejected = sent - inserted;
        #[cfg(feature = "log")]
        log::info!(target: "smartwire", "{label}: {qualified}: {sent} rows sent, {inserted} inserted, {rejected} rejected");
        if rejected > 0 {
            let shown = if bad.is_empty() { "no bad row is logged".to_string() } else { describe(&bad) };
            self.load_warning(format!("{label}: {qualified}: {rejected} rows rejected (max_errors {max_errors}): {shown}"));
            // The full server reason (it can quote the field) goes to DEBUG
            // only; the result holds it in bad_rows.
            #[cfg(feature = "log")]
            if !bad.is_empty() { log::debug!(target: "smartwire", "{label}: {qualified}: bad rows: {}", describe_full(&bad)); }
        }
        Ok(LoadResult { table: qualified.to_string(), sent, inserted, rejected, created, bad_rows: bad })
    }

    /// A table that the helper created in the caller's transaction must not
    /// stay after a failed load. After a server error the transaction is
    /// aborted: no DROP can run, and the caller's rollback() removes it.
    fn drop_created(&mut self, label: &str, qualified: &str, sql: &str) {
        if self.closed { return; }   // the server rolls back a closed session
        if self.tx_failed {
            self.load_warning(format!("{label}: the load failed and the transaction is aborted; rollback() removes \
                                       the table {qualified} that the load created (it cannot commit)"));
            return;
        }
        if !self.in_tx { return; }
        if let Err(e) = self.execute(sql) {
            self.load_warning(format!("{label}: DROP TABLE {qualified} after the failed load failed: {e}; \
                                       rollback() removes it"));
        }
    }
}

// ---------------------------------------------------------------- the file

fn rules_err(msg: impl std::fmt::Display) -> Error { fail(E_RULES, format!("bulk-load.json: {msg}")) }

/// The parsed rules file of the crate. It is parsed once per process; a
/// broken file is an error at every load, never a panic.
pub(crate) fn document() -> Result<&'static Json> {
    static DOC: OnceLock<std::result::Result<Json, String>> = OnceLock::new();
    DOC.get_or_init(|| Json::parse(RULES_JSON)).as_ref().map_err(|e| rules_err(format!("cannot parse: {e}")))
}

/// The structure that this reader relies on. The full validation is the
/// packaging gate `packaging/bulk_load.py`.
fn check_document(doc: &Json) -> Result<()> {
    match doc.get("version") {
        Some(Json::Num(v)) if *v == SUPPORTED_FILE_VERSION as f64 => {}
        other => return Err(rules_err(format!("file version {other:?} is not supported (this driver reads version \
                                               {SUPPORTED_FILE_VERSION})"))),
    }
    for name in ["statements", "using_options", "kind_merge", "type_rules", "text_rules", "column_encodings",
                 "float_text_rules", "value_refusals", "target_relation_types"] {
        if !matches!(doc.get(name), Some(Json::Arr(_))) { return Err(rules_err(format!("{name:?} must be a list"))); }
    }
    for name in ["escape_rules", "csv_rules"] {
        if !matches!(doc.get(name), Some(Json::Obj(_))) { return Err(rules_err(format!("{name:?} must be an object"))); }
    }
    check_rule_keys(doc)
}

/// (RULE KEYS, contract 7.5 rule 11) The statistics that a type rule may
/// name: the only ones that `Col::stat` knows.
const STATS: [&str; 6] = ["min_value", "max_value", "precision", "scale", "max_chars", "max_bytes"];

/// Every key and value of the rules file that this reader depends on is one
/// that it implements; anything else is an error when the file loads. WHY:
/// a typo such as the stat `min_valu` or the placeholder `{precison}` would
/// otherwise give a silent wrong type or no limit at all. The checks of the
/// rows apply to ACTIVE rows only: a row that is switched off may name a
/// value that this driver does not implement yet. The same five checks as
/// the Python `_check_rule_keys`: (a) limit stats and keys, (b) template
/// placeholders, (c) using_options placeholders, (d) ignore_case is a
/// boolean, (e) escape is one character.
fn check_rule_keys(doc: &Json) -> Result<()> {
    let bad = |what: String| rules_err(format!("{what}; this driver does not implement it"));
    let on = |name: &str| jarr(doc, name).iter()
        .filter(|r| matches!(r.get("is_active"), Some(Json::Bool(true)))).collect::<Vec<_>>();
    // The placeholders {name} of a text.
    let holes = |t: &str| -> Vec<String> {
        let mut out = Vec::new();
        let mut rest = t;
        while let Some(open) = rest.find('{') {
            let tail = &rest[open + 1..];
            let end = tail.find(|c: char| !(c.is_ascii_lowercase() || c == '_')).unwrap_or(tail.len());
            if end > 0 && tail[end..].starts_with('}') { out.push(tail[..end].to_string()); rest = &tail[end + 1..]; }
            else { rest = tail; }
        }
        out
    };
    if let Some(Json::Obj(csv)) = doc.get("csv_rules") {
        for (k, _) in csv {
            if !["encoding", "strip_bom", "unquoted_empty", "quoted_empty", "record_ends", "skip_empty_lines",
                 "conflict_kind", "about"].contains(&k.as_str()) {
                return Err(bad(format!("csv_rules has the key {k:?}")));
            }
        }
        for k in ["strip_bom", "skip_empty_lines"] {
            if !matches!(csv.iter().find(|(n, _)| n == k).map(|(_, v)| v), Some(Json::Bool(_))) {
                return Err(bad(format!("csv_rules.{k} is not true or false")));
            }
        }
        let ends: Vec<&str> = jarr(doc.get("csv_rules").unwrap_or(&Json::Null), "record_ends").iter()
            .filter_map(|e| if let Json::Str(s) = e { Some(s.as_str()) } else { None }).collect();
        let mut sorted = ends.clone();
        sorted.sort_unstable();
        if ends.len() != 3 || sorted != ["\n", "\r", "\r\n"] {
            return Err(bad("csv_rules.record_ends is not [CR LF, LF, CR]".to_string()));
        }
    }
    if let Some(Json::Obj(esc)) = doc.get("escape_rules") {
        for (k, _) in esc {
            if !["delimiter", "escape", "null_marker", "record_end", "escaped_characters", "refused_characters",
                 "about", "proof"].contains(&k.as_str()) {
                return Err(bad(format!("escape_rules has the key {k:?}")));
            }
        }
        let e = doc.get("escape_rules").and_then(|r| jstr(r, "escape"));
        if e.is_none_or(|e| e.chars().count() != 1) { return Err(bad("escape_rules.escape is not one character".to_string())); }
    }
    for r in on("column_encodings") {
        if !matches!(jstr(r, "encoding"), Some("latin9" | "utf-8" | "ascii" | "binary")) {
            return Err(bad(format!("column_encodings has the encoding {:?}", jstr(r, "encoding"))));
        }
    }
    for r in on("float_text_rules") {
        if !matches!(jstr(r, "form"), Some("positional" | "shortest")) {
            return Err(bad(format!("float_text_rules has the form {:?}", jstr(r, "form"))));
        }
    }
    for r in on("text_rules") {
        let k = jstr(r, "kind").unwrap_or("");
        if Kind::from_name(k).is_none_or(|k| k == Kind::Bytes) {
            return Err(bad(format!("text_rules has the kind {k:?}, which cannot come from CSV text")));
        }
    }
    for r in on("value_refusals") {
        if !matches!(r.get("ignore_case"), Some(Json::Bool(_))) {
            return Err(bad("value_refusals.ignore_case is not true or false".to_string()));
        }
    }
    for r in on("type_rules") {
        for lim in jarr(r, "limits") {
            let ok_keys = matches!(lim, Json::Obj(m) if m.iter().all(|(k, _)| ["stat", "min", "max"].contains(&k.as_str())));
            if !ok_keys || !jstr(lim, "stat").is_some_and(|s| STATS.contains(&s)) {
                return Err(bad(format!("type_rules has a limit on the stat {:?} (known stats: {}; keys stat, min, max)",
                                       jstr(lim, "stat"), STATS.join(", "))));
            }
        }
        for name in holes(jstr(r, "template").unwrap_or("")) {
            if !STATS.contains(&name.as_str()) { return Err(bad(format!("type_rules has the template placeholder {{{name}}}"))); }
        }
    }
    for r in on("using_options") {
        for name in holes(jstr(r, "value").unwrap_or("")) {
            if name != "maxerrors" && name != "logdir" {
                return Err(bad(format!("using_options has the placeholder {{{name}}}")));
            }
        }
    }
    Ok(())
}

fn jstr<'a>(j: &'a Json, k: &str) -> Option<&'a str> {
    match j.get(k) { Some(Json::Str(s)) => Some(s), _ => None }
}
fn jarr<'a>(j: &'a Json, k: &str) -> &'a [Json] {
    match j.get(k) { Some(Json::Arr(a)) => a, _ => &[] }
}

/// The active rows in the version range, in rule_order.
fn active<'a>(rows: &'a [Json], version: &[u32]) -> Result<Vec<&'a Json>> {
    let mut out = Vec::new();
    for r in rows {
        if matches!(r.get("is_active"), Some(Json::Bool(true))) && catalog::in_range(r, version)? { out.push(r); }
    }
    out.sort_by(|a, b| catalog::rule_order(a).partial_cmp(&catalog::rule_order(b)).unwrap_or(std::cmp::Ordering::Equal));
    Ok(out)
}

/// Replace each `{name}` of `template` with its value, in one pass: a
/// value that holds a `{...}` is never scanned again. An unknown name is
/// an error of the rules file.
fn fill(template: &str, what: &str, values: &[(&str, &str)]) -> Result<String> {
    let mut out = String::with_capacity(template.len());
    let mut rest = template;
    while let Some(open) = rest.find('{') {
        out.push_str(&rest[..open]);
        let tail = &rest[open + 1..];
        let end = tail.find(|c: char| !(c.is_ascii_lowercase() || c == '_')).unwrap_or(tail.len());
        if end > 0 && tail[end..].starts_with('}') {
            let name = &tail[..end];
            let v = values.iter().find(|(n, _)| *n == name)
                .ok_or_else(|| rules_err(format!("{what}: unknown placeholder {{{name}}}")))?;
            out.push_str(v.1);
            rest = &tail[end + 1..];
        } else {
            out.push('{');
            rest = tail;
        }
    }
    out.push_str(rest);
    Ok(out)
}

fn statement(doc: &Json, version: &[u32], key: &str, values: &[(&str, &str)]) -> Result<String> {
    for r in active(jarr(doc, "statements"), version)? {
        if jstr(r, "key") == Some(key) {
            let sql = jstr(r, "sql").ok_or_else(|| rules_err(format!("statement {key:?} has no sql")))?;
            return fill(sql, key, values);
        }
    }
    let v: Vec<String> = version.iter().map(u32::to_string).collect();
    Err(rules_err(format!("no active statement {key:?} for NPS {}", v.join("."))))
}

/// The first active row whose `field` pattern matches the start of `text`.
fn first_match<'a>(doc: &'a Json, section: &str, version: &[u32], field: &str, text: &str) -> Result<&'a Json> {
    for r in active(jarr(doc, section), version)? {
        let pat = jstr(r, field).ok_or_else(|| rules_err(format!("a {section} row has no {field}")))?;
        if Regex::new(pat, false).map_err(|e| rules_err(format!("{section}: {e}")))?.prefix_match(text) {
            return Ok(r);
        }
    }
    Err(rules_err(format!("no active {section} row for {text:?}")))
}

// ---------------------------------------------------------------- names and SQL

fn check_name(label: &str, what: &str, name: &str) -> Result<()> {
    if name.is_empty() || name.contains('\0') {
        return Err(fail(E_NAME, format!("{label}: {what} must be a non-empty name with no NUL character (got {name:?})")));
    }
    Ok(())
}

/// The name as NPS stores it. ONE parser: the catalog fold
/// ([`catalog::fold_name`]) folds a plain name and reads a quoted one. The
/// load refuses three inputs BEFORE that call (contract 7.2, rule 5): an
/// empty quoted name (`""`), a plain name with a double quote inside
/// (`a"b`, `abc"`), and a quoted name that is not complete (a lone quote).
/// The catalog gives a name for the first two.
fn resolve_name(label: &str, what: &str, name: &str, case: &str) -> Result<String> {
    check_name(label, what, name)?;
    if let Some(rest) = name.strip_prefix('"') {
        match rest.strip_suffix('"') {
            Some(inner) if !inner.replace("\"\"", "").contains('"') => {
                if inner.is_empty() {
                    return Err(fail(E_NAME, format!("{label}: {what} {name:?}: a quoted name must not be empty")));
                }
            }
            _ => return Err(fail(E_NAME, format!(
                "{label}: {what} {name:?}: a quoted name must start and end with a double quote, with \"\" for a \
                 double quote inside"))),
        }
    } else if name.contains('"') {
        return Err(fail(E_NAME, format!(
            "{label}: {what} {name:?}: a plain name must not hold a double quote; write the name in double quotes, \
             with \"\" for a double quote inside")));
    } else if name.contains('.') {
        // "sales.orders" is one name to the load, not a schema and a table:
        // without this refusal it created the table "SALES.ORDERS".
        return Err(fail(E_NAME, format!(
            "{label}: {what} {name:?}: a plain name must not hold a '.'; give the schema in LoadOptions::schema, \
             or write the name in double quotes when the '.' is part of it")));
    }
    catalog::fold_name(case, name)
}

/// A canonical path without the Windows verbatim prefix: `\\?\C:\x`
/// becomes `C:\x` and `\\?\UNC\srv\share\x` becomes `\\srv\share\x`.
/// Any other path is unchanged. Checked on every platform, because the
/// test needs no Windows file system.
pub(crate) fn plain_path(p: PathBuf) -> PathBuf {
    let Some(s) = p.to_str() else { return p; };
    if let Some(rest) = s.strip_prefix(r"\\?\UNC\") {
        return PathBuf::from(format!(r"\\{rest}"));
    }
    match s.strip_prefix(r"\\?\") {
        Some(rest) if rest.as_bytes().get(1) == Some(&b':') && rest.as_bytes()[0].is_ascii_alphabetic() => PathBuf::from(rest),
        _ => p,
    }
}

fn ident(name: &str) -> String { format!("\"{}\"", name.replace('"', "\"\"")) }
fn literal(text: &str) -> String { format!("'{}'", text.replace('\'', "''")) }

/// The given columns as (name, TYPE or None). A type goes into the SQL
/// text, so it must be words with an optional (n) or (n,m), nothing else.
fn parse_columns(label: &str, columns: Option<&[LoadColumn]>) -> Result<Option<Vec<(String, Option<String>)>>> {
    let Some(columns) = columns else { return Ok(None); };
    static TYPE_RE: OnceLock<Regex> = OnceLock::new();
    let type_re = TYPE_RE.get_or_init(|| Regex::new(
        "^[A-Za-z][A-Za-z0-9_]*( [A-Za-z][A-Za-z0-9_]*)*(\\( ?[0-9]+ ?(, ?[0-9]+ ?)?\\))?$", false)
        .expect("the column type pattern compiles"));
    let mut out: Vec<(String, Option<String>)> = Vec::with_capacity(columns.len());
    for c in columns {
        check_name(label, "a column name", &c.name)?;
        let ty = match &c.sql_type {
            None => None,
            Some(t) => {
                let t = t.split_whitespace().collect::<Vec<_>>().join(" ");
                if !type_re.full_match(&t) {
                    return Err(fail(E_ARG, format!("{label}: columns: {t:?} is not a column type such as INTEGER, \
                                                    NUMERIC(12,2) or NVARCHAR(40)")));
                }
                Some(t.to_uppercase())
            }
        };
        if out.iter().any(|(n, _)| *n == c.name) {
            return Err(fail(E_DUP, format!("{label}: columns: {:?} is given twice", c.name)));
        }
        out.push((c.name.clone(), ty));
    }
    if out.is_empty() { return Err(fail(E_ARG, format!("{label}: columns must not be empty"))); }
    Ok(Some(out))
}

/// The columns in load order (Python `_plan`). Duplicate names are refused
/// here, for a new and an existing table, before any temporary file.
fn plan(label: &str, names: Option<Vec<String>>, given: Option<Vec<(String, Option<String>)>>,
        existing: Option<&[(String, String)]>, schema: &str, table: &str) -> Result<Vec<Col>> {
    let names: Option<Vec<String>> = match &given { Some(g) => Some(g.iter().map(|(n, _)| n.clone()).collect()), None => names };
    let mut seen = BTreeSet::new();
    for n in names.iter().flatten() {
        if !seen.insert(n.as_str()) {
            return Err(fail(E_DUP, format!("{label}: the column {n:?} is given twice")));
        }
    }
    if let Some(existing) = existing {
        let names = names.unwrap_or_else(|| existing.iter().map(|(n, _)| n.clone()).collect());
        return names.into_iter().map(|n| {
            // The type of the table decides, also when columns gives one.
            match existing.iter().find(|(c, _)| *c == n) {
                Some((_, t)) => Ok(Col::new(n, Some(t.clone()))),
                None => Err(fail(E_COLUMN, format!(
                    "{label}: {schema}.{table} has no column {n:?} (a plain name folds to the case of the server; the \
                     columns are {})", existing.iter().map(|(c, _)| c.as_str()).collect::<Vec<_>>().join(", ")))),
            }
        }).collect();
    }
    let Some(names) = names else {
        return Err(fail(E_ARG, format!("{label}: {schema}.{table} does not exist, and the rows give no column names: \
                                        give columns")));
    };
    Ok(names.into_iter().map(|n| {
        let t = given.as_ref().and_then(|g| g.iter().find(|(x, _)| *x == n)).and_then(|(_, t)| t.clone());
        Col::new(n, t)
    }).collect())
}

// ---------------------------------------------------------------- value kinds

/// The kinds of `bulk-load.json` value_kinds.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Kind { Boolean, Bytes, Date, Decimal, Float, Integer, Text, Time, Timestamp }

impl Kind {
    fn name(self) -> &'static str {
        match self {
            Kind::Boolean => "boolean", Kind::Bytes => "bytes", Kind::Date => "date", Kind::Decimal => "decimal",
            Kind::Float => "float", Kind::Integer => "integer", Kind::Text => "text", Kind::Time => "time",
            Kind::Timestamp => "timestamp",
        }
    }
    fn from_name(n: &str) -> Option<Kind> {
        [Kind::Boolean, Kind::Bytes, Kind::Date, Kind::Decimal, Kind::Float, Kind::Integer, Kind::Text, Kind::Time,
         Kind::Timestamp].into_iter().find(|k| k.name() == n)
    }
}

/// The kind of a [`Value`] (bulk-load.json value_kinds), or `None` for
/// NULL. The only list of types in the load. A value with a time zone or
/// an interval cannot load: an error that says why.
fn value_kind(v: &Value) -> std::result::Result<Option<Kind>, String> {
    Ok(Some(match v {
        Value::Null => return Ok(None),
        Value::Bool(_) => Kind::Boolean,
        Value::Int(_) => Kind::Integer,
        Value::Numeric(_) => Kind::Decimal,
        Value::Float(_) => Kind::Float,
        Value::Date(_) => Kind::Date,
        Value::Timestamp(_) => Kind::Timestamp,
        Value::Time(_) => Kind::Time,
        Value::Text(_) => Kind::Text,
        Value::Bytes(_) => Kind::Bytes,
        Value::TimeTz(_) => return Err("a TimeTz value cannot load: an external table reads no time zone; give a \
                                         Time".into()),
        Value::Interval(_) => return Err("an Interval value cannot load: give Int, Float, Numeric, Bool, Date, \
                                           Timestamp, Time, Text or Bytes".into()),
    }))
}

/// One field before it is escaped and encoded.
enum Field { Text(String), Bytes(Vec<u8>) }

fn date_text(d: crate::Date) -> std::result::Result<String, String> {
    // DATESTYLE 'YMD' reads a 4-digit year; a BC date or a year after 9999
    // has no such form.
    if !(1..=9999).contains(&d.year()) {
        return Err("the date cannot load: the load writes YYYY-MM-DD with a year from 1 to 9999".to_string());
    }
    Ok(format!("{:04}-{:02}-{:02}", d.year(), d.month(), d.day()))
}
fn time_text(t: crate::Time) -> String {
    let base = format!("{:02}:{:02}:{:02}", t.hour(), t.minute(), t.second());
    if t.microsecond() == 0 { base } else { format!("{base}.{:06}", t.microsecond()) }
}

/// The text form of a value (bulk-load.json value_kinds). `positional`:
/// the float_text_rules form of the column (NUMERIC refuses an exponent).
fn value_text(v: &Value, positional: bool) -> std::result::Result<Field, String> {
    Ok(Field::Text(match v {
        Value::Bool(b) => if *b { "1" } else { "0" }.to_string(),
        Value::Int(i) => i.to_string(),
        Value::Numeric(n) => n.to_string(),
        Value::Float(f) if positional => {
            if !f.is_finite() { return Err("NaN or infinity cannot load into a NUMERIC column".into()); }
            // Display gives the shortest digits that read back, with no exponent.
            format!("{f}")
        }
        Value::Float(f) if f.is_nan() => "nan".into(),
        Value::Float(f) if f.is_infinite() => if *f > 0.0 { "inf" } else { "-inf" }.into(),
        Value::Float(f) => fmt_float(*f, f64_digits),
        Value::Date(d) => date_text(*d)?,
        Value::Timestamp(t) => format!("{} {}", date_text(t.date())?, time_text(t.time())),
        Value::Time(t) => time_text(*t),
        Value::Text(s) => s.clone(),
        Value::Bytes(b) => return Ok(Field::Bytes(b.clone())),
        Value::Null | Value::TimeTz(_) | Value::Interval(_) => return Err("this value has no text form".into()),
    }))
}

/// CSV: after a text_rules pattern matches, the value must also convert to
/// its kind; otherwise the next rule is tried ("2024-13-45" is text).
fn text_converts(kind: Kind, t: &str) -> bool {
    let two = |s: &str| s.len() == 2 && s.bytes().all(|b| b.is_ascii_digit());
    let clock = |s: &str| -> bool {
        let (hms, frac) = s.split_once('.').unwrap_or((s, ""));
        let p: Vec<&str> = hms.split(':').collect();
        p.len() == 3 && p.iter().all(|x| two(x))
            && p[0].parse::<u32>().is_ok_and(|h| h < 24) && p[1].parse::<u32>().is_ok_and(|m| m < 60)
            && p[2].parse::<u32>().is_ok_and(|s| s < 60)
            && (!s.contains('.') || (!frac.is_empty() && frac.len() <= 6 && frac.bytes().all(|b| b.is_ascii_digit())))
    };
    let date = |s: &str| -> bool {
        let p: Vec<&str> = s.split('-').collect();
        p.len() == 3 && p[0].len() == 4 && two(p[1]) && two(p[2]) && p[0].bytes().all(|b| b.is_ascii_digit())
            && p[0].parse::<i32>().is_ok_and(|y| y >= 1)
            && crate::Date::new(p[0].parse().unwrap_or(0), p[1].parse().unwrap_or(0), p[2].parse().unwrap_or(0)).is_some()
    };
    match kind {
        Kind::Integer => t.trim_start_matches(['+', '-']).bytes().all(|b| b.is_ascii_digit()) && !t.is_empty(),
        Kind::Decimal => decimal_digits(t).is_some(),
        Kind::Float => t.parse::<f64>().is_ok(),
        Kind::Boolean => t == "1" || t == "0",
        Kind::Date => date(t),
        Kind::Timestamp => t.split_once(' ').is_some_and(|(d, c)| date(d) && clock(c)),
        Kind::Time => clock(t),
        Kind::Text => true,
        Kind::Bytes => false,
    }
}

/// (digits before the point with no leading zero, digits after the point)
/// of a positional decimal text such as "-12.50".
fn decimal_digits(t: &str) -> Option<(usize, usize)> {
    let t = t.trim_start_matches(['+', '-']);
    let (whole, frac) = t.split_once('.').unwrap_or((t, ""));
    if whole.is_empty() || !whole.bytes().all(|b| b.is_ascii_digit()) || !frac.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    Some((whole.trim_start_matches('0').len(), frac.len()))
}

// ---------------------------------------------------------------- columns

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Encoding { Latin9, Utf8, Ascii, Binary }

/// One loaded column: its name, its SQL type, how its values are written,
/// and (for a new column) the statistics of its values.
struct Col {
    name: String,
    /// The name that the caller gave (a key of a map row).
    key: String,
    sql_type: Option<String>,
    kinds: BTreeSet<Kind>,
    min_value: Option<i128>,
    max_value: Option<i128>,
    /// An integer beyond i128: no BIGINT and no NUMERIC rule can hold it.
    int_overflow: bool,
    int_digits: usize,
    scale: usize,
    max_chars: usize,
    max_bytes: usize,
    encoding: Encoding,
    positional: bool,
    refusals: Vec<(Regex, String)>,
}

impl Col {
    fn new(name: String, sql_type: Option<String>) -> Col {
        Col { key: name.clone(), name, sql_type, kinds: BTreeSet::new(), min_value: None, max_value: None,
              int_overflow: false, int_digits: 0, scale: 0, max_chars: 0, max_bytes: 0, encoding: Encoding::Ascii,
              positional: false, refusals: Vec::new() }
    }
    fn ty(&self) -> &str { self.sql_type.as_deref().unwrap_or("") }

    fn observe_int_text(&mut self, digits_text: &str) {
        let digits = digits_text.trim_start_matches(['+', '-']).trim_start_matches('0');
        self.int_digits = self.int_digits.max(digits.len().max(1));
        match digits_text.trim_start_matches('+').parse::<i128>() {
            Ok(v) => {
                self.min_value = Some(self.min_value.map_or(v, |m| m.min(v)));
                self.max_value = Some(self.max_value.map_or(v, |m| m.max(v)));
            }
            Err(_) => self.int_overflow = true,
        }
    }

    /// Collect the kind and the statistics of one value (pass 1).
    fn observe(&mut self, kind: Kind, v: &Value) {
        self.kinds.insert(kind);
        match v {
            Value::Int(i) => self.observe_int_text(&i.to_string()),
            Value::Numeric(n) => {
                if let Some((w, s)) = decimal_digits(&n.to_string()) {
                    self.int_digits = self.int_digits.max(w);
                    self.scale = self.scale.max(s);
                }
            }
            Value::Text(s) => self.max_chars = self.max_chars.max(s.chars().count()),
            Value::Bytes(b) => self.max_bytes = self.max_bytes.max(b.len()),
            _ => {}
        }
    }

    /// load_csv: the kind and the statistics of one CSV text. A conflict
    /// of kinds makes the column text, so the length of every value counts.
    fn observe_csv(&mut self, kind: Kind, text: &str) {
        self.kinds.insert(kind);
        self.max_chars = self.max_chars.max(text.chars().count());
        match kind {
            Kind::Integer => self.observe_int_text(text),
            Kind::Decimal => if let Some((w, s)) = decimal_digits(text) {
                self.int_digits = self.int_digits.max(w);
                self.scale = self.scale.max(s);
            },
            _ => {}
        }
    }

    fn stat(&self, name: &str) -> Option<i128> {
        match name {
            "min_value" if !self.int_overflow => self.min_value,
            "max_value" if !self.int_overflow => self.max_value,
            "precision" => Some((self.int_digits + self.scale).max(1) as i128),
            "scale" => Some(self.scale as i128),
            "max_chars" => Some(self.max_chars.max(1) as i128),
            "max_bytes" => Some(self.max_bytes.max(1) as i128),
            _ => None,
        }
    }

    /// The write rules of the column type: column_encodings,
    /// float_text_rules and value_refusals.
    fn bind_rules(&mut self, doc: &Json, version: &[u32]) -> Result<()> {
        let t = self.ty().to_uppercase();
        self.encoding = match jstr(first_match(doc, "column_encodings", version, "format_type_pattern", &t)?, "encoding") {
            Some("latin9") => Encoding::Latin9,
            Some("utf-8") => Encoding::Utf8,
            Some("ascii") => Encoding::Ascii,
            Some("binary") => Encoding::Binary,
            other => return Err(rules_err(format!("column_encodings: the encoding {other:?} is not known"))),
        };
        self.positional = match jstr(first_match(doc, "float_text_rules", version, "format_type_pattern", &t)?, "form") {
            Some("positional") => true,
            Some("shortest") => false,
            other => return Err(rules_err(format!("float_text_rules: the form {other:?} is not known"))),
        };
        self.refusals.clear();
        for r in active(jarr(doc, "value_refusals"), version)? {
            let ft = jstr(r, "format_type_pattern").ok_or_else(|| rules_err("a value_refusals row has no format_type_pattern"))?;
            if !Regex::new(ft, false).map_err(|e| rules_err(format!("value_refusals: {e}")))?.prefix_match(&t) { continue; }
            let tp = jstr(r, "text_pattern").ok_or_else(|| rules_err("a value_refusals row has no text_pattern"))?;
            let ci = matches!(r.get("ignore_case"), Some(Json::Bool(true)));
            let re = Regex::new(tp, ci).map_err(|e| rules_err(format!("value_refusals: {e}")))?;
            self.refusals.push((re, jstr(r, "reason").unwrap_or("").to_string()));
        }
        Ok(())
    }
}

fn merge_kind(doc: &Json, version: &[u32], col: &Col, conflict: Option<&str>, label: &str) -> Result<String> {
    let mut kinds = col.kinds.iter().map(|k| k.name());
    let Some(mut kind) = kinds.next() else {
        return jstr(doc, "null_kind").map(str::to_string).ok_or_else(|| rules_err("no null_kind"));
    };
    for other in kinds {
        let mut merged = None;
        for r in active(jarr(doc, "kind_merge"), version)? {
            let ks: BTreeSet<&str> = jarr(r, "kinds").iter().filter_map(|k| match k { Json::Str(s) => Some(s.as_str()), _ => None }).collect();
            if ks == BTreeSet::from([kind, other]) { merged = jstr(r, "result"); break; }
        }
        kind = match (merged, conflict) {
            (Some(m), _) => m,
            (None, Some(c)) => return Ok(c.to_string()),
            (None, None) => return Err(fail(E_ARG, format!(
                "{label}: column {} holds {kind} and {other} values; give its type in columns", col.name))),
        };
    }
    Ok(kind.to_string())
}

/// Compare a statistic with a limit of a type rule, exactly.
fn cmp_limit(stat: i128, limit: &Json) -> Option<std::cmp::Ordering> {
    match limit {
        Json::Int(l) => Some(stat.cmp(l)),
        Json::Num(f) if f.fract() == 0.0 && f.abs() < 9.0e15 => Some(stat.cmp(&(*f as i128))),
        Json::Num(f) => (stat as f64).partial_cmp(f),
        _ => None,
    }
}

fn type_for(doc: &Json, version: &[u32], col: &Col, kind: &str, label: &str) -> Result<String> {
    for r in active(jarr(doc, "type_rules"), version)? {
        if jstr(r, "kind") != Some(kind) { continue; }
        let fits = jarr(r, "limits").iter().all(|lim| {
            let Some(v) = jstr(lim, "stat").and_then(|s| col.stat(s)) else { return false; };
            let min_ok = lim.get("min").is_none_or(|m| cmp_limit(v, m).is_some_and(|o| o.is_ge()));
            let max_ok = lim.get("max").is_none_or(|m| cmp_limit(v, m).is_some_and(|o| o.is_le()));
            min_ok && max_ok
        });
        if fits {
            let template = jstr(r, "template").ok_or_else(|| rules_err("a type_rules row has no template"))?;
            let stats: Vec<(&str, String)> = ["precision", "scale", "max_chars", "max_bytes", "min_value", "max_value"]
                .iter().filter_map(|s| col.stat(s).map(|v| (*s, v.to_string()))).collect();
            let pairs: Vec<(&str, &str)> = stats.iter().map(|(n, v)| (*n, v.as_str())).collect();
            return fill(template, "type_rules", &pairs);
        }
    }
    // (TYPE-RULE MESSAGE) min_value and max_value are field values: they stay out.
    let stats: Vec<String> = ["max_bytes", "max_chars", "precision", "scale"].iter()
        .map(|s| format!("{s}={}", col.stat(s).map_or("None".to_string(), |v| v.to_string()))).collect();
    Err(rules_err(format!("{label}: no type rule fits the {kind} values of column {} ({}); give its type in columns",
                          col.name, stats.join(", "))))
}

// ---------------------------------------------------------------- the writer

/// Escapes and encodes the fields of one record (escape_rules).
struct Writer {
    null: Vec<u8>,
    delim: Vec<u8>,
    end: Vec<u8>,
    escape: char,
    escaped: Vec<char>,
    refused: Vec<char>,
}

impl Writer {
    fn new(doc: &Json) -> Result<Writer> {
        let r = doc.get("escape_rules").ok_or_else(|| rules_err("no escape_rules"))?;
        let s = |k: &str| jstr(r, k).ok_or_else(|| rules_err(format!("escape_rules has no {k}")));
        let one = |k: &str| -> Result<char> {
            let t = s(k)?;
            let mut it = t.chars();
            match (it.next(), it.next()) { (Some(c), None) if c.is_ascii() => Ok(c), _ => Err(rules_err(format!("escape_rules {k} must be one ASCII character"))) }
        };
        let chars = |k: &str| -> Result<Vec<char>> {
            jarr(r, k).iter().map(|c| match c {
                Json::Str(t) if t.chars().count() == 1 => Ok(t.chars().next().unwrap_or('\0')),
                _ => Err(rules_err(format!("escape_rules {k} must hold single characters"))),
            }).collect()
        };
        let escaped = chars("escaped_characters")?;
        if escaped.iter().any(|c| !c.is_ascii()) { return Err(rules_err("escape_rules escaped_characters must be ASCII")); }
        let ascii = |k: &str| -> Result<Vec<u8>> {
            let t = s(k)?;
            if t.is_ascii() { Ok(t.as_bytes().to_vec()) } else { Err(rules_err(format!("escape_rules {k} must be ASCII"))) }
        };
        Ok(Writer { null: ascii("null_marker")?, delim: ascii("delimiter")?, end: ascii("record_end")?,
                    escape: one("escape")?, escaped, refused: chars("refused_characters")? })
    }

    /// The bytes of one field. The error says why the value cannot load.
    fn field(&self, col: &Col, value: Option<Field>) -> std::result::Result<Vec<u8>, (String, &'static str)> {
        let Some(value) = value else { return Ok(self.null.clone()); };
        let ty = col.ty();
        match (col.encoding, value) {
            (Encoding::Binary, Field::Bytes(b)) => {
                for c in &self.refused {
                    if (*c as u32) < 0x100 && b.contains(&(*c as u32 as u8)) {
                        return Err((format!("the byte 0x{:02x} cannot load (the server refuses it)", *c as u32), E_DATA));
                    }
                }
                let mut out = Vec::with_capacity(b.len() + 8);
                for x in b {
                    if self.escaped.iter().any(|c| *c as u32 == x as u32) { out.push(self.escape as u8); }
                    out.push(x);
                }
                Ok(out)
            }
            (Encoding::Binary, Field::Text(_)) => Err((format!("the column type {ty} takes bytes, not text"), E_DATA)),
            (_, Field::Bytes(_)) => Err((format!("bytes cannot load into the column type {ty}"), E_DATA)),
            (enc, Field::Text(t)) => {
                if let Some(c) = t.chars().find(|c| self.refused.contains(c)) {
                    return Err((format!("the character U+{:04X} cannot load (the server refuses it)", c as u32), E_DATA));
                }
                for (re, reason) in &col.refusals {
                    if re.full_match(&t) { return Err((format!("the value cannot load into {ty}: {reason}"), E_DATA)); }
                }
                let mut out = Vec::with_capacity(t.len() + 8);
                for c in t.chars() {
                    if self.escaped.contains(&c) { out.push(self.escape as u8); }
                    match enc {
                        Encoding::Utf8 => { let mut b = [0u8; 4]; out.extend_from_slice(c.encode_utf8(&mut b).as_bytes()); }
                        Encoding::Latin9 => match crate::latin9::encode_char(c) {
                            Some(b) => out.push(b),
                            // Never replace a character: the caller must see the value.
                            None => return Err((format!("LATIN9 cannot hold the character {}", char_at(&t, c)), E_ENCODE)),
                        },
                        Encoding::Ascii if c.is_ascii() => out.push(c as u8),
                        _ => return Err((format!("ASCII cannot hold the character {}", char_at(&t, c)), E_ENCODE)),
                    }
                }
                Ok(out)
            }
        }
    }

    fn record(&self, out: &mut dyn Write, fields: &[Vec<u8>]) -> std::io::Result<()> {
        for (i, f) in fields.iter().enumerate() {
            if i > 0 { out.write_all(&self.delim)?; }
            out.write_all(f)?;
        }
        out.write_all(&self.end)
    }
}

fn row_error(label: &str, where_: &str, col: &str, why: &str, code: &str) -> Error {
    fail(code, format!("{label}: {where_}, column {col}: {why}"))
}
fn write_error(label: &str, e: std::io::Error) -> Error { fail(E_IO, format!("{label}: cannot write the data file: {e}")) }

// ---------------------------------------------------------------- the sources

/// The rows of a load: pass 1 reads the kinds and statistics of every
/// value (for a new table), pass 2 writes the records.
trait Source {
    fn pass1(&mut self, doc: &Json, version: &[u32], cols: &mut [Col]) -> Result<u64>;
    fn pass2(&mut self, cols: &[Col], w: &Writer, out: &mut dyn Write) -> Result<u64>;
    /// csv_rules.conflict_kind for a CSV file; `None` for rows of values.
    fn conflict_kind(&self, doc: &Json) -> Result<Option<String>>;
    /// The CSV line of a 1-based row.
    fn line_of(&self, row: u64) -> Option<u64>;
}

enum Rows<'a> { Lists(Vec<&'a [Value]>), Maps(Vec<Vec<(&'a str, &'a Value)>>) }

struct RowsSource<'a> { label: &'static str, rows: Rows<'a> }

impl RowsSource<'_> {
    /// The values of row `k` (1-based) in column order, after the shape checks.
    fn values<'v>(&'v self, k: usize, cols: &[Col]) -> Result<Vec<&'v Value>> {
        let label = self.label;
        match &self.rows {
            Rows::Lists(rows) => {
                let row = rows[k - 1];
                if row.len() != cols.len() {
                    return Err(fail(E_ARG, format!("{label}: row {k} has {} values, and {} columns are loaded",
                                                    row.len(), cols.len())));
                }
                Ok(row.iter().collect())
            }
            Rows::Maps(rows) => {
                let row = &rows[k - 1];
                let mut keys: Vec<&str> = row.iter().map(|(n, _)| *n).collect();
                keys.sort_unstable();
                let mut want: Vec<&str> = cols.iter().map(|c| c.key.as_str()).collect();
                want.sort_unstable();
                if keys != want {
                    // An extra key would be a value that the load drops.
                    return Err(fail(E_ARG, format!("{label}: row {k} has the keys {keys:?}, and the loaded columns \
                                                    are {want:?}")));
                }
                Ok(cols.iter().map(|c| row.iter().find(|(n, _)| *n == c.key).map(|(_, v)| *v)
                    .expect("the key set was checked")).collect())
            }
        }
    }
    fn len(&self) -> usize { match &self.rows { Rows::Lists(r) => r.len(), Rows::Maps(r) => r.len() } }
}

impl Source for RowsSource<'_> {
    fn pass1(&mut self, _doc: &Json, _version: &[u32], cols: &mut [Col]) -> Result<u64> {
        for k in 1..=self.len() {
            let vals = self.values(k, cols)?;
            for (c, v) in cols.iter_mut().zip(vals) {
                match value_kind(v) {
                    Ok(Some(kind)) => c.observe(kind, v),
                    Ok(None) => {}
                    Err(why) => return Err(row_error(self.label, &format!("row {k}"), &c.name, &why, E_DATA)),
                }
            }
        }
        Ok(self.len() as u64)
    }

    fn pass2(&mut self, cols: &[Col], w: &Writer, out: &mut dyn Write) -> Result<u64> {
        let label = self.label;
        for k in 1..=self.len() {
            let vals = self.values(k, cols)?;
            let mut fields = Vec::with_capacity(cols.len());
            for (c, v) in cols.iter().zip(vals) {
                let field = match value_kind(v) {
                    Ok(None) => None,
                    Ok(Some(_)) => Some(value_text(v, c.positional)
                        .map_err(|why| row_error(label, &format!("row {k}"), &c.name, &why, E_DATA))?),
                    Err(why) => return Err(row_error(label, &format!("row {k}"), &c.name, &why, E_DATA)),
                };
                fields.push(w.field(c, field).map_err(|(why, code)| row_error(label, &format!("row {k}"), &c.name, &why, code))?);
            }
            w.record(out, &fields).map_err(|e| write_error(label, e))?;
        }
        Ok(self.len() as u64)
    }

    fn conflict_kind(&self, _doc: &Json) -> Result<Option<String>> { Ok(None) }
    fn line_of(&self, _row: u64) -> Option<u64> { None }
}

/// csv_rules of the rules file, checked against what this reader does.
struct CsvRules { strip_bom: bool, skip_empty_lines: bool }

impl CsvRules {
    fn from_doc(doc: &Json) -> Result<CsvRules> {
        let r = doc.get("csv_rules").ok_or_else(|| rules_err("no csv_rules"))?;
        let want = |k: &str, v: &str| -> Result<()> {
            if jstr(r, k) == Some(v) { Ok(()) } else { Err(rules_err(format!("csv_rules {k} must be {v:?} for this reader"))) }
        };
        want("encoding", "utf-8")?;
        want("unquoted_empty", "null")?;
        want("quoted_empty", "empty_string")?;
        let flag = |k: &str| matches!(r.get(k), Some(Json::Bool(true)));
        Ok(CsvRules { strip_bom: flag("strip_bom"), skip_empty_lines: flag("skip_empty_lines") })
    }
}

/// The CSV reader of load_csv (csv_rules): a field that starts with the
/// quote is quoted, `""` inside it is one quote, and it may hold the
/// delimiter and record ends. A record ends at CR LF, LF or CR. A field is
/// `None` for an unquoted empty field and `""` for a quoted one.
struct CsvReader { path: PathBuf, delimiter: char, quote: Option<char>, rules: CsvRules }

#[derive(PartialEq)]
enum CsvState { Start, Unquoted, Quoted, AfterQuote }

type Record = (u64, Vec<Option<String>>);

impl CsvReader {
    fn first(&self) -> Result<Option<Record>> {
        let mut first = None;
        self.each(&mut |line, fields| { first = Some((line, fields)); Ok(false) })?;
        Ok(first)
    }

    /// Call `f(line, fields)` for each record; `f` returns false to stop.
    fn each(&self, f: &mut dyn FnMut(u64, Vec<Option<String>>) -> Result<bool>) -> Result<()> {
        let label = "load_csv";
        let path = &self.path;
        let file = std::fs::File::open(path).map_err(|e| fail(E_IO, format!("{label}: cannot open {path:?}: {e}")))?;
        let mut rd = std::io::BufReader::new(file);
        let (mut fields, mut buf, mut state, mut was_quoted) = (Vec::new(), String::new(), CsvState::Start, false);
        let (mut line_no, mut rec_line) = (1u64, 1u64);
        let mut chunk = Vec::new();
        let mut first_chunk = true;
        let mut pending_cr = false;
        loop {
            chunk.clear();
            // A chunk ends at LF; a UTF-8 sequence never holds the byte 0x0A,
            // so each chunk decodes on its own.
            let n = rd.read_until(b'\n', &mut chunk).map_err(|e| fail(E_IO, format!("{label}: cannot read {path:?}: {e}")))?;
            if n == 0 { break; }
            let text = std::str::from_utf8(&chunk).map_err(|e| fail(E_UTF8, format!(
                "{label}: line {line_no} of {path:?} is not utf-8: {e}")))?;
            let mut chars = text.chars().peekable();
            if first_chunk {
                first_chunk = false;
                if self.rules.strip_bom && chars.peek() == Some(&'\u{feff}') { chars.next(); }
            }
            while let Some(ch) = chars.next() {
                // A CR LF is one record end: the LF after a CR that ended a
                // record is skipped.
                if pending_cr {
                    pending_cr = false;
                    if ch == '\n' { continue; }
                }
                let is_end = ch == '\r' || ch == '\n';
                let next_line = |line_no: &mut u64, chars: &mut std::iter::Peekable<std::str::Chars>| {
                    if ch == '\n' || (ch == '\r' && chars.peek() != Some(&'\n')) { *line_no += 1; }
                };
                if state == CsvState::Quoted {
                    if Some(ch) == self.quote { state = CsvState::AfterQuote; } else { buf.push(ch); }
                    if is_end { next_line(&mut line_no, &mut chars); }
                    continue;
                }
                if state == CsvState::AfterQuote && Some(ch) == self.quote {
                    buf.push(ch);   // "" inside a quoted field
                    state = CsvState::Quoted;
                    continue;
                }
                if ch == self.delimiter || is_end {
                    let at_start = state == CsvState::Start && fields.is_empty() && buf.is_empty() && !was_quoted;
                    if is_end && at_start && self.rules.skip_empty_lines {
                        // An empty line is skipped.
                        next_line(&mut line_no, &mut chars);
                        if ch == '\r' { pending_cr = true; }
                        rec_line = line_no;
                        continue;
                    }
                    let value = std::mem::take(&mut buf);
                    fields.push(if value.is_empty() && !was_quoted { None } else { Some(value) });
                    was_quoted = false;
                    state = CsvState::Start;
                    if is_end {
                        next_line(&mut line_no, &mut chars);
                        if ch == '\r' { pending_cr = true; }
                        let more = f(rec_line, std::mem::take(&mut fields))?;
                        rec_line = line_no;
                        if !more { return Ok(()); }
                    }
                    continue;
                }
                if state == CsvState::AfterQuote {
                    return Err(fail(E_CSV, format!("{label}: line {line_no}: the character U+{:04X} follows a closing quote", ch as u32)));
                }
                if state == CsvState::Start && Some(ch) == self.quote {
                    state = CsvState::Quoted;
                    was_quoted = true;
                    continue;
                }
                state = CsvState::Unquoted;
                buf.push(ch);
            }
        }
        if state == CsvState::Quoted {
            return Err(fail(E_CSV, format!("{label}: the quoted field that starts on line {rec_line} has no closing quote")));
        }
        if !buf.is_empty() || !fields.is_empty() || was_quoted {
            fields.push(if buf.is_empty() && !was_quoted { None } else { Some(buf) });
            f(rec_line, fields)?;
        }
        Ok(())
    }
}

/// text_rules, compiled: (pattern, kind) in rule order.
struct TextRules(Vec<(Regex, Kind)>);

impl TextRules {
    fn new(doc: &Json, version: &[u32]) -> Result<TextRules> {
        let mut out = Vec::new();
        for r in active(jarr(doc, "text_rules"), version)? {
            let k = jstr(r, "kind").unwrap_or("");
            let kind = Kind::from_name(k).filter(|k| *k != Kind::Bytes)
                .ok_or_else(|| rules_err(format!("text_rules: the kind {k:?} cannot come from CSV text")))?;
            let p = jstr(r, "pattern").ok_or_else(|| rules_err("a text_rules row has no pattern"))?;
            out.push((Regex::new(p, false).map_err(|e| rules_err(format!("text_rules: {e}")))?, kind));
        }
        Ok(TextRules(out))
    }
    /// The first rule whose pattern matches the WHOLE value and whose kind
    /// converts the value.
    fn kind(&self, text: &str) -> Result<Kind> {
        self.0.iter().find(|(re, k)| re.full_match(text) && text_converts(*k, text)).map(|(_, k)| *k)
            .ok_or_else(|| rules_err(format!("text_rules: no rule reads a value of {} characters", text.chars().count())))
    }
}

struct CsvSource { reader: CsvReader, header: bool, line_of: Vec<u64>, text_rules: Option<TextRules> }

impl CsvSource {
    fn records(&self, f: &mut dyn FnMut(u64, Vec<Option<String>>) -> Result<()>) -> Result<()> {
        let mut skip = self.header;
        self.reader.each(&mut |line, fields| {
            if std::mem::take(&mut skip) { return Ok(true); }
            f(line, fields)?;
            Ok(true)
        })
    }
}

fn checked_width(line: u64, fields: &[Option<String>], cols: &[Col]) -> Result<()> {
    if fields.len() != cols.len() {
        return Err(fail(E_CSV, format!("load_csv: line {line} has {} fields, and {} columns are loaded",
                                        fields.len(), cols.len())));
    }
    Ok(())
}

impl Source for CsvSource {
    fn pass1(&mut self, doc: &Json, version: &[u32], cols: &mut [Col]) -> Result<u64> {
        if self.text_rules.is_none() { self.text_rules = Some(TextRules::new(doc, version)?); }
        let rules = self.text_rules.as_ref().expect("set above");
        let mut n = 0;
        self.records(&mut |line, fields| {
            checked_width(line, &fields, cols)?;
            n += 1;
            for (c, t) in cols.iter_mut().zip(fields) {
                if let Some(t) = t { c.observe_csv(rules.kind(&t)?, &t); }
            }
            Ok(())
        })?;
        Ok(n)
    }

    fn pass2(&mut self, cols: &[Col], w: &Writer, out: &mut dyn Write) -> Result<u64> {
        let mut n = 0u64;
        let mut lines = Vec::new();
        self.records(&mut |line, fields| {
            checked_width(line, &fields, cols)?;
            let mut row = Vec::with_capacity(cols.len());
            for (c, t) in cols.iter().zip(fields) {
                row.push(w.field(c, t.map(Field::Text)).map_err(|(why, code)| row_error(
                    "load_csv", &format!("row {} (line {line})", n + 1), &c.name, &why, code))?);
            }
            w.record(out, &row).map_err(|e| write_error("load_csv", e))?;
            lines.push(line);
            n += 1;
            Ok(())
        })?;
        self.line_of = lines;
        Ok(n)
    }

    fn conflict_kind(&self, doc: &Json) -> Result<Option<String>> {
        doc.get("csv_rules").and_then(|r| jstr(r, "conflict_kind")).map(|k| Some(k.to_string()))
            .ok_or_else(|| rules_err("csv_rules has no conflict_kind"))
    }
    fn line_of(&self, row: u64) -> Option<u64> {
        usize::try_from(row).ok().and_then(|r| r.checked_sub(1)).and_then(|i| self.line_of.get(i).copied())
    }
}

// ---------------------------------------------------------------- the result

/// The inserted count of the tag `INSERT <oid> <rows>`; `None` for any
/// other tag.
fn insert_count(tag: &str) -> Option<u64> {
    let p: Vec<&str> = tag.split(' ').collect();
    let digits = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
    match p.as_slice() {
        ["INSERT", oid, n] if digits(oid) && digits(n) => n.parse().ok(),
        _ => None,
    }
}

/// One line of the "Found bad records" list of an .nzlog file:
/// `  1: 6(16) [3, DATE] month greater than 12, "2024-13-45"[|]` gives
/// (row 6, column 3, type DATE, reason).
fn parse_bad_line(line: &str) -> Option<(u64, usize, String, String)> {
    let digits = |s: &str| -> usize { s.bytes().take_while(|b| b.is_ascii_digit()).count() };
    let s = line.trim_start();
    let n = digits(s);
    let s = s.get(n..)?.strip_prefix(':').filter(|_| n > 0)?;
    let t = s.trim_start();
    if t.len() == s.len() { return None; }
    let n = digits(t);
    let row: u64 = t.get(..n)?.parse().ok()?;
    let t = t.get(n..)?.strip_prefix('(')?;
    let n = digits(t);
    let t = t.get(n..)?.strip_prefix(')').filter(|_| n > 0)?;
    let u = t.trim_start();
    if u.len() == t.len() { return None; }
    let u = u.strip_prefix('[')?;
    let n = digits(u);
    let col: usize = u.get(..n)?.parse().ok()?;
    let u = u.get(n..)?.strip_prefix(',')?.trim_start();
    let close = u.find(']')?;
    Some((row, col, u[..close].trim().to_string(), u[close + 1..].trim().to_string()))
}

/// The bad rows that the server logged in the .nzlog files of the load.
/// The bad rows that the server logged in the work directory. A log that
/// cannot be read gives a WARNING with the I/O error: it is never the same
/// as "no bad row".
fn logged_bad_rows(label: &str, work: &Path, memory_logs: &[(String, Vec<u8>)], cols: &[Col], src: &dyn Source,
                   warns: &mut Vec<String>) -> Vec<BadRow> {
    let (bad, errors) = bad_rows(work, memory_logs, cols, src);
    warns.extend(errors.into_iter().map(|e| format!("{label}: cannot read the server log of the load: {e}")));
    bad
}

fn bad_rows(work: &Path, memory_logs: &[(String, Vec<u8>)], cols: &[Col], src: &dyn Source) -> (Vec<BadRow>, Vec<String>) {
    let mut out = Vec::new();
    let mut errors = Vec::new();
    let is_log = |n: &str| n.ends_with(".nzlog") || n.contains(".nzlog.");
    let mut logs: Vec<(String, std::borrow::Cow<'_, [u8]>)> = memory_logs.iter()
        .filter(|(n, _)| is_log(n)).map(|(n, b)| (n.clone(), std::borrow::Cow::Borrowed(b.as_slice()))).collect();
    match std::fs::read_dir(work) {
        Ok(dir) => {
            let mut names: Vec<PathBuf> = dir.filter_map(|e| match e {
                    Ok(e) => Some(e.path()),
                    Err(e) => { errors.push(format!("{work:?}: {e}")); None }
                })
                .filter(|p| p.file_name().and_then(|n| n.to_str()).is_some_and(is_log))
                .collect();
            names.sort();
            for p in names {
                match std::fs::read(&p) {
                    Ok(b) => logs.push((p.to_string_lossy().into_owned(), std::borrow::Cow::Owned(b))),
                    Err(e) => errors.push(format!("{p:?}: {e}")),
                }
            }
        }
        Err(e) => errors.push(format!("{work:?}: {e}")),
    }
    for (_, bytes) in &logs {
        for line in String::from_utf8_lossy(bytes).lines() {
            if let Some((row, colno, ty, reason)) = parse_bad_line(line) {
                let column = cols.get(colno.wrapping_sub(1)).map_or(colno.to_string(), |c| c.name.clone());
                out.push(BadRow { row, line: src.line_of(row), column, column_type: ty, reason });
            }
        }
    }
    (out, errors)
}

/// The bad rows for a WARNING line or an error message (LOG PRIVACY and
/// EXCEPTION PRIVACY, security review of jdbc #1117): the row, the line,
/// the column, its type and the error class. The server reason can quote
/// the field, so the full reason stays in `bad_rows` and in DEBUG.
fn describe(bad: &[BadRow]) -> String {
    describe_with(bad, |b| {
        let class = error_class(&b.reason);
        if class.is_empty() { String::new() } else { format!(": {class}") }
    })
}

/// The bad rows with the full server reason: for DEBUG only.
#[cfg_attr(not(feature = "log"), allow(dead_code))]
fn describe_full(bad: &[BadRow]) -> String {
    describe_with(bad, |b| format!(": {}", b.reason))
}

fn describe_with(bad: &[BadRow], reason: impl Fn(&BadRow) -> String) -> String {
    let mut s: Vec<String> = bad.iter().take(10).map(|b| format!(
        "row {}{} (column {}, {}){}", b.row, b.line.map_or(String::new(), |l| format!(" line {l}")),
        b.column, b.column_type, reason(b))).collect();
    if bad.len() > 10 { s.push(format!("and {} more", bad.len() - 10)); }
    s.join("; ")
}

/// The error class of an NPS bad-row reason: the text before the quoted
/// field content ('month greater than 12, "2024-13-45"' gives 'month
/// greater than 12').
fn error_class(reason: &str) -> &str {
    let end = reason.find(['"', '\'', '[']).unwrap_or(reason.len());
    reason[..end].trim_end_matches([' ', ',', ':'])
}

/// A character of a value for an error message: its code point and its
/// position, never the text of the value (EXCEPTION PRIVACY).
fn char_at(text: &str, c: char) -> String {
    let pos = text.chars().position(|x| x == c).map_or(0, |p| p + 1);
    format!("U+{:04X} at character {pos} of the value", c as u32)
}

/// The data file: new (never an existing file), mode 0600, no link follow.
fn create_private_file(path: &Path) -> std::io::Result<std::fs::File> {
    let mut o = std::fs::OpenOptions::new();
    o.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        o.mode(0o600).custom_flags(crate::extopen::flags::O_NOFOLLOW);
    }
    o.open(path)
}

/// Unit tests of the private parts (rules after PR #1118 and PR #1127).
#[cfg(test)]
#[path = "tests/load_internal_fu.rs"]
mod internal_fu;
