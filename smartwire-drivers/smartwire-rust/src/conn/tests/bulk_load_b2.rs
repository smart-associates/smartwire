//! (CATALOG-AND-LOAD.md section 7) Offline tests of the bulk load:
//! `load_rows`, `load_maps` and `load_csv`, ported from the Python tests
//! `bulk_load_test.py` and `load_review_1110_test.py`.
//!
//! They run the REAL connect, catalog, statement and external-table code
//! against a fake NPS on a local TCP port. The fake keeps tables, follows
//! BEGIN, COMMIT and ROLLBACK, answers the catalog queries, sends the 'l'
//! request of the INSERT, reads the file that the driver sends, checks each
//! value against its column type as NPS does, writes the .nzlog of the bad
//! rows ('e'), and answers MAXERRORS as NPS 7.2 and 11.2 do: a statement
//! error when the bad rows REACH the limit, and 0 means no limit.

use std::collections::BTreeMap;
use std::io::{Read, Write};
use std::net::TcpStream;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use crate::testsrv::{answer, failed, fake_nps, frame, rows, table, tag, FakeNps, Reply};
use crate::{Connection, Create, CsvFormat, Date, LoadOptions, Numeric, Time, Timestamp, Value};

type Key = (String, String);
type Raw = Option<Vec<u8>>;

#[derive(Default, Clone)]
struct Db {
    /// (schema, table) -> (relation type, [(column, FORMAT_TYPE)])
    tables: BTreeMap<Key, (String, Vec<(String, String)>)>,
    data: BTreeMap<Key, Vec<Vec<Raw>>>,
}

struct St {
    db: Db,
    snap: Option<Db>,
    in_tx: bool,
    aborted: bool,
    case: String,
    /// Ask for this file instead of the one that the SQL names.
    ask_path: Option<String>,
    honour_maxerrors: bool,
    /// False: answer the INSERT with a tag and no 'l' request.
    read_file: bool,
    /// Added to the count of the INSERT tag.
    extra_count: u64,
    /// Replaces the INSERT tag.
    tag_override: Option<String>,
    /// Write the .nzlog into this directory instead of LOGDIR.
    log_dir_override: Option<String>,
    log_name: String,
    /// After the log, answer with this server error (no 'x', no rows).
    error_after_log: Option<String>,
    /// Put an unreadable entry `zz.nzlog` (a directory) into LOGDIR.
    unreadable_log: bool,
    /// Ask for an unload to this file before the load file.
    unload_target: Option<String>,
    created: Vec<String>,
    inserts: Vec<String>,
    files: Vec<Vec<u8>>,
    /// The modes of the data file and of its directory, read during the load.
    modes: Vec<(u32, u32)>,
    /// Hold the answer of the INSERT until this counter shows a cancel
    /// request (a cancel or timeout in the middle of the INSERT).
    cancel_wait: Option<Arc<std::sync::atomic::AtomicUsize>>,
    /// Remove the work directory just before the log is sent.
    remove_dir_before_log: bool,
    /// Whether the work directory and the data file existed when the server
    /// began its answer (that is, during the drain after a cancel).
    dir_seen: Option<bool>,
    /// The fake removed the work directory (remove_dir_before_log).
    dir_removed: Option<bool>,
}

struct Nps { st: Arc<Mutex<St>>, srv: FakeNps }

impl Nps {
    fn new() -> Nps {
        let st = Arc::new(Mutex::new(St {
            db: Db::default(), snap: None, in_tx: false, aborted: false, case: "UPPERCASE".into(), ask_path: None,
            honour_maxerrors: true, read_file: true, extra_count: 0, tag_override: None, log_dir_override: None,
            error_after_log: None, unreadable_log: false, log_name: "T.ADMIN.DB1".into(), unload_target: None, created: Vec::new(), inserts: Vec::new(),
            files: Vec::new(), modes: Vec::new(), cancel_wait: None, remove_dir_before_log: false, dir_seen: None, dir_removed: None,
        }));
        let s2 = st.clone();
        let srv = fake_nps(move |q| handle(&s2, q));
        Nps { st, srv }
    }
    fn conn(&self) -> Connection { Connection::connect(&self.srv.opts()).expect("connect to the fake") }
    fn conn_in(&self, root: &Path) -> Connection {
        let mut o = self.srv.opts();
        o.local_data_dir = Some(root.to_string_lossy().into_owned());
        Connection::connect(&o).expect("connect to the fake")
    }
    fn st(&self) -> std::sync::MutexGuard<'_, St> { self.st.lock().unwrap() }
    fn add(&self, schema: &str, t: &str, defs: &[(&str, &str)], kind: &str) {
        let mut s = self.st();
        let key = (schema.to_string(), t.to_string());
        s.db.tables.insert(key.clone(), (kind.into(), defs.iter().map(|(a, b)| (a.to_string(), b.to_string())).collect()));
        s.db.data.insert(key, Vec::new());
    }
    fn has(&self, t: &str) -> bool { self.st().db.tables.contains_key(&("ADMIN".to_string(), t.to_string())) }
    fn data(&self, t: &str) -> Vec<Vec<Raw>> { self.st().db.data.get(&("ADMIN".to_string(), t.to_string())).cloned().unwrap_or_default() }
    /// The first word of each statement after the login, in upper case.
    fn words(&self) -> Vec<String> {
        self.srv.sent().iter().map(|q| q.split_whitespace().next().unwrap_or("").to_ascii_uppercase()).collect()
    }
    fn writes(&self) -> usize {
        self.words().iter().filter(|w| ["CREATE", "INSERT", "BEGIN", "DROP"].contains(&w.as_str())).count()
    }
}

/// A fresh private directory for one test.
fn tmpdir(tag: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("sw-b2-{tag}-{}-{:?}", std::process::id(), std::thread::current().id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    // The driver strips the \\?\ prefix of a Windows path (plain_path), so the
    // path of the test must be plain too, or a comparison with the SQL text
    // fails on Windows. On Unix this changes nothing.
    crate::conn::load::plain_path(std::fs::canonicalize(&d).unwrap())
}
fn entries(d: &Path) -> Vec<String> {
    let mut v: Vec<String> = std::fs::read_dir(d).unwrap().map(|e| e.unwrap().file_name().to_string_lossy().into_owned()).collect();
    v.sort();
    v
}

// ---------------------------------------------------------------- the fake

fn lit_after(q: &str, marker: &str) -> Option<String> {
    let rest = &q[q.find(marker)? + marker.len()..];
    let rest = rest.strip_prefix('\'')?;
    let mut out = String::new();
    let mut it = rest.chars().peekable();
    while let Some(c) = it.next() {
        if c == '\'' {
            if it.peek() == Some(&'\'') { it.next(); out.push('\''); continue; }
            return Some(out);
        }
        out.push(c);
    }
    None
}
/// A quoted identifier at the start of `s`: (name, rest).
fn ident(s: &str) -> Option<(String, &str)> {
    let rest = s.strip_prefix('"')?;
    let mut out = String::new();
    let b: Vec<(usize, char)> = rest.char_indices().collect();
    let mut i = 0;
    while i < b.len() {
        if b[i].1 == '"' {
            if b.get(i + 1).map(|x| x.1) == Some('"') { out.push('"'); i += 2; continue; }
            return Some((out, &rest[b[i].0 + 1..]));
        }
        out.push(b[i].1);
        i += 1;
    }
    None
}
/// '"A" BIGINT, "B" NUMERIC(3,1)' -> [(A, BIGINT), (B, NUMERIC(3,1))].
fn defs(mut s: &str) -> Vec<(String, String)> {
    let mut out = Vec::new();
    while let Some((n, rest)) = ident(s.trim_start()) {
        let rest = rest.trim_start();
        let (mut depth, mut end) = (0, rest.len());
        for (i, c) in rest.char_indices() {
            match c { '(' => depth += 1, ')' => depth -= 1, ',' if depth == 0 => { end = i; break; } _ => {} }
        }
        out.push((n, rest[..end].trim().to_string()));
        s = rest.get(end + 1..).unwrap_or("");
    }
    out
}
fn qualified(s: &str) -> Option<(Key, &str)> {
    let (a, r) = ident(s)?;
    let (b, r) = ident(r.strip_prefix('.')?)?;
    Some(((a, b), r))
}

fn fail(s: &mut St, msg: &str) -> Reply {
    if s.in_tx { s.aborted = true; }
    Reply::Now(failed(&format!("ERROR:  {msg}")))
}

const COLUMNS: [&str; 12] = ["DATABASE", "SCHEMA", "RELATION", "RELATION_TYPE", "ATTNUM", "ATTNAME", "FORMAT_TYPE",
                             "ATTNOTNULL", "COLDEFAULT", "DESCRIPTION", "ATTTYPID", "ATTCOLLENG"];

fn handle(st: &Arc<Mutex<St>>, q: &str) -> Reply {
    let mut s = st.lock().unwrap();
    let low = q.to_ascii_lowercase();
    match low.split_whitespace().next().unwrap_or("") {
        "begin" => { s.snap = Some(s.db.clone()); s.in_tx = true; s.aborted = false; return Reply::Now(answer(&["BEGIN"])); }
        "commit" => {
            let ab = s.aborted;
            if let (true, Some(d)) = (ab, s.snap.take()) { s.db = d; }
            s.snap = None; s.in_tx = false; s.aborted = false;
            return Reply::Now(answer(&[if ab { "ROLLBACK" } else { "COMMIT" }]));
        }
        "rollback" => {
            if let Some(d) = s.snap.take() { s.db = d; }
            s.in_tx = false; s.aborted = false;
            return Reply::Now(answer(&["ROLLBACK"]));
        }
        _ => {}
    }
    if s.in_tx && s.aborted { return Reply::Now(failed("ERROR:  current transaction is aborted")); }
    if low == "select version() as version" { return Reply::Now(rows(&["Release 11.2.1.10 [Build 300]"])); }
    if low == "select identifier_case" { let c = s.case.clone(); return Reply::Now(rows(&[&c])); }
    if low == "select current_schema" { return Reply::Now(rows(&["ADMIN"])); }
    if low.starts_with("select database, schema, name as relation") {
        let key = (lit_after(q, "schema = ").unwrap(), lit_after(q, "name = ").unwrap());
        let rs: Vec<Vec<Option<String>>> = match s.db.tables.get(&key) {
            None => Vec::new(),
            Some((kind, cols)) => cols.iter().enumerate().map(|(k, (n, t))| {
                ["DB1", &key.0, &key.1, kind, &(k + 1).to_string(), n, t, "f"].iter().map(|v| Some(v.to_string()))
                    .chain([None, None, Some("0".into()), Some("0".into())]).collect()
            }).collect(),
        };
        return Reply::Now(table(&COLUMNS, &rs));
    }
    if let Some(r) = q.strip_prefix("CREATE TABLE ") {
        let (key, r) = qualified(r).unwrap();
        let body = r.strip_prefix(" (").and_then(|r| r.strip_suffix(") DISTRIBUTE ON RANDOM")).unwrap();
        if s.db.tables.contains_key(&key) { return fail(&mut s, &format!("table {} exists", key.1)); }
        s.created.push(q.to_string());
        s.db.tables.insert(key.clone(), ("TABLE".into(), defs(body)));
        s.db.data.insert(key, Vec::new());
        return Reply::Now(answer(&["CREATE TABLE"]));
    }
    if let Some(r) = q.strip_prefix("DROP TABLE ") {
        let (key, _) = qualified(r).unwrap();
        s.db.tables.remove(&key);
        s.db.data.remove(&key);
        return Reply::Now(answer(&["DROP TABLE"]));
    }
    if let Some(r) = q.strip_prefix("INSERT INTO ") {
        s.inserts.push(q.to_string());
        let (key, r) = qualified(r).unwrap();
        let path = lit_after(r, "SELECT * FROM EXTERNAL ").unwrap();
        let ext = &r[r.find("' (").unwrap() + 3..];
        let (ext_defs, opts) = ext.split_once(") USING (").unwrap();
        let ext_defs = defs(ext_defs);
        assert!(opts.contains("REMOTESOURCE 'odbc'"), "{opts}");
        let maxerr: usize = opts.split("MAXERRORS ").nth(1).unwrap().split_whitespace().next().unwrap().parse().unwrap();
        let logdir = lit_after(opts, "LOGDIR ").unwrap();
        if !s.read_file { return Reply::Now(answer(&["INSERT 0 1"])); }
        let asked = s.ask_path.clone().unwrap_or(path);
        let unload = s.unload_target.clone();
        let st2 = st.clone();
        return Reply::Script(Box::new(move |sock| exchange(&st2, sock, key, ext_defs, maxerr, logdir, asked, unload)));
    }
    fail(&mut s, &format!("the fake does not know {q:?}"))
}

#[allow(clippy::too_many_arguments)]
fn exchange(st: &Arc<Mutex<St>>, sock: &mut TcpStream, key: Key, ext_defs: Vec<(String, String)>, maxerr: usize,
            logdir: String, asked: String, unload: Option<String>) -> bool {
    let i32b = |n: i32| n.to_be_bytes().to_vec();
    let Ok(mut reader) = sock.try_clone() else { return false; };
    let mut rd = |n: usize| -> Option<Vec<u8>> { let mut b = vec![0u8; n]; reader.read_exact(&mut b).ok()?; Some(b) };
    if let Some(target) = unload {
        let mut m = vec![b'u', 0, 0, 0, 0];
        m.extend([0u8; 26]);
        m.extend(i32b(target.len() as i32));
        m.extend(target.as_bytes());
        if sock.write_all(&m).is_err() { return false; }
        if rd(4).is_none() { return false; }
        let mut u = vec![b'U', 0, 0, 0, 0, 0, 0, 0, 0];
        u.extend(i32b(1)); u.extend(i32b(4)); u.extend(b"EVIL"); u.extend(i32b(3));
        if sock.write_all(&u).is_err() { return false; }
    }
    // The 'l' request: marker, pad, the name, host version, then the
    // format and the block size after the client version.
    let mut m = vec![b'l', 0, 0, 0, 0, 0, 0, 0, 0];
    m.extend(asked.as_bytes());
    m.push(0);
    m.extend(i32b(1));
    if sock.write_all(&m).is_err() { return false; }
    if rd(4).is_none() { return false; }       // the client version
    // The modes of the helper's own file and directory, during the load.
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let p = Path::new(&asked);
        if let (Ok(f), Ok(d)) = (std::fs::metadata(p), std::fs::metadata(p.parent().unwrap_or(p))) {
            st.lock().unwrap().modes.push((f.permissions().mode() & 0o777, d.permissions().mode() & 0o777));
        }
    }
    let mut fb = i32b(0);
    fb.extend(i32b(65536));
    if sock.write_all(&fb).is_err() { return false; }
    let mut data = Vec::new();
    loop {
        let Some(h) = rd(4) else { return false; };
        match i32::from_be_bytes(h.try_into().unwrap()) {
            1 => {
                let Some(n) = rd(4) else { return false; };
                let Some(b) = rd(i32::from_be_bytes(n.try_into().unwrap()) as usize) else { return false; };
                data.extend(b);
            }
            3 => break,
            2 => {
                if rd(8).is_none() { return false; }   // the rest of the 12-byte frame
                let mut s = st.lock().unwrap();
                if s.in_tx { s.aborted = true; }
                return sock.write_all(&failed("ERROR:  Transaction rolled back by client")).is_ok();
            }
            other => panic!("unknown frame {other}"),
        }
    }
    // A cancel in the middle of the INSERT: the answer waits for it.
    let hold = st.lock().unwrap().cancel_wait.clone();
    if let Some(c) = hold {
        let t0 = std::time::Instant::now();
        while c.load(std::sync::atomic::Ordering::SeqCst) == 0 && t0.elapsed() < std::time::Duration::from_secs(10) {
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
    }
    let mut s = st.lock().unwrap();
    s.dir_seen = Some(Path::new(&logdir).is_dir() && Path::new(&asked).exists());
    if s.remove_dir_before_log { s.dir_removed = Some(std::fs::remove_dir_all(&logdir).is_ok()); }
    s.files.push(data.clone());
    let (mut good, mut bad) = (Vec::new(), Vec::new());
    for (k, rec) in parse_file(&data).into_iter().enumerate() {
        assert_eq!(rec.len(), ext_defs.len(), "{rec:?}");
        match rec.iter().zip(&ext_defs).enumerate().find_map(|(c, (raw, (_, t)))| check_value(t, raw.as_deref()).err()
                .map(|w| (c, t, w, String::from_utf8_lossy(raw.as_deref().unwrap_or_default()).into_owned()))) {
            // NPS quotes the field content in the reason, as the fake does.
            Some((c, t, why, field)) => bad.push((k + 1, c + 1, t.clone(), format!("{why}, \"{field}\"[|]"))),
            None => good.push(rec),
        }
    }
    let mut out = Vec::new();
    // The real server answers a load whose bad rows reach MAXERRORS with
    // 'x' (parser abort), the log exchange 'e', then 'E' and 'Z'.
    let abort = !bad.is_empty() && s.honour_maxerrors && maxerr > 0 && bad.len() >= maxerr
        && s.error_after_log.is_none();
    if s.unreadable_log { let _ = std::fs::create_dir(Path::new(&logdir).join("zz.nzlog")); }
    if abort { out.extend([b'x', 0, 0, 0, 0, 0, 0, 0, 0]); }
    if !bad.is_empty() {
        let mut log = String::from("Found bad records\n\nbad #: input row #(byte offset)\n----\n");
        for (n, (k, c, t, why)) in bad.iter().enumerate() {
            log += &format!("{}: {k}(1) [{c}, {t}] {why}\n", n + 1);
        }
        let mut d = s.log_dir_override.clone().unwrap_or(logdir).into_bytes();
        d.push(0);
        out.extend([b'e', 0, 0, 0, 0]);
        out.extend(i32b(d.len() as i32));
        out.extend(d);
        out.extend(s.log_name.as_bytes());
        out.push(0);
        out.extend(i32b(1));
        out.extend(i32b(log.len() as i32));
        out.extend(log.as_bytes());
        out.extend(i32b(0));
    }
    if let Some(text) = s.error_after_log.clone() {
        if s.in_tx { s.aborted = true; }
        out.extend(failed(&text));
    } else if abort {
        if s.in_tx { s.aborted = true; }
        out.extend(failed("ERROR:  External Table : count of bad input rows reached maxerrors limit"));
    } else {
        let n = good.len() as u64 + s.extra_count;
        s.db.data.get_mut(&key).unwrap().extend(good);
        let t = s.tag_override.clone().unwrap_or(format!("INSERT 0 {n}"));
        out.extend(tag(&t));
        out.extend(frame(b'Z', &[]));
    }
    sock.write_all(&out).is_ok()
}

/// The records of the load file, read with the escape rules of NPS: '\'
/// escapes the next byte; an unescaped '|' ends a field; an unescaped LF
/// ends a record; the unescaped field \N is NULL.
fn parse_file(data: &[u8]) -> Vec<Vec<Raw>> {
    let (mut recs, mut fields, mut buf, mut raw) = (Vec::new(), Vec::new(), Vec::new(), Vec::new());
    let mut i = 0;
    while i < data.len() {
        let b = data[i];
        if b == b'\\' && i + 1 < data.len() {
            buf.push(data[i + 1]);
            raw.extend_from_slice(&data[i..i + 2]);
            i += 2;
            continue;
        }
        i += 1;
        if b == b'|' || b == b'\n' {
            fields.push(if raw == b"\\N" { None } else { Some(std::mem::take(&mut buf)) });
            buf.clear();
            raw.clear();
            if b == b'\n' { recs.push(std::mem::take(&mut fields)); }
            continue;
        }
        buf.push(b);
        raw.push(b);
    }
    assert!(fields.is_empty() && buf.is_empty(), "the file does not end with a record end");
    recs
}

/// Ok or the reason, as the NPS external-table reader checks a value.
fn check_value(t: &str, raw: Option<&[u8]>) -> Result<(), String> {
    let Some(raw) = raw else { return Ok(()); };
    let t = t.to_uppercase();
    let text = || std::str::from_utf8(raw).map_err(|_| "bad value".to_string());
    let width = t.rsplit_once('(').and_then(|(_, n)| n.strip_suffix(')')).and_then(|n| n.parse::<usize>().ok());
    if t == "BIGINT" || t == "INTEGER" {
        let v = text()?;
        if v.trim_start_matches('-').is_empty() || !v.trim_start_matches('-').bytes().all(|b| b.is_ascii_digit()) {
            return Err("bad integer".into());
        }
        if t == "INTEGER" && v.parse::<i32>().is_err() { return Err("bad integer".into()); }
        return Ok(());
    }
    if let Some(ps) = t.strip_prefix("NUMERIC(").and_then(|r| r.strip_suffix(')')) {
        let scale: usize = ps.split(',').nth(1).unwrap().trim().parse().unwrap();
        let v = text()?;
        let (w, f) = v.trim_start_matches('-').split_once('.').unwrap_or((v.trim_start_matches('-'), ""));
        if w.is_empty() || !w.bytes().chain(f.bytes()).all(|b| b.is_ascii_digit()) || f.len() > scale {
            return Err("bad numeric".into());
        }
        return Ok(());
    }
    if t == "DOUBLE PRECISION" || t == "REAL" {
        return match text()?.parse::<f64>() { Ok(v) if !v.is_nan() => Ok(()), _ => Err("bad float".into()) };
    }
    if t == "BOOLEAN" { return if raw == b"1" || raw == b"0" { Ok(()) } else { Err("bad boolean".into()) }; }
    let chars = if t.starts_with("VARCHAR") || t.starts_with("CHARACTER VARYING") || t.starts_with("CHAR") {
        crate::latin9::decode(raw).chars().count()
    } else if t.starts_with("NVARCHAR") || t.starts_with("NATIONAL") || ["JSON", "JSONB", "JSONPATH"].contains(&t.as_str()) {
        text()?.chars().count()
    } else if t.starts_with("VARBINARY") || t.starts_with("BINARY") {
        if raw.contains(&0) { return Err("bad value".into()); }
        raw.len()
    } else {
        if !raw.is_ascii() { return Err("bad value".into()); }
        raw.len()
    };
    if width.is_some_and(|w| chars > w) { return Err("value too long".into()); }
    Ok(())
}

fn utf8(r: &Raw) -> Option<String> { r.as_ref().map(|b| String::from_utf8(b.clone()).unwrap()) }
fn l9(r: &Raw) -> Option<String> { r.as_ref().map(|b| crate::latin9::decode(b)) }
fn t(s: &str) -> Value { Value::Text(s.into()) }
fn num(s: &str) -> Value { Value::Numeric(s.parse::<Numeric>().unwrap()) }
fn opts() -> LoadOptions { LoadOptions::new() }

// ---------------------------------------------------------------- load_rows

/// A new table from every kind, in one transaction of the helper:
/// BEGIN, CREATE, INSERT, COMMIT. The types come from type_rules.
#[test]
fn new_table_every_kind() {
    let n = Nps::new();
    let mut c = n.conn();
    let d = |y, m, dd| Date::new(y, m, dd).unwrap();
    let rows = vec![
        vec![Value::Int(1), Value::Float(1.5), num("12.345"), Value::Bool(true), Value::Date(d(2024, 1, 2)),
             Value::Timestamp(Timestamp::new(d(2024, 1, 2), Time::new(3, 4, 5, 6).unwrap())),
             Value::Time(Time::new(3, 4, 5, 0).unwrap()), t("a|b\\N\n"), Value::Bytes(b"\x01|\\\n\xff".to_vec())],
        vec![Value::Int(-9_000_000_000), Value::Float(1e-7), num("-0.5"), Value::Bool(false), Value::Date(d(1, 1, 1)),
             Value::Timestamp(Timestamp::new(d(1999, 12, 31), Time::new(23, 59, 59, 0).unwrap())),
             Value::Time(Time::new(0, 0, 0, 0).unwrap()), t("€你"), Value::Bytes(Vec::new())],
        vec![Value::Null; 9],
    ];
    let res = c.load_rows("ICX_NEW", &rows, &opts().columns(["I", "F", "D", "B", "DT", "TS", "TM", "T", "BY"])).unwrap();
    assert_eq!((res.sent, res.inserted, res.rejected, res.created), (3, 3, 0, true), "{res:?}");
    assert_eq!(res.table, "\"ADMIN\".\"ICX_NEW\"");
    assert_eq!(n.st().created, vec!["CREATE TABLE \"ADMIN\".\"ICX_NEW\" (\"I\" BIGINT, \"F\" DOUBLE PRECISION, \
        \"D\" NUMERIC(5,3), \"B\" BOOLEAN, \"DT\" DATE, \"TS\" TIMESTAMP, \"TM\" TIME, \"T\" NVARCHAR(6), \
        \"BY\" VARBINARY(5)) DISTRIBUTE ON RANDOM".to_string()]);
    let got = n.data("ICX_NEW");
    let texts: Vec<Option<String>> = got[0][..8].iter().map(utf8).collect();
    assert_eq!(texts, ["1", "1.5", "12.345", "1", "2024-01-02", "2024-01-02 03:04:05.000006", "03:04:05", "a|b\\N\n"]
        .iter().map(|s| Some(s.to_string())).collect::<Vec<_>>());
    assert_eq!(got[0][8].as_deref(), Some(&b"\x01|\\\n\xff"[..]));
    assert_eq!((utf8(&got[1][0]), utf8(&got[1][1]), utf8(&got[1][4]), utf8(&got[1][7])),
               (Some("-9000000000".into()), Some("1e-07".into()), Some("0001-01-01".into()), Some("€你".into())));
    assert_eq!(got[1][8].as_deref(), Some(&b""[..]));
    assert!(got[2].iter().all(Option::is_none));
    let w = n.words();
    assert_eq!(w[w.len() - 4..], ["BEGIN", "CREATE", "INSERT", "COMMIT"], "{:?}", n.srv.sent());
    assert!(n.st().inserts[0].contains("MAXERRORS 1 "), "{}", n.st().inserts[0]);
    assert!(!c.in_transaction());
    // The private directory (0700) and file (0600) existed during the load
    // and are gone after it.
    #[cfg(unix)]
    assert_eq!(n.st().modes, vec![(0o600, 0o700)]);
    let file = PathBuf::from(lit_after(&n.st().inserts[0], "SELECT * FROM EXTERNAL ").unwrap());
    assert!(file.is_absolute() && file.ends_with("rows.txt"), "{file:?}");
    assert!(!file.parent().unwrap().exists(), "the temporary directory {file:?} is left");
}

/// An existing table: VARCHAR as LATIN9 bytes and NVARCHAR as UTF-8 in one
/// file, and every special text loads back exactly.
#[test]
fn existing_table_latin9_and_utf8() {
    let n = Nps::new();
    n.add("ADMIN", "ICX_TXT", &[("ID", "INTEGER"), ("V", "CHARACTER VARYING(20)"), ("NV", "NATIONAL CHARACTER VARYING(20)")], "TABLE");
    let texts: [Option<&str>; 12] = [None, Some(""), Some("\\"), Some("|"), Some("\r"), Some("\n"), Some("\\N"), Some("NULL"),
                                     Some(" a "), Some("x\r\ny"), Some("€Š"), Some("a\\|b")];
    let v = |s: Option<&str>| s.map_or(Value::Null, t);
    let rows: Vec<Vec<Value>> = texts.iter().enumerate().map(|(k, s)| vec![Value::Int(k as i64), v(*s), v(*s)]).collect();
    let mut c = n.conn();
    let res = c.load_rows("ICX_TXT", &rows, &opts()).unwrap();
    assert_eq!((res.inserted, res.created), (12, false));
    assert!(n.st().created.is_empty());
    let got = n.data("ICX_TXT");
    for (k, s) in texts.iter().enumerate() {
        assert_eq!(l9(&got[k][1]).as_deref(), *s, "VARCHAR row {k}");
        assert_eq!(utf8(&got[k][2]).as_deref(), *s, "NVARCHAR row {k}");
    }
    let file = n.st().files[0].clone();
    assert!(file.windows(9).any(|w| w == b"|\xa4\xa6|\xe2\x82\xac\xc5\xa0"), "the euro sign: LATIN9 0xA4 and UTF-8");
}

/// LATIN9, NUL and the REAL infinity refusals name the row and the column,
/// and nothing is sent: no INSERT, no row.
#[test]
fn client_refusals_name_row_and_column() {
    let n = Nps::new();
    n.add("ADMIN", "ICX_TXT", &[("ID", "INTEGER"), ("V", "VARCHAR(20)")], "TABLE");
    n.add("ADMIN", "ICX_R", &[("R", "REAL"), ("N", "NVARCHAR(5)")], "TABLE");
    let mut c = n.conn();
    let e = c.load_rows("ICX_TXT", &[vec![Value::Int(1), t("ok")], vec![Value::Int(2), t("你")]], &opts()).unwrap_err();
    assert!(e.message().contains("row 2") && e.message().contains("column V") && e.message().contains("LATIN9"), "{e}");
    assert_eq!(e.sqlstate(), Some("22P05"));
    let e = c.load_rows("ICX_R", &[vec![Value::Float(f64::INFINITY), t("x")]], &opts()).unwrap_err();
    assert!(e.message().contains("row 1") && e.message().contains("column R") && e.message().contains("0.0"), "{e}");
    let e = c.load_rows("ICX_R", &[vec![Value::Float(1.0), t("a\0b")]], &opts()).unwrap_err();
    assert!(e.message().contains("column N") && e.message().contains("U+0000"), "{e}");
    let e = c.load_rows("ICX_R", &[vec![Value::Float(1.0), Value::Bytes(vec![1])]], &opts()).unwrap_err();
    assert!(e.message().contains("bytes cannot load"), "{e}");
    assert!(n.st().inserts.is_empty() && n.data("ICX_TXT").is_empty());
}

/// max_errors 0 (MAXERRORS 1): one bad row fails the load, nothing is
/// inserted, and a new table does not stay (own transaction rolled back).
#[test]
fn max_errors_zero_fails_and_leaves_no_table() {
    let n = Nps::new();
    n.add("ADMIN", "ICX_E", &[("I", "INTEGER"), ("T", "VARCHAR(1)")], "TABLE");
    let mut c = n.conn();
    let bad = [vec![Value::Int(1), t("a")], vec![Value::Int(2), t("toolong")], vec![Value::Int(3), t("c")]];
    let e = c.load_rows("ICX_E", &bad, &opts()).unwrap_err();
    assert_eq!(e.bad_rows().len(), 1, "{e}");
    assert_eq!((e.bad_rows()[0].row, e.bad_rows()[0].column.as_str()), (2, "T"));
    assert!(e.message().contains("row 2") && e.message().contains("nothing is loaded"), "{e}");
    assert!(n.st().inserts[0].contains("MAXERRORS 1 "), "{}", n.st().inserts[0]);
    assert!(n.data("ICX_E").is_empty());
    let e = c.load_rows("ICX_NEW2", &[vec![Value::Int(1), num("1.5")], vec![Value::Int(2), num("1.25")]],
                        &opts().columns([("I", "INTEGER"), ("D", "NUMERIC(5,1)")])).unwrap_err();
    assert!(!e.bad_rows().is_empty(), "{e}");
    assert!(!n.has("ICX_NEW2"));
    let w = n.words();
    assert_eq!(w[w.len() - 4..], ["BEGIN", "CREATE", "INSERT", "ROLLBACK"]);
    assert!(!c.in_transaction());
    let good = [vec![Value::Int(1), t("a")], vec![Value::Int(2), t("b")]];
    assert_eq!(c.load_rows("ICX_E", &good, &opts()).unwrap().inserted, 2);
}

/// max_errors 1 (MAXERRORS 2): one bad row is left out, counted and named.
#[test]
fn max_errors_counts_rejected() {
    let n = Nps::new();
    n.add("ADMIN", "ICX_E", &[("I", "INTEGER"), ("T", "VARCHAR(1)")], "TABLE");
    let mut c = n.conn();
    let rows = [vec![Value::Int(1), t("a")], vec![Value::Int(2), t("toolong")], vec![Value::Int(3), t("c")]];
    let res = c.load_rows("ICX_E", &rows, &opts().max_errors(1)).unwrap();
    assert_eq!((res.sent, res.inserted, res.rejected), (3, 2, 1));
    assert_eq!(res.bad_rows.iter().map(|b| (b.row, b.column.as_str())).collect::<Vec<_>>(), [(2, "T")]);
    assert!(n.st().inserts[0].contains("MAXERRORS 2 "));
    assert_eq!(n.data("ICX_E").len(), 2);
    assert!(c.notices().iter().any(|x| x.contains("1 rows rejected")), "{:?}", c.notices());
}

/// The client check behind MAXERRORS: inserted < sent with max_errors 0 is
/// a failure, also when the server ignores MAXERRORS.
#[test]
fn server_that_ignores_maxerrors_is_caught() {
    let n = Nps::new();
    n.st().honour_maxerrors = false;
    n.add("ADMIN", "ICX_E", &[("I", "INTEGER"), ("T", "VARCHAR(1)")], "TABLE");
    let mut c = n.conn();
    let e = c.load_rows("ICX_E", &[vec![Value::Int(1), t("a")], vec![Value::Int(2), t("toolong")]], &opts()).unwrap_err();
    assert!(e.message().contains("inserted 1 of 2"), "{e}");
    assert_eq!(e.bad_rows().len(), 1);
    assert!(n.data("ICX_E").is_empty());
    assert_eq!(n.words().last().unwrap(), "ROLLBACK");
}

/// In the caller's transaction the helper never commits; the caller's
/// rollback removes the table.
#[test]
fn caller_transaction_never_commits() {
    let n = Nps::new();
    let mut c = n.conn();
    c.begin().unwrap();
    let res = c.load_rows("ICX_TX", &[vec![Value::Int(1)], vec![Value::Int(2)]], &opts().columns(["I"])).unwrap();
    assert!(res.inserted == 2 && res.created);
    assert!(!n.words().contains(&"COMMIT".to_string()) && c.in_transaction());
    c.rollback().unwrap();
    assert!(!n.has("ICX_TX"), "rollback() kept the table");
}

/// A client-side failure after CREATE TABLE in the caller's transaction:
/// the transaction is healthy, so the helper drops its table, and the text
/// names rollback(). After a server error no DROP can run.
#[test]
fn caller_transaction_drops_created_table_on_failure() {
    let n = Nps::new();
    n.st().read_file = false;
    let mut c = n.conn();
    c.begin().unwrap();
    let e = c.load_rows("ICX_TX", &[vec![Value::Int(1)]], &opts().columns(["I"])).unwrap_err();
    assert!(e.message().contains("did not read the client file"), "{e}");
    assert!(e.message().contains("rollback()") && e.message().contains("open transaction"), "{e}");
    assert!(!e.message().contains("nothing is loaded"));
    assert!(!n.has("ICX_TX"));
    assert!(n.srv.sent().last().unwrap().starts_with("DROP TABLE \"ADMIN\".\"ICX_TX\""), "{:?}", n.srv.sent());
    assert!(!n.words().contains(&"COMMIT".to_string()));
    c.rollback().unwrap();

    let n2 = Nps::new();
    let mut c2 = n2.conn();
    c2.begin().unwrap();
    let e = c2.load_rows("ICX_TX2", &[vec![Value::Int(1), t("toolong")]],
                         &opts().columns([("I", "INTEGER"), ("T", "VARCHAR(1)")])).unwrap_err();
    assert!(!e.bad_rows().is_empty(), "{e}");
    assert!(c2.transaction_failed() && !n2.srv.sent().last().unwrap().starts_with("DROP"));
    assert!(c2.notices().iter().any(|x| x.contains("rollback() removes the table")), "{:?}", c2.notices());
    c2.rollback().unwrap();
    assert!(!n2.has("ICX_TX2"));

    // With no open transaction: the helper's own transaction rolls back.
    let n3 = Nps::new();
    n3.st().read_file = false;
    n3.add("ADMIN", "ICX_NS", &[("I", "INTEGER")], "TABLE");
    let e = n3.conn().load_rows("ICX_NS", &[vec![Value::Int(1)]], &opts()).unwrap_err();
    assert!(e.message().contains("rolled back") && !e.message().contains("nothing is loaded"), "{e}");
    assert_eq!(n3.words().last().unwrap(), "ROLLBACK");
}

/// The server may read the helper's own file and no other, with
/// local_data_dir set or not. No byte of another file goes up.
#[test]
fn only_the_helper_file_is_served() {
    let root = tmpdir("served");
    let other = root.join("other.txt");
    std::fs::write(&other, b"DUMMY-SECRET-123\n").unwrap();
    for local in [true, false] {
        let n = Nps::new();
        n.add("ADMIN", "ICX_G", &[("T", "NVARCHAR(30)")], "TABLE");
        n.st().ask_path = Some(other.to_string_lossy().into_owned());
        let mut c = if local { n.conn_in(&root) } else { n.conn() };
        let e = c.load_rows("ICX_G", &[vec![t("x")]], &opts()).unwrap_err();
        assert!(e.message().contains("external-table path refused"), "{e}");
        assert!(!n.st().files.iter().any(|f| f.windows(12).any(|w| w == b"DUMMY-SECRET")), "the other file went up");
        assert!(n.data("ICX_G").is_empty() && !c.in_transaction());
        assert!(c.load_expect.is_none());
    }
    // With local_data_dir set, the helper's own file is inside it and loads;
    // the directory is removed.
    let n = Nps::new();
    n.add("ADMIN", "ICX_G", &[("T", "NVARCHAR(30)")], "TABLE");
    assert_eq!(n.conn_in(&root).load_rows("ICX_G", &[vec![t("y")]], &opts()).unwrap().inserted, 1);
    assert!(n.st().inserts[0].contains(&*root.to_string_lossy()), "the work directory is inside local_data_dir");
    assert_eq!(entries(&root), ["other.txt"]);
    let _ = std::fs::remove_dir_all(&root);
}

/// A type_rules row added to the file changes CREATE TABLE, with no code
/// change (metadata rule).
#[test]
fn inserted_type_rule_row_changes_create_table() {
    let text = include_str!("../../bulk-load.json");
    let anchor = r#"{"rule_order": 10, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "kind": "integer", "template": "BIGINT""#;
    assert!(text.contains(anchor));
    let row = r#"{"rule_order": 5, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "kind": "integer", "template": "INTEGER", "limits": [{"stat": "min_value", "min": -2147483648}, {"stat": "max_value", "max": 2147483647}], "source": "test row"},"#;
    let doc = crate::sqlstate::Json::parse(&text.replacen(anchor, &format!("{row}\n    {anchor}"), 1)).unwrap();
    let n = Nps::new();
    let mut c = n.conn();
    c.load_rows_with(&doc, "ICX_S", &[vec![Value::Int(1)], vec![Value::Int(2)]], &opts().columns(["I"])).unwrap();
    c.load_rows_with(&doc, "ICX_B", &[vec![Value::Int(1)], vec![Value::Int(1 << 40)]], &opts().columns(["I"])).unwrap();
    c.load_rows("ICX_D", &[vec![Value::Int(1)]], &opts().columns(["I"])).unwrap();
    assert_eq!(n.st().created, [
        "CREATE TABLE \"ADMIN\".\"ICX_S\" (\"I\" INTEGER) DISTRIBUTE ON RANDOM",
        "CREATE TABLE \"ADMIN\".\"ICX_B\" (\"I\" BIGINT) DISTRIBUTE ON RANDOM",
        "CREATE TABLE \"ADMIN\".\"ICX_D\" (\"I\" BIGINT) DISTRIBUTE ON RANDOM"]);
}

/// The BIGINT limit is exact: 2^63 from a CSV file is NUMERIC(19,0), not a
/// BIGINT (an f64 limit would round 9223372036854775807 up to 2^63).
#[test]
fn bigint_limit_is_exact() {
    let dir = tmpdir("bigint");
    let p = dir.join("b.csv");
    std::fs::write(&p, "A,B\n9223372036854775807,9223372036854775808\n").unwrap();
    let n = Nps::new();
    n.conn().load_csv("ICX_BIG", &p, &CsvFormat::default(), &opts()).unwrap();
    assert_eq!(n.st().created, ["CREATE TABLE \"ADMIN\".\"ICX_BIG\" (\"A\" BIGINT, \"B\" NUMERIC(19,0)) DISTRIBUTE ON RANDOM"]);
    let _ = std::fs::remove_dir_all(&dir);
}

/// Bad arguments and row shapes are refused before any write.
#[test]
fn argument_and_shape_errors() {
    let n = Nps::new();
    n.add("ADMIN", "ICX_A", &[("I", "INTEGER")], "TABLE");
    n.add("ADMIN", "ICX_V", &[("I", "INTEGER")], "VIEW");
    let mut c = n.conn();
    let tz = crate::TimeTz::new(Time::new(1, 0, 0, 0).unwrap(), 3600).unwrap();
    let cases: Vec<(Box<dyn Fn(&mut Connection) -> crate::Result<crate::LoadResult>>, &str)> = vec![
        (Box::new(|c| c.load_maps("ICX_A", &[vec![("I", Value::Int(1)), ("X", Value::Int(2))]], &opts())), "42703"),
        (Box::new(|c| c.load_maps("ICX_A", &[vec![("I", Value::Int(1))], vec![("I", Value::Int(1)), ("I", Value::Int(2))]], &opts())), "22023"),
        (Box::new(|c| c.load_maps("ICX_A", &[vec![("I", Value::Int(1))], vec![("X", Value::Int(2))]], &opts())), "22023"),
        (Box::new(|c| c.load_rows("ICX_A", &[vec![Value::Int(1), Value::Int(2)]], &opts())), "22023"),
        (Box::new(|c| c.load_rows("ICX_A", &[vec![Value::Int(1)]], &opts().columns(["NOPE"]))), "42703"),
        (Box::new(|c| c.load_rows("ICX_V", &[vec![Value::Int(1)]], &opts())), "42809"),
        (Box::new(|c| c.load_rows("ICX_N", &[vec![Value::Int(1)]], &opts())), "22023"),
        (Box::new(|c| c.load_rows("ICX_N", &[vec![Value::Int(1)]], &opts().columns([("I", "INT); DROP TABLE X; --")]))), "22023"),
        (Box::new(|c| c.load_rows("ICX_N", &[vec![Value::Int(1)], vec![t("a")]], &opts().columns(["I"]))), "22023"),
        (Box::new(move |c| c.load_rows("ICX_A", &[vec![Value::TimeTz(tz)]], &opts())), "22000"),
        (Box::new(|c| c.load_rows("ICX_A", &[vec![Value::Interval(crate::Interval::new(1, 0))]], &opts())), "22000"),
        (Box::new(|c| c.load_rows("ICX_N", &[vec![Value::Int(1)]], &opts().columns(["I"]).create(Create::Never))), "42P01"),
        (Box::new(|c| c.load_rows("ICX_A", &[vec![Value::Int(1)]], &opts().max_errors(u64::MAX))), "22023"),
        (Box::new(|c| c.load_rows("ICX_N", &[vec![Value::Date(Date::new(0, 1, 1).unwrap())]], &opts().columns(["D"]))), "22000"),
        (Box::new(|c| c.load_rows::<Vec<Value>>("ICX_A", &[], &opts().columns(Vec::<&str>::new()))), "22023"),
    ];
    for (k, (f, code)) in cases.iter().enumerate() {
        let e = f(&mut c).expect_err(&format!("case {k} must fail"));
        assert_eq!(e.sqlstate(), Some(*code), "case {k}: {e}");
    }
    assert!(n.st().inserts.is_empty() && n.st().created.is_empty(), "{:?}", n.st().inserts);
    // Map rows give the names; the order of the keys in a row is free.
    let res = c.load_maps("ICX_A", &[vec![("I", Value::Int(5))]], &opts()).unwrap();
    assert_eq!(res.inserted, 1);
}

// ---------------------------------------------------------------- load_csv

fn csv(tag: &str, body: &[u8]) -> (PathBuf, PathBuf) {
    let d = tmpdir(tag);
    let p = d.join("in.csv");
    std::fs::write(&p, body).unwrap();
    (d, p)
}

/// Header, quotes, NULL and '', CR LF, a BOM and an empty line; EVERY row
/// decides the type (the last row makes WHEN text).
#[test]
fn csv_new_table_reads_every_row() {
    let body = "\u{feff}ID,CODE,AMOUNT,NOTE,WHEN\r\n1,00123,1.50,\"a, \"\"quoted\"\"\nline\",2024-01-02 03:04:05\r\n\
                2,77,-12.5,,2024-02-29 00:00:00\r\n\r\n3,78,0.25,\"\",2024-13-45 00:00:00\r\n";
    let (d, p) = csv("csvnew", body.as_bytes());
    let n = Nps::new();
    let res = n.conn().load_csv("ICX_CSV", &p, &CsvFormat::default(), &opts()).unwrap();
    assert_eq!((res.sent, res.inserted, res.created), (3, 3, true));
    assert_eq!(n.st().created, ["CREATE TABLE \"ADMIN\".\"ICX_CSV\" (\"ID\" BIGINT, \"CODE\" NVARCHAR(5), \
        \"AMOUNT\" NUMERIC(4,2), \"NOTE\" NVARCHAR(16), \"WHEN\" NVARCHAR(19)) DISTRIBUTE ON RANDOM"]);
    let got = n.data("ICX_CSV");
    let r0: Vec<Option<String>> = got[0].iter().map(utf8).collect();
    assert_eq!(r0, ["1", "00123", "1.50", "a, \"quoted\"\nline", "2024-01-02 03:04:05"].map(|s| Some(s.to_string())));
    assert_eq!((utf8(&got[1][3]), utf8(&got[2][3])), (None, Some(String::new())), "NULL and ''");
    let _ = std::fs::remove_dir_all(&d);
}

/// A bad row names its CSV line; width, quote and UTF-8 errors raise;
/// header=false with columns and another delimiter.
#[test]
fn csv_bad_row_names_the_line() {
    let (d, p) = csv("csvbad", b"I,T\n1,a\n2,toolong\n3,c\n");
    let n = Nps::new();
    n.add("ADMIN", "ICX_C", &[("I", "INTEGER"), ("T", "VARCHAR(1)")], "TABLE");
    let mut c = n.conn();
    let e = c.load_csv("ICX_C", &p, &CsvFormat::default(), &opts()).unwrap_err();
    assert_eq!((e.bad_rows()[0].line, e.bad_rows()[0].row), (Some(3), 2), "{e}");
    assert!(e.message().contains("line 3"), "{e}");
    let res = c.load_csv("ICX_C", &p, &CsvFormat::default(), &opts().max_errors(1)).unwrap();
    assert_eq!((res.inserted, res.rejected), (2, 1));
    for (body, code) in [(&b"I,T\n1\n"[..], "22P04"), (b"I,T\n1,\"open\n", "22P04"), (b"I,T\n1,\xff\n", "22021"),
                         (b"I,T\n1,\"a\"b\n", "22P04"), (b"", "22P04")] {
        std::fs::write(&p, body).unwrap();
        let e = c.load_csv("ICX_C", &p, &CsvFormat::default(), &opts()).unwrap_err();
        assert_eq!(e.sqlstate(), Some(code), "{body:?}: {e}");
    }
    std::fs::write(&p, b"9;z\n").unwrap();
    let f = CsvFormat { header: false, delimiter: ';', quote: Some('"') };
    assert_eq!(c.load_csv("ICX_C", &p, &f, &opts().columns(["I", "T"])).unwrap().inserted, 1);
    for f in [CsvFormat { delimiter: '\n', ..CsvFormat::default() }, CsvFormat { quote: Some(','), ..CsvFormat::default() }] {
        assert_eq!(c.load_csv("ICX_C", &p, &f, &opts()).unwrap_err().sqlstate(), Some("22023"));
    }
    let _ = std::fs::remove_dir_all(&d);
}

// ---------------------------------------------------------------- names (review of PR #1110)

/// A plain name folds to identifier_case, a quoted name keeps its case,
/// "" is a quote; bad names are refused before any statement; a LOWERCASE
/// server folds to lower case; an unknown case is the catalog error.
#[test]
fn names_follow_identifier_rules() {
    let n = Nps::new();
    n.add("ADMIN", "ICX_T", &[("ID", "INTEGER"), ("NAME", "VARCHAR(10)")], "TABLE");
    let mut c = n.conn();
    let res = c.load_rows("icx_t", &[vec![Value::Int(1), t("a")]], &opts().columns(["id", "name"]).schema("admin")).unwrap();
    assert!(!res.created && res.inserted == 1 && res.table == "\"ADMIN\".\"ICX_T\"", "{res:?}");
    c.load_maps("Icx_T", &[vec![("id", Value::Int(2)), ("Name", t("b"))]], &opts()).unwrap();
    let (d, p) = csv("names", b"id,name\n3,c\n");
    assert_eq!(c.load_csv("icx_t", &p, &CsvFormat::default(), &opts()).unwrap().inserted, 1);
    let _ = std::fs::remove_dir_all(&d);
    assert_eq!(n.data("ICX_T").len(), 3);
    assert!(n.st().created.is_empty());
    let res = c.load_rows("\"icx_t\"", &[vec![Value::Int(4)]], &opts().columns(["\"id\""])).unwrap();
    assert!(res.created && n.has("icx_t"));
    let res = c.load_rows("\"we\"\"ird\"", &[vec![Value::Int(5)]], &opts().columns(["A"])).unwrap();
    assert_eq!(res.table, "\"ADMIN\".\"we\"\"ird\"");
    assert!(n.has("we\"ird") && n.st().created.last().unwrap().contains("\"ADMIN\".\"we\"\"ird\""));
    let before = n.srv.sent().len();
    for bad in ["a\"b", "\"abc", "\"\"", "\"a\"b\"", "abc\"", "sales.orders", "a.b", ".x"] {
        for (tbl, schema, col) in [(bad, None, "A"), ("ICX_T", Some(bad), "A"), ("ICX_T", None, bad)] {
            let mut o = opts().columns([col]);
            o.schema = schema.map(str::to_string);
            let e = c.load_rows(tbl, &[vec![Value::Int(1)]], &o).unwrap_err();
            assert_eq!(e.sqlstate(), Some("42602"), "{bad:?}: {e}");
            assert!(e.message().contains(&format!("{bad:?}")), "{e}");
        }
    }
    let e = c.load_rows("ICX_T", &[vec![Value::Int(1), Value::Int(2)]], &opts().columns(["id", "ID"])).unwrap_err();
    assert!(e.message().contains("are the same name"), "{e}");
    assert_eq!(n.srv.sent().len(), before, "a refused name sent a statement: {:?}", &n.srv.sent()[before..]);
    // A quoted name with a '.' is one name and stays allowed.
    let res = c.load_rows("\"a.b\"", &[vec![Value::Int(1)]], &opts().columns(["\"x.y\""])).unwrap();
    assert!(res.created && res.table == "\"ADMIN\".\"a.b\"" && n.has("a.b"), "{res:?}");

    let n2 = Nps::new();
    n2.st().case = "LOWERCASE".into();
    let res = n2.conn().load_rows("Mixed", &[vec![Value::Int(1)]], &opts().columns(["Id"])).unwrap();
    assert!(res.created && n2.has("mixed"));
    assert_eq!(n2.st().db.tables[&("ADMIN".to_string(), "mixed".to_string())].1[0].0, "id");

    let n3 = Nps::new();
    n3.st().case = "MIXEDCASE".into();
    let e = n3.conn().load_rows("t", &[vec![Value::Int(1)]], &opts().columns(["A"])).unwrap_err();
    assert!(e.message().contains("identifier_case"), "{e}");
    assert_eq!(n3.writes(), 0, "{:?}", n3.srv.sent());
}

/// Contract 5.1: the load folds with the catalog fold, which keeps a
/// character with no single-character upper form (sharp s).
#[test]
fn load_folds_with_the_catalog_function() {
    let n = Nps::new();
    n.add("ADMIN", "ICX_LOAD_STRAßE", &[("ID", "INTEGER")], "TABLE");
    let mut c = n.conn();
    let res = c.load_rows("icx_load_straße", &[vec![Value::Int(1)]], &opts().columns(["id"])).unwrap();
    assert!(!res.created && res.table == "\"ADMIN\".\"ICX_LOAD_STRAßE\"", "{res:?}");
    let res = c.load_rows("icx_load_maße", &[vec![Value::Int(1)]], &opts().columns(["a"])).unwrap();
    assert!(res.created && n.has("ICX_LOAD_MAßE") && !n.has("ICX_LOAD_MASSE"));
    assert_eq!(crate::catalog::fold_name("UPPERCASE", "icx_load_maße").unwrap(), "ICX_LOAD_MAßE");
    assert!(crate::sqlstate::Json::parse(include_str!("../../bulk-load.json")).unwrap().get("identifier_folds").is_none(),
            "the load has no fold rows of its own");
}

/// Duplicate columns (a CSV header a,a; a and A) are refused before any
/// temporary file, CREATE or INSERT, for an existing and a new table.
#[test]
fn duplicate_columns_are_refused_before_the_file() {
    let root = tmpdir("dup");
    let (d, p) = csv("dupcsv", b"a,a\n1,2\n");
    let n = Nps::new();
    n.add("ADMIN", "ICX_D", &[("A", "INTEGER"), ("B", "INTEGER")], "TABLE");
    let mut c = n.conn_in(&root);
    for tbl in ["icx_d", "icx_new"] {
        let e = c.load_csv(tbl, &p, &CsvFormat::default(), &opts()).unwrap_err();
        assert!(e.message().contains("given twice"), "{e}");
    }
    for cols in [["a", "A"], ["a", "a"], ["A", "a"]] {
        for tbl in ["icx_d", "icx_new_d"] {
            assert!(c.load_rows(tbl, &[vec![Value::Int(1), Value::Int(2)]], &opts().columns(cols)).is_err());
            let maps = [vec![(cols[0], Value::Int(1)), (cols[1], Value::Int(2))]];
            assert!(c.load_maps(tbl, &maps, &opts()).is_err());
        }
    }
    assert!(n.st().inserts.is_empty() && n.st().created.is_empty());
    assert!(entries(&root).is_empty(), "a temporary file was written: {:?}", entries(&root));
    let _ = std::fs::remove_dir_all(&root);
    let _ = std::fs::remove_dir_all(&d);
}

/// JSON, JSONB and JSONPATH values go as UTF-8 (a data row, not code).
#[test]
fn json_columns_take_utf8() {
    let n = Nps::new();
    let vals = ["{\"a\":\"é€\"}", "{\"a\":\"你好\"}", "{\"a\":\"😀\"}", "{\"a\":\"x\\\\y|z\"}"];
    let mut c = n.conn();
    for typ in ["JSON", "JSONB", "JSONPATH"] {
        let tb = format!("ICX_{typ}");
        n.add("ADMIN", &tb, &[("ID", "INTEGER"), ("J", typ)], "TABLE");
        let rows: Vec<Vec<Value>> = vals.iter().enumerate().map(|(k, v)| vec![Value::Int(k as i64), t(v)]).collect();
        assert_eq!(c.load_rows(&tb, &rows, &opts()).unwrap().inserted, 4);
        let got: Vec<Option<String>> = n.data(&tb).iter().map(|r| utf8(&r[1])).collect();
        assert_eq!(got, vals.map(|v| Some(v.to_string())));
    }
}

/// A count above the rows sent is no proof of a load: it fails and rolls
/// back. A tag that is not INSERT 0 <n> fails the same way.
#[test]
fn count_above_rows_sent_fails() {
    let n = Nps::new();
    n.st().extra_count = 1;
    n.add("ADMIN", "ICX_E", &[("I", "INTEGER")], "TABLE");
    let mut c = n.conn();
    let e = c.load_rows("ICX_E", &[vec![Value::Int(1)], vec![Value::Int(2)]], &opts()).unwrap_err();
    assert!(e.message().contains("inserted 3 rows, but 2 were sent"), "{e}");
    assert!(n.data("ICX_E").is_empty() && !c.in_transaction());
    assert_eq!(n.words().last().unwrap(), "ROLLBACK");
    n.st().extra_count = 0;
    for bad in ["INSERT 0 x", "INSERT 2", "UPDATE 2", "INSERT 0 2 3", "UPDATE 0 2", "INSERT x 2", "INSERT  2"] {
        n.st().tag_override = Some(bad.into());
        let e = c.load_rows("ICX_E", &[vec![Value::Int(1)], vec![Value::Int(2)]], &opts()).unwrap_err();
        assert!(e.message().contains("command tag"), "{bad}: {e}");
        assert!(n.data("ICX_E").is_empty());
    }
}

/// During a load the server writes only into the work directory: a log
/// file elsewhere or with a name that leaves it fails the load (rolled
/// back), and an unload writes no file.
#[test]
fn load_writes_only_into_its_work_directory() {
    let other = tmpdir("logother");
    let n = Nps::new();
    n.add("ADMIN", "ICX_E", &[("I", "INTEGER"), ("T", "VARCHAR(1)")], "TABLE");
    n.st().log_dir_override = Some(other.to_string_lossy().into_owned());
    let mut c = n.conn();
    let rows = [vec![Value::Int(1), t("a")], vec![Value::Int(2), t("toolong")]];
    let e = c.load_rows("ICX_E", &rows, &opts().max_errors(1)).unwrap_err();
    assert!(e.message().contains("work directory"), "{e}");
    assert!(entries(&other).is_empty(), "{:?}", entries(&other));
    assert!(n.data("ICX_E").is_empty(), "the load kept rows");
    assert!(c.load_expect.is_none() && !c.in_transaction());
    // A log name that leaves the work directory.
    n.st().log_dir_override = None;
    n.st().log_name = "../T".into();
    let e = c.load_rows("ICX_E", &rows, &opts().max_errors(1)).unwrap_err();
    assert!(e.message().contains("work directory"), "{e}");
    assert!(n.data("ICX_E").is_empty());
    // An unload during the load: refused, no file is created.
    n.st().log_name = "T".into();
    let target = other.join("unload.txt");
    n.st().unload_target = Some(target.to_string_lossy().into_owned());
    let e = c.load_rows("ICX_E", &[vec![Value::Int(1), t("a")]], &opts()).unwrap_err();
    assert!(e.message().contains("unload refused"), "{e}");
    assert!(!target.exists(), "the unload wrote a file");
    assert!(n.data("ICX_E").is_empty());
    // The connection is in step: the next load works.
    n.st().unload_target = None;
    assert_eq!(c.load_rows("ICX_E", &[vec![Value::Int(1), t("a")]], &opts()).unwrap().inserted, 1);
    let _ = std::fs::remove_dir_all(&other);
}

/// An empty load that must create a table refuses a column with no type
/// and no value; with every type given it creates the table and sends no
/// INSERT; rows of NULL take the null_kind rule.
#[test]
fn empty_load_needs_the_types() {
    let n = Nps::new();
    let mut c = n.conn();
    let none: [Vec<Value>; 0] = [];
    let e = c.load_rows("ICX_EMPTY", &none, &opts().columns([LoadColumnOf("A", None), LoadColumnOf("B", Some("INTEGER"))]))
        .unwrap_err();
    assert!(e.message().contains("column A") && !e.message().split("column").nth(1).unwrap_or("").contains('B'), "{e}");
    let (d, p) = csv("empty", b"A,B\n");
    let e = c.load_csv("ICX_EMPTY", &p, &CsvFormat::default(), &opts()).unwrap_err();
    assert!(e.message().contains("column A"), "{e}");
    let _ = std::fs::remove_dir_all(&d);
    assert!(!n.has("ICX_EMPTY") && n.st().created.is_empty());
    let res = c.load_rows("ICX_EMPTY", &none, &opts().columns([("A", "NVARCHAR(5)"), ("B", "INTEGER")])).unwrap();
    assert!(res.created && (res.sent, res.inserted) == (0, 0));
    assert!(n.st().inserts.is_empty(), "an empty load sends no INSERT");
    let res = c.load_rows("ICX_NULLS", &[vec![Value::Null]], &opts().columns(["A"])).unwrap();
    assert!(res.created && res.inserted == 1);
    assert!(n.st().created.last().unwrap().contains("\"A\" NVARCHAR(1)"));
}

#[allow(non_snake_case)]
fn LoadColumnOf(n: &str, t: Option<&str>) -> crate::LoadColumn {
    crate::LoadColumn { name: n.into(), sql_type: t.map(str::to_string) }
}

/// The async client runs the same load on its connection thread.
#[cfg(feature = "tokio")]
#[test]
fn async_client_loads() {
    let n = Nps::new();
    let rt = tokio::runtime::Builder::new_current_thread().build().unwrap();
    rt.block_on(async {
        let mut c = crate::AsyncConnection::connect(&n.srv.opts()).await.unwrap();
        let res = c.load_rows("ICX_A", &[vec![Value::Int(1)], vec![Value::Int(2)]], &opts().columns(["I"])).await.unwrap();
        assert_eq!((res.inserted, res.created), (2, true));
        let res = c.load_maps("ICX_A", &[vec![("I", Value::Int(3))]], &opts()).await.unwrap();
        assert_eq!(res.inserted, 1);
        let (d, p) = csv("aio", b"I\n4\n");
        assert_eq!(c.load_csv("ICX_A", &p, &CsvFormat::default(), &opts()).await.unwrap().inserted, 1);
        let _ = std::fs::remove_dir_all(&d);
        c.close().await;
    });
    assert_eq!(n.data("ICX_A").len(), 4);
}


/// A server error after logged bad rows that MAXERRORS did not cause
/// (fewer bad rows than max_errors + 1) keeps its own text and SQLSTATE.
/// The logged rows go with it.
#[test]
fn other_server_error_keeps_its_sqlstate() {
    let n = Nps::new();
    n.add("ADMIN", "ICX_E", &[("I", "INTEGER"), ("T", "VARCHAR(1)")], "TABLE");
    n.st().error_after_log = Some("ERROR:  Query was cancelled.".into());
    let mut c = n.conn();
    let rows = [vec![Value::Int(1), t("a")], vec![Value::Int(2), t("toolong")]];
    let e = c.load_rows("ICX_E", &rows, &opts().max_errors(5)).unwrap_err();
    assert_eq!(e.sqlstate(), Some("57014"), "{e}");
    assert!(e.message().contains("Query was cancelled") && !e.message().contains("max_errors"), "{e}");
    assert_eq!(e.bad_rows().iter().map(|b| b.row).collect::<Vec<_>>(), [2]);
    assert!(n.data("ICX_E").is_empty());
    // More bad rows than max_errors: that is the MAXERRORS failure (22000).
    let e = c.load_rows("ICX_E", &rows, &opts()).unwrap_err();
    assert_eq!(e.sqlstate(), Some("22000"), "{e}");
}

/// A server log that cannot be read is a WARNING with the I/O error, never
/// a silent "no bad row".
#[test]
fn unreadable_log_writes_a_warning() {
    let n = Nps::new();
    n.add("ADMIN", "ICX_E", &[("I", "INTEGER"), ("T", "VARCHAR(1)")], "TABLE");
    n.st().unreadable_log = true;
    let mut c = n.conn();
    let rows = [vec![Value::Int(1), t("a")], vec![Value::Int(2), t("toolong")]];
    let res = c.load_rows("ICX_E", &rows, &opts().max_errors(1)).unwrap();
    assert_eq!((res.inserted, res.rejected, res.bad_rows.len()), (1, 1, 1), "{res:?}");
    assert!(c.notices().iter().any(|x| x.contains("cannot read the server log") && x.contains("zz.nzlog")),
            "{:?}", c.notices());
}

/// The path that goes into the SQL text has no Windows verbatim prefix,
/// and the log file of the load is built with the platform join. The cases
/// are strings, so the test runs on every platform.
#[test]
fn work_paths_are_plain() {
    use crate::conn::load::plain_path;
    use std::path::PathBuf;
    for (given, want) in [
        (r"\\?\C:\Users\a\AppData\Local\Temp\smartwire-load-1", r"C:\Users\a\AppData\Local\Temp\smartwire-load-1"),
        (r"\\?\d:\x", r"d:\x"),
        (r"\\?\UNC\srv\share\smartwire-load-1", r"\\srv\share\smartwire-load-1"),
        (r"\\?\Volume{0a}\x", r"\\?\Volume{0a}\x"),   // no drive letter: no plain form
        ("/tmp/smartwire-load-1", "/tmp/smartwire-load-1"),
        (r"C:\x", r"C:\x"),
    ] {
        assert_eq!(plain_path(PathBuf::from(given)), PathBuf::from(want), "{given}");
    }
    let dir = plain_path(PathBuf::from(r"\\?\C:\Users\a\smartwire-load-1"));
    let log = crate::conn::load_log_path(dir.to_str().unwrap(), "T.ADMIN.DB1", ".nzlog");
    assert_eq!(log.file_name().unwrap(), "T.ADMIN.DB1.nzlog");
    assert_eq!(log.parent().unwrap(), dir.as_path());
    // The SQL text of a real load names the plain work directory.
    let n = Nps::new();
    n.add("ADMIN", "ICX_E", &[("I", "INTEGER"), ("T", "VARCHAR(1)")], "TABLE");
    let mut c = n.conn();
    c.load_rows("ICX_E", &[vec![Value::Int(1), t("a")], vec![Value::Int(2), t("toolong")]], &opts().max_errors(1)).unwrap();
    let sql = n.st().inserts[0].clone();
    assert!(!sql.contains(r"\\?\"), "{sql}");
}

/// Windows: the load works end to end with the real paths. The work
/// directory is plain (C:\...), the server log arrives through the
/// platform join and is read back, and a refused log does not close the
/// connection.
#[cfg(windows)]
#[test]
fn windows_load_with_plain_paths() {
    let n = Nps::new();
    n.add("ADMIN", "ICX_E", &[("I", "INTEGER"), ("T", "VARCHAR(1)")], "TABLE");
    let mut c = n.conn();
    let rows = [vec![Value::Int(1), t("a")], vec![Value::Int(2), t("toolong")]];
    let res = c.load_rows("ICX_E", &rows, &opts().max_errors(1)).unwrap();
    assert_eq!((res.inserted, res.rejected, res.bad_rows.len()), (1, 1, 1), "{res:?}");
    let sql = n.st().inserts[0].clone();
    assert!(!sql.contains(r"\\?\") && sql.contains(r":\"), "{sql}");
    n.st().log_dir_override = Some(std::env::temp_dir().to_string_lossy().into_owned());
    let e = c.load_rows("ICX_E", &rows, &opts().max_errors(1)).unwrap_err();
    assert!(e.message().contains("work directory"), "{e}");
    assert_eq!(c.query("SELECT CURRENT_SCHEMA").map(|_| ()).err().map(|e| e.to_string()), None, "the connection stays open");
}

/// (GH #122, review of PR #1127) Windows with local_data_dir: the work
/// directory is a subdirectory of it, and the server's log is still written
/// there (relative to the open directory), so the bad row comes back and no
/// WARNING is given. Nothing is left in local_data_dir. A second load into
/// the same directory works too.
#[cfg(windows)]
#[test]
fn windows_load_in_local_data_dir_reads_bad_rows() {
    let root = tmpdir("winldd");
    let n = Nps::new();
    n.add("ADMIN", "ICX_E", &[("I", "INTEGER"), ("T", "VARCHAR(1)")], "TABLE");
    let mut c = n.conn_in(&root);
    let rows = [vec![Value::Int(1), t("a")], vec![Value::Int(2), t("toolong")]];
    for _ in 0..2 {
        let res = c.load_rows("ICX_E", &rows, &opts().max_errors(1)).unwrap();
        assert_eq!((res.inserted, res.rejected), (1, 1), "{res:?}");
        assert_eq!(res.bad_rows.iter().map(|b| (b.row, b.column.as_str())).collect::<Vec<_>>(), [(2, "T")], "{res:?}");
        assert!(!c.notices().iter().any(|x| x.contains("log file") || x.contains("server log")), "{:?}", c.notices());
        assert_eq!(entries(&root), Vec::<String>::new(), "a work directory is left");
    }
    let _ = std::fs::remove_dir_all(&root);
}


// ---- CANCEL CLEANUP RULE: a cancel or timeout in the middle of the INSERT ----
// The server then sends the log frame and the error. The driver drains to 'Z'
// with the work directory still in place, a log that cannot be written goes
// to a sink with a WARNING, the connection stays open, and no work directory
// is left.

fn cancelled_load(n: &Nps, c: &mut Connection, by_timeout: bool) -> crate::Result<crate::LoadResult> {
    n.st().cancel_wait = Some(n.srv.cancels.clone());
    n.st().error_after_log = Some("ERROR:  Query was cancelled.".into());
    let rows = [vec![Value::Int(1), t("a")], vec![Value::Int(2), t("toolong")]];
    if by_timeout {
        c.set_query_timeout(Some(std::time::Duration::from_millis(300)));
        let r = c.load_rows("ICX_E", &rows, &opts().max_errors(5));
        c.set_query_timeout(None);
        r
    } else {
        let h = c.cancel_handle().expect("a cancel handle");
        let th = std::thread::spawn(move || { std::thread::sleep(std::time::Duration::from_millis(300)); h.cancel() });
        let r = c.load_rows("ICX_E", &rows, &opts().max_errors(5));
        assert!(matches!(th.join().unwrap(), Ok(true)));
        r
    }
}

fn assert_clean_after_cancel(n: &Nps, c: &mut Connection, root: &Path) {
    assert!(c.query("SELECT CURRENT_SCHEMA").is_ok(), "the connection must stay usable");
    assert!(c.load_expect.is_none() && !c.in_transaction());
    assert!(n.data("ICX_E").is_empty() && n.st().created.is_empty());
    assert_eq!(entries(root), Vec::<String>::new(), "a work directory is left");
}

/// The work directory stays until the drain ends: the log that the server
/// sends after the cancel is written into it and read back as bad rows.
#[test]
fn cancel_mid_insert_keeps_the_work_dir_until_the_drain_ends() {
    for by_timeout in [true, false] {
        let root = tmpdir("cancelmid");
        let n = Nps::new();
        n.add("ADMIN", "ICX_E", &[("I", "INTEGER"), ("T", "VARCHAR(1)")], "TABLE");
        let mut c = n.conn_in(&root);
        let e = cancelled_load(&n, &mut c, by_timeout).unwrap_err();
        assert_eq!(e.sqlstate(), Some("57014"), "{e}");
        assert!(e.message().contains("Query was cancelled") && !e.message().contains("refused"), "{e}");
        assert_eq!(n.st().dir_seen, Some(true), "the work directory was gone during the drain");
        // (GH #122) Windows too: the log is created relative to the open
        // work directory, so the bad row is read back on every platform.
        assert_eq!(e.bad_rows().iter().map(|b| b.row).collect::<Vec<_>>(), [2], "the log was not written into the work directory");
        assert!(!c.notices().iter().any(|x| x.contains("log file")), "{:?}", c.notices());
        assert_clean_after_cancel(&n, &mut c, &root);
        let _ = std::fs::remove_dir_all(&root);
    }
}

/// The fake removes the work directory before it sends the log.
/// - Unix: the removal works, so the log cannot be written: a WARNING and a
///   sink, never an error, and no bad row.
/// - Windows with local_data_dir (GH #122): the driver holds the work
///   directory open without FILE_SHARE_DELETE, so the removal fails, the log
///   is written and the bad row comes back.
fn assert_gone_dir_outcome(n: &Nps, c: &Connection, bad_rows: usize) {
    let warned = c.notices().iter().any(|x| x.starts_with("WARNING:") && x.contains("log file"));
    if cfg!(windows) {
        assert_eq!(n.st().dir_removed, Some(false), "the open work directory must not be removable");
        assert!(!warned && bad_rows == 1, "bad rows {bad_rows}, notices {:?}", c.notices());
    } else {
        assert_eq!(n.st().dir_removed, Some(true));
        assert!(warned, "no WARNING: {:?}", c.notices());
    }
}

/// The log cannot be written (the work directory is gone): a WARNING and a
/// sink, never an error, and the error of the caller is the cancel.
#[test]
fn log_failure_during_the_cancel_drain_is_a_warning_not_an_error() {
    for by_timeout in [true, false] {
        let root = tmpdir("cancelgone");
        let n = Nps::new();
        n.add("ADMIN", "ICX_E", &[("I", "INTEGER"), ("T", "VARCHAR(1)")], "TABLE");
        n.st().remove_dir_before_log = true;
        let mut c = n.conn_in(&root);
        let e = cancelled_load(&n, &mut c, by_timeout).unwrap_err();
        assert_eq!(e.sqlstate(), Some("57014"), "{e}");
        assert!(e.message().contains("Query was cancelled"), "{e}");
        assert!(!e.message().contains("refused") && !e.message().contains("outside"), "a log problem became part of the error: {e}");
        assert_gone_dir_outcome(&n, &c, e.bad_rows().len());
        assert!(!c.notices().iter().any(|x| x.contains("cannot remove the temporary directory")), "{:?}", c.notices());
        assert_clean_after_cancel(&n, &mut c, &root);
        let _ = std::fs::remove_dir_all(&root);
    }
}

/// The same log failure in a load that succeeds: the rows are loaded and the
/// problem is a WARNING (a log is never an error, #513).
#[test]
fn log_failure_in_a_good_load_is_a_warning() {
    let root = tmpdir("loggone");
    let n = Nps::new();
    n.add("ADMIN", "ICX_E", &[("I", "INTEGER"), ("T", "VARCHAR(1)")], "TABLE");
    n.st().remove_dir_before_log = true;
    let mut c = n.conn_in(&root);
    let rows = [vec![Value::Int(1), t("a")], vec![Value::Int(2), t("toolong")]];
    let res = c.load_rows("ICX_E", &rows, &opts().max_errors(1)).unwrap();
    assert_eq!((res.inserted, res.rejected), (1, 1), "{res:?}");
    assert_gone_dir_outcome(&n, &c, res.bad_rows.len());
    assert!(c.query("SELECT CURRENT_SCHEMA").is_ok());
    assert_eq!(entries(&root), Vec::<String>::new());
    let _ = std::fs::remove_dir_all(&root);
}

// ---- LOG PRIVACY and EXCEPTION PRIVACY (security review of jdbc #1117) ----
// A WARNING line and an error message name the row, the column and the error
// class only. The server reason can quote the field, so the full reason goes
// to the bad_rows of the result or of the error, never into the text.

const SECRET: &str = "SECRET_FIELD_VALUE_7";

#[test]
fn bad_row_field_stays_out_of_errors_and_warnings() {
    let n = Nps::new();
    n.add("ADMIN", "ICX_E", &[("I", "INTEGER"), ("T", "VARCHAR(1)")], "TABLE");
    let mut c = n.conn();
    let rows = [vec![Value::Int(1), t("a")], vec![Value::Int(2), t(SECRET)]];
    // max_errors 0: the bad-rows error.
    let e = c.load_rows("ICX_E", &rows, &opts()).unwrap_err();
    assert!(e.message().contains("row 2") && e.message().contains("column T"), "{e}");
    // SERVER REASON CLASS: fixed driver text only, no part of the reason.
    assert!(e.message().contains("refused by the server") && !e.message().contains("value too long"), "{e}");
    assert!(!e.message().contains(SECRET), "the field value is in the error: {e}");
    assert!(e.bad_rows()[0].reason.contains(SECRET), "the full reason must stay in bad_rows: {:?}", e.bad_rows());
    assert!(!format!("{e:?}").replace(&format!("{:?}", e.bad_rows()), "").contains(SECRET), "{e:?}");
    // max_errors 1: the WARNING of the rejected row.
    let res = c.load_rows("ICX_E", &rows, &opts().max_errors(1)).unwrap();
    assert_eq!(res.rejected, 1);
    assert!(res.bad_rows[0].reason.contains(SECRET), "{res:?}");
    let warned: Vec<&String> = c.notices().iter().filter(|x| x.contains("rows rejected")).collect();
    assert_eq!(warned.len(), 1, "{:?}", c.notices());
    assert!(warned[0].contains("row 2") && warned[0].contains("refused by the server") && !warned[0].contains("value too long"), "{warned:?}");
    assert!(!c.notices().iter().any(|x| x.contains(SECRET)), "the field value is in a WARNING: {:?}", c.notices());
}

/// The client-side refusals of a value name the row, the column and the
/// problem, never the value.
#[test]
fn refused_value_stays_out_of_the_error() {
    let n = Nps::new();
    n.add("ADMIN", "ICX_P", &[("V", "VARCHAR(40)"), ("A", "CHAR(40)"), ("R", "REAL"), ("B", "BIGINT")], "TABLE");
    let mut c = n.conn();
    let cases: [(Vec<Value>, &str); 3] = [
        // LATIN9 cannot hold the CJK character.
        (vec![t(&format!("{SECRET}\u{4f60}")), t("a"), Value::Null, Value::Null], "U+4F60"),
        // value_refusals: infinity into REAL.
        (vec![t("a"), t("a"), t("Infinity"), Value::Null], "cannot load into REAL"),
        // The server refuses the character NUL.
        (vec![t(&format!("{SECRET}\0")), t("a"), Value::Null, Value::Null], "U+0000"),
    ];
    for (row, want) in cases {
        let e = c.load_rows("ICX_P", &[row.clone()], &opts()).unwrap_err();
        assert!(e.message().contains(want) && e.message().contains("row 1"), "{e}");
        assert!(!e.message().contains(SECRET) && !e.message().contains("Infinity") && !e.message().contains('\u{4f60}'),
                "a value is in the error: {e}");
    }
    assert!(n.st().inserts.is_empty(), "a refused value must stop the load before the INSERT");
}

// ---- LOCAL_DATA_DIR LOGS OFF LINUX (review of jdbc #1117) ----

/// With local_data_dir set and no safe descriptor walk (Linux without
/// /proc/self/fd here; the same branch as a platform with no walk), the
/// server's log of the load is still kept, so one bad row with max_errors 0
/// gives the bad-rows error that names that row, and nothing is left.
#[cfg(target_os = "linux")]
#[test]
fn load_log_without_a_secure_walk_still_names_the_bad_row() {
    struct NoProc;
    impl Drop for NoProc { fn drop(&mut self) { crate::extopen::test_hook::NO_PROC.with(|n| n.set(false)); } }
    let root = tmpdir("nowalk");
    let n = Nps::new();
    n.add("ADMIN", "ICX_E", &[("I", "INTEGER"), ("T", "VARCHAR(1)")], "TABLE");
    let mut c = n.conn_in(&root);
    crate::extopen::test_hook::NO_PROC.with(|n| n.set(true));
    let _reset = NoProc;
    let rows = [vec![Value::Int(1), t("a")], vec![Value::Int(2), t("toolong")]];
    let e = c.load_rows("ICX_E", &rows, &opts()).unwrap_err();
    assert_eq!(e.bad_rows().iter().map(|b| (b.row, b.column.as_str())).collect::<Vec<_>>(), [(2, "T")], "{e}");
    assert!(e.message().contains("the server refused 1 of 2 rows") && e.message().contains("row 2"), "{e}");
    assert!(!c.notices().iter().any(|x| x.contains("log file")), "{:?}", c.notices());
    assert!(n.data("ICX_E").is_empty());
    // max_errors 1: the row is counted and named.
    let res = c.load_rows("ICX_E", &rows, &opts().max_errors(1)).unwrap();
    assert_eq!((res.inserted, res.rejected), (1, 1), "{res:?}");
    assert_eq!(res.bad_rows.iter().map(|b| b.row).collect::<Vec<_>>(), [2], "{res:?}");
    assert_eq!(entries(&root), Vec::<String>::new(), "a work directory or a log is left");
    let _ = std::fs::remove_dir_all(&root);
}

/// The memory log has a limit. Past it, a WARNING says that the later bad
/// rows are not named; the counts still come from the INSERT tag.
#[cfg(target_os = "linux")]
#[test]
fn memory_log_limit_gives_a_warning() {
    struct NoProc;
    impl Drop for NoProc { fn drop(&mut self) { crate::extopen::test_hook::NO_PROC.with(|n| n.set(false)); } }
    let root = tmpdir("nowalkcap");
    let n = Nps::new();
    n.add("ADMIN", "ICX_E", &[("I", "INTEGER"), ("T", "VARCHAR(1)")], "TABLE");
    let mut c = n.conn_in(&root);
    crate::extopen::test_hook::NO_PROC.with(|n| n.set(true));
    let _reset = NoProc;
    let rows: Vec<Vec<Value>> = (1..=300).map(|k| vec![Value::Int(k), t("toolong")]).collect();
    let res = c.load_rows("ICX_E", &rows, &opts().max_errors(1000)).unwrap();
    assert_eq!((res.inserted, res.rejected), (0, 300));
    assert!(!res.bad_rows.is_empty() && res.bad_rows.len() < 300, "{}", res.bad_rows.len());
    assert!(c.notices().iter().any(|x| x.starts_with("WARNING:") && x.contains("bad rows after that are not named")),
            "{:?}", c.notices());
    assert_eq!(entries(&root), Vec::<String>::new());
    let _ = std::fs::remove_dir_all(&root);
}

// ---- FAILED LOAD IN CALLER TX (contract 7.5 rule 18) -------------------------

/// A load that the driver fails after the INSERT may have run, inside the
/// caller's transaction, marks that transaction failed: COMMIT throws and
/// ROLLBACK works. The cases: the file never read, MAXERRORS ignored, a
/// count above the rows sent.
#[test]
fn failed_load_in_the_callers_transaction_cannot_commit() {
    let rows = [vec![Value::Int(1), t("a")], vec![Value::Int(2), t("toolong")]];
    let cases: Vec<(&str, Box<dyn Fn(&Nps)>)> = vec![
        ("file never read", Box::new(|n| n.st().read_file = false)),
        ("MAXERRORS ignored", Box::new(|n| n.st().honour_maxerrors = false)),
        ("count above rows sent", Box::new(|n| n.st().extra_count = 5)),
    ];
    for (what, setup) in cases {
        let n = Nps::new();
        n.add("ADMIN", "ICX_E", &[("I", "INTEGER"), ("T", "VARCHAR(1)")], "TABLE");
        setup(&n);
        let mut c = n.conn();
        c.begin().unwrap();
        let e = c.load_rows("ICX_E", &rows, &opts()).unwrap_err();
        assert!(c.transaction_failed(), "{what}: the transaction is not marked failed: {e}");
        let ce = c.commit().unwrap_err();
        assert_eq!(ce.sqlstate(), Some("40000"), "{what}: {ce}");
        assert!(!n.srv.sent().iter().any(|q| q == "COMMIT"), "{what}: COMMIT reached the server");
        // COMMIT threw and rolled back; a second failed load shows ROLLBACK works.
        assert!(!c.in_transaction(), "{what}");
        c.begin().unwrap();
        c.load_rows("ICX_E", &rows, &opts()).unwrap_err();
        assert!(c.transaction_failed(), "{what}");
        c.rollback().unwrap_or_else(|e| panic!("{what}: ROLLBACK must work: {e}"));
        assert!(!c.in_transaction() && !c.transaction_failed(), "{what}");
    }
}
