//! (#980) Session settings from the shared catalog `session-settings.json`.
//!
//! The contract is `docs/session-settings.md`; the sync Python driver
//! (`smartwire/session.py`) is the reference. The catalog rows are the data:
//! a site file named by `SMARTWIRE_SESSION_CATALOG` can switch a row off or
//! add a `SET` row with no driver release.
//!
//! Sources, from lowest to highest precedence: the machine file, the user
//! file, the environment variables `SMARTWIRE_SESSION_<NAME>`, and
//! [`crate::ConnectOpts::session`]. The driver checks every name and value
//! before it opens the socket, and builds each SQL literal from the checked
//! value only.

use std::collections::HashMap;
use std::sync::OnceLock;

use crate::sqlstate::Json;

pub(crate) const ENV_CATALOG: &str = "SMARTWIRE_SESSION_CATALOG";
pub(crate) const ENV_MACHINE_FILE: &str = "SMARTWIRE_SESSION_MACHINE_FILE";
pub(crate) const ENV_USER_FILE: &str = "SMARTWIRE_SESSION_USER_FILE";
pub(crate) const ENV_PREFIX: &str = "SMARTWIRE_SESSION_";

const SHIPPED_JSON: &str = include_str!("session-settings.json");
const SHIPPED_LABEL: &str = "shipped with the driver";

/// Client settings that this driver implements (contract 9.1.2).
const CLIENT_SETTINGS: &[&str] = &["query_timeout"];
const TEMPLATE_BANNED: &[&str] = &[";", "'", "\"", "--", "/*"];

/// One catalog row, as the driver uses it.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Row {
    pub rule_order: i64,
    pub name: String,
    pub aliases: Vec<String>,
    pub apply: String,
    pub sql_template: Option<String>,
    pub kind: String,
    pub allowed: Vec<String>,
    pub min: Option<f64>,
    pub max: Option<f64>,
    pub max_length: Option<usize>,
    pub is_active: bool,
    pub reason_excluded: String,
}

/// One setting after precedence and the value check.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Resolved {
    pub name: String,
    pub apply: String,
    /// The SQL statement of an `apply = set` row; `None` for a client row.
    pub sql: Option<String>,
    /// The checked value as text (for a client row: the integer).
    pub value: String,
    pub source: String,
    pub rule_order: i64,
}

/// What `resolve` reads from the process. Tests give their own.
pub(crate) struct Env {
    pub vars: Vec<(String, String)>,
    /// The uid that must own the machine file and the site catalog.
    pub machine_uid: u32,
    /// The current effective uid (a user file may be owned by it or by root).
    pub user_uid: u32,
}

impl Env {
    /// The real process environment. A variable with our prefix whose
    /// value is not UTF-8 is an error, never skipped.
    pub(crate) fn process() -> Result<Env, String> {
        let mut vars = Vec::new();
        for (k, v) in std::env::vars_os() {
            let Some(k) = k.to_str().map(str::to_string) else { continue };
            if !k.starts_with(ENV_PREFIX) && !["HOME", "TZDIR", "ProgramData", "APPDATA"].contains(&k.as_str()) { continue; }
            // (#1054) The unit tests of the crate never read the session
            // files of the machine or the SMARTWIRE_SESSION_* variables of
            // the shell that runs them: a developer setting must not change
            // a test result. A test that needs a source builds its own Env.
            if cfg!(test) && k.starts_with(ENV_PREFIX) { continue; }
            let v = v.into_string().map_err(|_| format!("the environment variable {k} is not valid UTF-8"))?;
            vars.push((k, v));
        }
        if cfg!(test) {
            vars.push((ENV_MACHINE_FILE.into(), String::new()));
            vars.push((ENV_USER_FILE.into(), String::new()));
        }
        Ok(Env { vars, machine_uid: 0, user_uid: current_uid() })
    }
    fn get(&self, k: &str) -> Option<&str> {
        self.vars.iter().find(|(n, _)| n == k).map(|(_, v)| v.as_str())
    }
}

#[cfg(unix)]
fn current_uid() -> u32 {
    extern "C" { fn geteuid() -> u32; }
    // SAFETY: geteuid has no arguments, cannot fail and touches no memory.
    unsafe { geteuid() }
}
#[cfg(not(unix))]
fn current_uid() -> u32 { 0 }

/// The one name function (contract section 3): trim, lower case, and `-`,
/// `.` and spaces become `_`. Every lookup uses it on both sides.
pub(crate) fn normalise(name: &str) -> String {
    name.trim().to_lowercase().chars().map(|c| if matches!(c, '-' | '.' | ' ') { '_' } else { c }).collect()
}

// ---------------------------------------------------------------- catalog

fn json_str(row: &Json, k: &str) -> Option<String> {
    match row.get(k) { Some(Json::Str(s)) => Some(s.clone()), _ => None }
}
fn json_num(row: &Json, k: &str) -> Option<f64> {
    match row.get(k) { Some(Json::Num(n)) => Some(*n), _ => None }
}

/// The load-time rules of contract section 2 and 9.1.2 to 9.1.4.
pub(crate) fn parse_catalog(src: &str, label: &str) -> Result<Vec<Row>, String> {
    let doc = Json::parse(src).map_err(|e| format!("cannot read the session catalog {label}: {e}"))?;
    let rows = match doc.get("settings") {
        Some(Json::Arr(a)) => a,
        _ => return Err(format!("the session catalog {label} has no 'settings' list")),
    };
    let mut out = Vec::with_capacity(rows.len());
    for (i, r) in rows.iter().enumerate() {
        let name = json_str(r, "name");
        let apply = json_str(r, "apply").filter(|a| a == "set" || a == "client");
        let order = json_num(r, "rule_order").filter(|n| n.fract() == 0.0);
        let active = match r.get("is_active") { Some(Json::Bool(b)) => Some(*b), _ => None };
        let aliases = match r.get("aliases") {
            None | Some(Json::Null) => Some(Vec::new()),
            Some(Json::Arr(a)) => a.iter().map(|x| match x { Json::Str(s) => Some(s.clone()), _ => None }).collect(),
            _ => None,
        };
        let (Some(name), Some(apply), Some(order), Some(active), Some(aliases)) = (name, apply, order, active, aliases) else {
            return Err(format!("the session catalog {label}: row {i} needs name, rule_order, apply \
                                ('set' or 'client') and is_active"));
        };
        let bad = |why: String| format!("the session catalog {label}: row '{name}': {why}");
        if apply == "client" && !CLIENT_SETTINGS.contains(&normalise(&name).as_str()) {
            return Err(format!("session setting '{name}': apply=client is not implemented by this driver \
                                (the session catalog {label})"));
        }
        let tpl = json_str(r, "sql_template");
        if apply == "set" && (tpl.is_some() || active) {
            let t = tpl.as_deref().unwrap_or("");
            if tpl.is_none() || t.matches("{value}").count() != 1 {
                return Err(bad("sql_template must contain {value} exactly once".into()));
            }
            let up = t.to_ascii_uppercase();
            if !(up.starts_with("SET ") || up.starts_with("ALTER SESSION SET ")) {
                return Err(bad("sql_template must start with SET or ALTER SESSION SET".into()));
            }
            if let Some(b) = TEMPLATE_BANNED.iter().find(|b| t.contains(*b)) {
                return Err(bad(format!("sql_template must not contain {b:?}")));
            }
        }
        let kind = json_str(r, "type").unwrap_or_default();
        let allowed: Vec<String> = match r.get("allowed") {
            Some(Json::Arr(a)) => a.iter().map(|x| match x { Json::Str(s) => s.clone(), other => format!("{other:?}") }).collect(),
            _ => Vec::new(),
        };
        if kind == "enum" {
            if let Some(a) = allowed.iter().find(|a| a.is_empty() || !a.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')) {
                return Err(bad(format!("allowed value {a:?} is not a plain word ([A-Za-z0-9_]+)")));
            }
        }
        let max_length = json_num(r, "max_length").filter(|n| *n >= 0.0).map(|n| n as usize);
        out.push(Row {
            rule_order: order as i64, name, aliases, apply, sql_template: tpl, kind, allowed,
            min: json_num(r, "min"), max: json_num(r, "max"), max_length, is_active: active,
            reason_excluded: json_str(r, "reason_excluded").unwrap_or_default(),
        });
    }
    Ok(out)
}

fn shipped() -> &'static [Row] {
    static ROWS: OnceLock<Vec<Row>> = OnceLock::new();
    // A broken shipped catalog is a build defect that a unit test catches.
    ROWS.get_or_init(|| parse_catalog(SHIPPED_JSON, SHIPPED_LABEL).expect("src/session-settings.json is invalid"))
}

/// Every normalised name and alias, mapped to its row. A site row replaces
/// a shipped row with the same normalised name (contract 9.9.6).
fn build_index(shipped: &[Row], site: &[Row]) -> Result<HashMap<String, Row>, String> {
    let mut by_name: Vec<Row> = Vec::new();
    for r in shipped.iter().chain(site) {
        let k = normalise(&r.name);
        match by_name.iter_mut().find(|x| normalise(&x.name) == k) {
            Some(slot) => *slot = r.clone(),
            None => by_name.push(r.clone()),
        }
    }
    let mut index: HashMap<String, Row> = HashMap::new();
    for r in by_name {
        let keys: Vec<String> = std::iter::once(&r.name).chain(&r.aliases).map(|n| normalise(n)).collect();
        for k in keys {
            if let Some(other) = index.get(&k) {
                if other.name != r.name {
                    return Err(format!("the session catalog: the name '{k}' is used by both '{}' and '{}'",
                                       other.name, r.name));
                }
            }
            index.insert(k, r.clone());
        }
    }
    Ok(index)
}

// ---------------------------------------------------------------- files

/// Open a session file or the site catalog, refuse a link (the file or its
/// folder), check owner and mode through the open file, and read it.
/// `Ok(None)` when the file does not exist. `trust` is "machine" or "user".
#[cfg(unix)]
fn read_checked(path: &str, kind: &str, trust: &str, env: &Env) -> Result<Option<String>, String> {
    use std::io::Read;
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
    // (#1054) Remove '.' and '..' first, and check and read the SAME
    // normalised path. Without it, "dir/link/../f.conf" passed the folder
    // check (the folder "dir/link/.." is no link), and the open then went
    // through the link.
    let norm = lexical_normal(path);
    let path = norm.as_str();
    let lst = match std::fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(format!("cannot read the {kind} session file {path}: {e}")),
    };
    if lst.file_type().is_symlink() {
        return Err(format!("the {kind} session file {path} is refused: it is a symbolic link, junction or reparse point"));
    }
    let folder = std::path::Path::new(path).parent().map(|p| p.to_path_buf()).unwrap_or_default();
    match std::fs::symlink_metadata(&folder) {
        Ok(m) if m.file_type().is_symlink() => return Err(format!(
            "the {kind} session file {path} is refused: its folder {} is a symbolic link, junction or reparse point",
            folder.display())),
        Ok(_) => {}
        Err(e) => return Err(format!("cannot read the folder of the {kind} session file {path}: {e}")),
    }
    let mut f = std::fs::OpenOptions::new().read(true).custom_flags(crate::extopen::flags::O_NOFOLLOW)
        .open(path).map_err(|e| format!("cannot read the {kind} session file {path}: {e}"))?;
    // The check and the read use the same open file. Where O_NOFOLLOW is 0
    // (some Linux CPUs), the device and inode compare refuses a file that
    // was swapped after the lstat.
    let st = f.metadata().map_err(|e| format!("cannot read the {kind} session file {path}: {e}"))?;
    if st.dev() != lst.dev() || st.ino() != lst.ino() {
        return Err(format!("the {kind} session file {path} is refused: it changed while the driver opened it"));
    }
    if !st.file_type().is_file() {
        return Err(format!("the {kind} session file {path} is refused: it is not a regular file"));
    }
    if st.mode() & 0o022 != 0 {
        return Err(format!("the {kind} session file {path} is refused: it is group-writable or world-writable"));
    }
    let ok = if trust == "machine" { st.uid() == env.machine_uid }
             else { st.uid() == env.user_uid || st.uid() == env.machine_uid };
    if !ok {
        return Err(format!("the {kind} session file {path} is refused: it is owned by uid {}, not {}",
                           st.uid(), if trust == "machine" { "root" } else { "the current user" }));
    }
    let mut text = String::new();
    f.read_to_string(&mut text).map_err(|e| format!("cannot read the {kind} session file {path}: {e}"))?;
    Ok(Some(text))
}

/// (#1054) An absolute path with no '.' and no '..' component, made from
/// the text alone (as Python's os.path.abspath does): '..' removes the
/// component before it. Root stays root. A relative path is refused by
/// the caller before this runs.
fn lexical_normal(path: &str) -> String {
    use std::path::Component;
    let mut out = std::path::PathBuf::new();
    for c in std::path::Path::new(path).components() {
        match c {
            Component::CurDir => {}
            Component::ParentDir => { if out.parent().is_some() { out.pop(); } }
            other => out.push(other.as_os_str()),
        }
    }
    out.to_string_lossy().into_owned()
}

/// (#1054, contract 4.1 and 9.5) Windows: refuse a reparse point (the
/// file or its folder), open the file, then check the owner and the DACL
/// of the OPEN file, and for a machine file also of its folder, through
/// advapi32 (see `winsec`). The check and the read use the same open
/// file. Before, the driver refused every session file on Windows.
#[cfg(windows)]
fn read_checked(path: &str, kind: &str, trust: &str, _env: &Env) -> Result<Option<String>, String> {
    use std::io::Read;
    use std::os::windows::fs::MetadataExt;
    use std::os::windows::io::AsRawHandle;
    const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
    let is_link = |m: &std::fs::Metadata| m.file_type().is_symlink() || m.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0;
    let lst = match std::fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(format!("cannot read the {kind} session file {path}: {e}")),
    };
    if is_link(&lst) {
        return Err(format!("the {kind} session file {path} is refused: it is a symbolic link, junction or reparse point"));
    }
    let folder = std::path::Path::new(path).parent().map(|p| p.to_path_buf()).unwrap_or_default();
    match std::fs::symlink_metadata(&folder) {
        Ok(m) if is_link(&m) => return Err(format!(
            "the {kind} session file {path} is refused: its folder {} is a symbolic link, junction or reparse point",
            folder.display())),
        Ok(_) => {}
        Err(e) => return Err(format!("cannot read the folder of the {kind} session file {path}: {e}")),
    }
    let mut f = std::fs::File::open(path).map_err(|e| format!("cannot read the {kind} session file {path}: {e}"))?;
    let st = f.metadata().map_err(|e| format!("cannot read the {kind} session file {path}: {e}"))?;
    if is_link(&st) {
        return Err(format!("the {kind} session file {path} is refused: the open file is a reparse point"));
    }
    if !st.file_type().is_file() {
        return Err(format!("the {kind} session file {path} is refused: it is not a regular file"));
    }
    let user_sid = if trust == "user" {
        Some(crate::winsec::sys::user_sid().map_err(|e| format!(
            "the {kind} session file {path} is refused: cannot read the current user: {e}"))?)
    } else { None };
    let mut targets = vec![(None, crate::winsec::sys::Target::Handle(f.as_raw_handle() as *mut _))];
    if trust == "machine" { targets.push((Some(folder.display().to_string()), crate::winsec::sys::Target::Path(&folder))); }
    for (label, target) in &targets {
        let (owner, aces) = crate::winsec::sys::security(target).map_err(|e| format!(
            "the {kind} session file {path} is refused: cannot read the security of {}: {e}",
            label.as_deref().unwrap_or(path)))?;
        if let Some(why) = crate::winsec::acl_verdict(trust, &owner, aces.as_deref(), user_sid.as_deref()) {
            return Err(format!("the {kind} session file {path} is refused: {}{why}",
                               label.as_ref().map(|l| format!("its folder {l}: ")).unwrap_or_default()));
        }
    }
    let mut text = String::new();
    f.read_to_string(&mut text).map_err(|e| format!("cannot read the {kind} session file {path}: {e}"))?;
    Ok(Some(text))
}

/// Another system (not Unix, not Windows): the driver cannot check the
/// file security, so it refuses a file that exists (fail closed) instead
/// of a use without the trust check. A missing file is not an error.
#[cfg(not(any(unix, windows)))]
fn read_checked(path: &str, kind: &str, _trust: &str, _env: &Env) -> Result<Option<String>, String> {
    match std::fs::symlink_metadata(path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(format!("cannot read the {kind} session file {path}: {e}")),
        Ok(_) => Err(format!("the {kind} session file {path} is refused: the Rust driver cannot check the \
                              file security on this system; use the environment variables \
                              SMARTWIRE_SESSION_<NAME> or ConnectOpts::session")),
    }
}

/// (machine file, user file); `None` for a file that is switched off or
/// has no base folder (contract 9.4). Never a relative path.
fn default_paths(env: &Env) -> Result<(Option<String>, Option<String>), String> {
    let (mut machine, mut user) = if cfg!(windows) {
        let pd = env.get("ProgramData").filter(|v| !v.is_empty());
        let ad = env.get("APPDATA").filter(|v| !v.is_empty());
        (pd.map(|b| format!("{b}\\SmartWire\\session.conf")), ad.map(|b| format!("{b}\\SmartWire\\session.conf")))
    } else {
        let home = env.get("HOME").filter(|v| !v.is_empty());
        (Some("/etc/smartwire/session.conf".to_string()), home.map(|h| format!("{}/.smartwire/session.conf", h.trim_end_matches('/'))))
    };
    if let Some(v) = env.get(ENV_MACHINE_FILE) { machine = Some(v.to_string()).filter(|v| !v.is_empty()); }
    if let Some(v) = env.get(ENV_USER_FILE) { user = Some(v.to_string()).filter(|v| !v.is_empty()); }
    for p in [&machine, &user].into_iter().flatten() {
        if !std::path::Path::new(p).is_absolute() {
            return Err(format!("the session file path {p:?} is not absolute"));
        }
    }
    Ok((machine, user))
}

fn section_matches(section: &str, host: &str, port: u16, database: &str) -> bool {
    let s = section.trim();
    // host:port/database; the host may hold ':' (IPv6), so the last
    // ":<digits>/" splits it, as the greedy pattern of the reference does.
    let mut best = None;
    for (i, _) in s.match_indices(':') {
        let rest = &s[i + 1..];
        let digits = rest.bytes().take_while(u8::is_ascii_digit).count();
        if digits > 0 && rest.as_bytes().get(digits) == Some(&b'/') && i > 0 && rest.len() > digits + 1 {
            best = Some((i, digits));
        }
    }
    let Some((i, digits)) = best else { return false };
    let (h, p, d) = (&s[..i], &s[i + 1..i + 1 + digits], &s[i + 2 + digits..]);
    h.eq_ignore_ascii_case(host) && p.parse::<u32>().ok() == Some(port as u32) && d.eq_ignore_ascii_case(database)
}

type Section = (String, Vec<(String, String)>);

/// The INI text of one file: `[default]` first, then the section of this
/// target. Each section is its own source (contract 9.2).
fn parse_file(text: &str, path: &str, kind: &str, host: &str, port: u16, database: &str)
    -> Result<Vec<Section>, String> {
    let mut sections: Vec<(String, usize, Vec<(String, String)>)> = Vec::new();
    for (n, raw) in text.lines().enumerate() {
        let line = raw.trim();
        let n = n + 1;
        if line.is_empty() || line.starts_with('#') || line.starts_with(';') { continue; }
        if let Some(h) = line.strip_prefix('[') {
            let Some(h) = h.strip_suffix(']') else {
                return Err(format!("cannot parse the {kind} session file {path}: line {n}: not 'key = value'"));
            };
            if sections.iter().any(|(s, _, _)| s == h) {
                return Err(format!("cannot parse the {kind} session file {path}: line {n}: section '{h}' \
                                    is given twice"));
            }
            sections.push((h.to_string(), n, Vec::new()));
            continue;
        }
        let Some((k, v)) = line.split_once('=') else {
            return Err(format!("cannot parse the {kind} session file {path}: line {n}: not 'key = value'"));
        };
        let Some(sec) = sections.last_mut() else {
            return Err(format!("cannot parse the {kind} session file {path}: line {n}: no [section] header before it"));
        };
        let k = k.trim().to_lowercase();
        if k.is_empty() {
            return Err(format!("cannot parse the {kind} session file {path}: line {n}: not 'key = value'"));
        }
        if sec.2.iter().any(|(x, _)| *x == k) {
            return Err(format!("cannot parse the {kind} session file {path}: line {n}: key '{k}' is given \
                                twice in section [{}]", sec.0));
        }
        sec.2.push((k, v.trim().to_string()));
    }
    let mut out: Vec<Section> = sections.iter().filter(|(s, _, _)| s.trim().eq_ignore_ascii_case("default"))
        .map(|(s, _, v)| (s.clone(), v.clone())).collect();
    let targets: Vec<_> = sections.iter().filter(|(s, _, _)| section_matches(s, host, port, database)).collect();
    if targets.len() > 1 {
        return Err(format!("the {kind} session file {path}: sections [{}] (line {}) and [{}] (line {}) both match \
                            this connection", targets[0].0, targets[0].1, targets[1].0, targets[1].1));
    }
    out.extend(targets.into_iter().map(|(s, _, v)| (s.clone(), v.clone())));
    Ok(out)
}

// ---------------------------------------------------------------- values

/// {lower-case name: canonical name} of the client time zone database,
/// once per process (contract 9.8). Empty when the client has none.
fn zones(tzdir: Option<&str>) -> &'static HashMap<String, String> {
    static ZONES: OnceLock<HashMap<String, String>> = OnceLock::new();
    ZONES.get_or_init(|| {
        let root = tzdir.filter(|d| !d.is_empty()).unwrap_or("/usr/share/zoneinfo").to_string();
        let mut out = HashMap::new();
        walk_zones(std::path::Path::new(&root), "", &mut out);
        out
    })
}

fn walk_zones(dir: &std::path::Path, prefix: &str, out: &mut HashMap<String, String>) {
    let Ok(rd) = std::fs::read_dir(dir) else { return };
    for e in rd.flatten() {
        let Some(name) = e.file_name().to_str().map(str::to_string) else { continue };
        let rel = if prefix.is_empty() { name.clone() } else { format!("{prefix}/{name}") };
        let Ok(ft) = e.file_type() else { continue };
        if ft.is_dir() {
            // The same set as Python's zoneinfo.available_timezones().
            if prefix.is_empty() && (name == "right" || name == "posix") { continue; }
            walk_zones(&e.path(), &rel, out);
        } else if name != "posixrules" && name != "localtime" {
            let mut magic = [0u8; 4];
            let ok = std::fs::File::open(e.path()).and_then(|mut f| { use std::io::Read; f.read_exact(&mut magic) }).is_ok();
            if ok && &magic == b"TZif" { out.insert(rel.to_lowercase(), rel); }
        }
    }
}

fn is_offset(text: &str) -> bool {
    // (?i)(^[+\-0-9])|((^|/)(gmt|utc|ut|uct)[+\-]?[0-9])|[+]
    let t = text.to_lowercase();
    if t.starts_with(|c: char| c == '+' || c == '-' || c.is_ascii_digit()) || t.contains('+') { return true; }
    for part in t.split('/') {
        for w in ["gmt", "utc", "uct", "ut"] {
            if let Some(rest) = part.strip_prefix(w) {
                let rest = rest.strip_prefix(['+', '-']).unwrap_or(rest);
                if rest.starts_with(|c: char| c.is_ascii_digit()) { return true; }
            }
        }
    }
    false
}

fn fmt_bound(v: f64) -> String {
    if v.fract() == 0.0 && v.abs() < 1e15 { format!("{}", v as i64) } else { format!("{v}") }
}

/// (contract 9.9.5) Integer digits when integral and below 1e15, else the
/// scientific form of the shortest round-trip digits: 1e15, 1.5e20, 1e-7.
pub(crate) fn number_literal(v: f64) -> String {
    if v.fract() == 0.0 && v.abs() < 1e15 { return format!("{}", v as i64); }
    format!("{v:e}")
}

fn is_int_text(t: &str) -> bool {
    let d = t.strip_prefix(['+', '-']).unwrap_or(t);
    !d.is_empty() && d.bytes().all(|b| b.is_ascii_digit())
}

fn is_number_text(t: &str) -> bool {
    // [+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?
    let b = t.as_bytes();
    let mut i = if matches!(b.first(), Some(b'+' | b'-')) { 1 } else { 0 };
    let int_digits = b[i..].iter().take_while(|c| c.is_ascii_digit()).count();
    i += int_digits;
    let mut frac_digits = 0;
    if b.get(i) == Some(&b'.') {
        i += 1;
        frac_digits = b[i..].iter().take_while(|c| c.is_ascii_digit()).count();
        i += frac_digits;
    }
    if int_digits == 0 && frac_digits == 0 { return false; }
    if matches!(b.get(i), Some(b'e' | b'E')) {
        i += 1;
        if matches!(b.get(i), Some(b'+' | b'-')) { i += 1; }
        let e = b[i..].iter().take_while(|c| c.is_ascii_digit()).count();
        if e == 0 { return false; }
        i += e;
    }
    i == b.len()
}

/// Check the value against the row; return (checked value, SQL literal).
/// The literal is built from the checked value only (contract section 5).
pub(crate) fn to_literal(row: &Row, value: &str, source: &str, tzdir: Option<&str>) -> Result<(String, String), String> {
    let name = &row.name;
    let bad = |why: String| format!("session setting '{name}': {why} (from {source})");
    let text = if row.kind == "string" { value } else { value.trim() };
    let range = |n: f64| -> Result<(), String> {
        if let Some(lo) = row.min { if n < lo { return Err(bad(format!("{} is less than the minimum {}", fmt_bound(n), fmt_bound(lo)))); } }
        if let Some(hi) = row.max { if n > hi { return Err(bad(format!("{} is more than the maximum {}", fmt_bound(n), fmt_bound(hi)))); } }
        Ok(())
    };
    match row.kind.as_str() {
        "bool" => match text.to_lowercase().as_str() {
            "true" | "on" | "1" | "yes" => Ok(("true".into(), "TRUE".into())),
            "false" | "off" | "0" | "no" => Ok(("false".into(), "FALSE".into())),
            _ => Err(bad(format!("{value:?} is not true/false/on/off/1/0/yes/no"))),
        },
        "int" | "number" if text.chars().count() > 64 =>
            Err(bad(format!("{} characters is too long for a number", text.chars().count()))),
        "int" => {
            if !is_int_text(text) { return Err(bad(format!("{value:?} is not a decimal integer"))); }
            let n: i64 = text.parse().map_err(|_| bad(format!("{value:?} does not fit in a 64-bit integer")))?;
            range(n as f64)?;
            Ok((n.to_string(), n.to_string()))
        }
        "number" => {
            if !is_number_text(text) { return Err(bad(format!("{value:?} is not a decimal number"))); }
            let n: f64 = text.parse().unwrap_or(f64::NAN);
            if !n.is_finite() { return Err(bad(format!("{value:?} is not a finite number"))); }
            range(n)?;
            Ok((number_literal(n), number_literal(n)))
        }
        "enum" => row.allowed.iter().find(|a| a.eq_ignore_ascii_case(text))
            .map(|a| (a.to_uppercase(), a.to_uppercase()))
            .ok_or_else(|| bad(format!("{value:?} is not one of {}", row.allowed.join(", ")))),
        "string" => {
            if let Some(c) = text.chars().find(|c| !(' '..='~').contains(c)) {
                return Err(bad(format!("only printable ASCII (0x20..0x7E) is accepted, not {c:?}")));
            }
            if let Some(max) = row.max_length {
                if text.len() > max { return Err(bad(format!("{} characters is more than the maximum {max}", text.len()))); }
            }
            Ok((text.to_string(), format!("'{}'", text.replace('\'', "''"))))
        }
        "timezone" => {
            if is_offset(text) {
                return Err(bad(format!("{value:?} is an offset; give an IANA zone name such as Europe/Warsaw")));
            }
            let canonical = match text.to_lowercase().as_str() {
                "utc" => "UTC".to_string(),
                "etc/utc" => "Etc/UTC".to_string(),
                low => {
                    let z = zones(tzdir);
                    match z.get(low) {
                        Some(c) => c.clone(),
                        None => return Err(bad(format!("{value:?} is not a time zone name that this client knows{}",
                            if z.is_empty() { " (the client has no time zone database: install the tzdata package \
                                               or set TZDIR)" } else { "" }))),
                    }
                }
            };
            // The zone names hold only [A-Za-z0-9/_+-]; the quote check of
            // the reference is not needed, but the literal doubles quotes
            // in the same way as a string.
            Ok((canonical.clone(), format!("'{}'", canonical.replace('\'', "''"))))
        }
        other => Err(bad(format!("the catalog type {other:?} is not supported by this driver"))),
    }
}

// ---------------------------------------------------------------- resolve

/// The settings of one connection after precedence (contract section 4),
/// in `rule_order`. Every bad name, value or file is an error.
pub(crate) fn resolve(host: &str, port: u16, database: &str, session: &[(String, String)], env: &Env)
    -> Result<Vec<Resolved>, String> {
    let site = match env.get(ENV_CATALOG).filter(|p| !p.is_empty()) {
        Some(p) => {
            let label = format!("named by {ENV_CATALOG} {p}");
            // (9.1.1, 9.9.1) The same trust as the machine file, on every connect.
            let text = read_checked(p, "site catalog", "machine", env)?
                .ok_or_else(|| format!("cannot read the session catalog {label}: the file does not exist"))?;
            parse_catalog(&text, &label)?
        }
        None => Vec::new(),
    };
    let index = build_index(shipped(), &site)?;
    let (machine, user) = default_paths(env)?;
    let mut sources: Vec<(String, Vec<(String, String)>)> = Vec::new();
    for (path, kind) in [(machine, "machine"), (user, "user")] {
        let Some(path) = path else { continue };
        if let Some(text) = read_checked(&path, kind, kind, env)? {
            for (sec, values) in parse_file(&text, &path, kind, host, port, database)? {
                sources.push((format!("{kind} file {path} [{sec}]"), values));
            }
        }
    }
    let env_values: Vec<(String, String)> = env.vars.iter()
        .filter(|(k, _)| k.starts_with(ENV_PREFIX) && ![ENV_CATALOG, ENV_MACHINE_FILE, ENV_USER_FILE].contains(&k.as_str()))
        .map(|(k, v)| (k[ENV_PREFIX.len()..].to_string(), v.clone())).collect();
    sources.push((format!("environment {ENV_PREFIX}*"), env_values));
    sources.push(("ConnectOpts::session".to_string(), session.to_vec()));

    let mut chosen: Vec<(Row, String, String)> = Vec::new();
    for (source, values) in &sources {
        let mut seen: HashMap<String, &str> = HashMap::new();
        for (name, value) in values {
            let row = index.get(&normalise(name))
                .ok_or_else(|| format!("unknown session setting '{name}' (from {source})"))?;
            if !row.is_active {
                return Err(format!("session setting '{name}' is not enabled: {} (from {source})", row.reason_excluded));
            }
            let key = normalise(&row.name);
            if let Some(first) = seen.get(&key) {
                return Err(format!("session setting '{}' is given twice in {source} (as '{first}' and '{name}')", row.name));
            }
            seen.insert(key.clone(), name);
            match chosen.iter_mut().find(|(r, _, _)| normalise(&r.name) == key) {
                Some(slot) => *slot = (row.clone(), value.clone(), source.clone()),
                None => chosen.push((row.clone(), value.clone(), source.clone())),
            }
        }
    }
    let tzdir = env.get("TZDIR");
    let mut out = Vec::with_capacity(chosen.len());
    for (row, value, source) in chosen {
        let (checked, literal) = to_literal(&row, &value, &source, tzdir)?;
        let sql = (row.apply == "set").then(|| row.sql_template.as_deref().unwrap_or("").replacen("{value}", &literal, 1));
        out.push(Resolved { name: row.name.clone(), apply: row.apply.clone(), sql, value: checked, source, rule_order: row.rule_order });
    }
    out.sort_by_key(|r| r.rule_order);
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn env(vars: &[(&str, &str)]) -> Env {
        let mut v: Vec<(String, String)> = vars.iter().map(|(a, b)| (a.to_string(), b.to_string())).collect();
        // No real machine or user file in a test unless the test names one.
        if !vars.iter().any(|(k, _)| *k == ENV_MACHINE_FILE) { v.push((ENV_MACHINE_FILE.into(), String::new())); }
        if !vars.iter().any(|(k, _)| *k == ENV_USER_FILE) { v.push((ENV_USER_FILE.into(), String::new())); }
        Env { vars: v, machine_uid: current_uid(), user_uid: current_uid() }
    }
    fn conn(pairs: &[(&str, &str)]) -> Vec<(String, String)> {
        pairs.iter().map(|(a, b)| (a.to_string(), b.to_string())).collect()
    }
    fn res(e: &Env, s: &[(&str, &str)]) -> Result<Vec<Resolved>, String> { resolve("nps1", 5480, "SALES", &conn(s), e) }
    fn sqls(r: &[Resolved]) -> Vec<String> { r.iter().filter_map(|x| x.sql.clone()).collect() }

    struct TmpDir(std::path::PathBuf);
    impl TmpDir {
        fn new(tag: &str) -> TmpDir {
            use std::sync::atomic::{AtomicUsize, Ordering};
            static N: AtomicUsize = AtomicUsize::new(0);
            let p = std::env::temp_dir().join(format!("sw980-{tag}-{}-{}", std::process::id(), N.fetch_add(1, Ordering::SeqCst)));
            std::fs::create_dir_all(&p).unwrap();
            TmpDir(p)
        }
        fn file(&self, name: &str, text: &str, mode: u32) -> String {
            let p = self.0.join(name);
            std::fs::write(&p, text).unwrap();
            #[cfg(unix)]
            { use std::os::unix::fs::PermissionsExt; std::fs::set_permissions(&p, std::fs::Permissions::from_mode(mode)).unwrap(); }
            let _ = mode;
            p.to_str().unwrap().to_string()
        }
    }
    impl Drop for TmpDir { fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.0); } }

    /// The copy in this crate must equal the shared catalog.
    #[test]
    fn catalog_copy_equals_the_source_980() {
        let src = concat!(env!("CARGO_MANIFEST_DIR"), "/../session-settings.json");
        // (#1054) Outside the repository (a crate from a registry) the
        // shared catalog does not exist: skip with a clear message. In the
        // repository a missing catalog is still a failure.
        let in_repo = std::path::Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/../../.git")).exists();
        if !in_repo {
            eprintln!("SKIPPED catalog_copy_equals_the_source_980: not in the smartwire repository, so {src} cannot be compared");
            return;
        }
        let other = std::fs::read_to_string(src).expect("the shared catalog must be readable from the repo");
        assert_eq!(other, SHIPPED_JSON, "src/session-settings.json differs from {src}");
        assert!(shipped().len() > 10);
    }

    /// Precedence: machine < user < environment < connection, and the
    /// target section wins over [default] in the same file.
    // Unix only: this test writes the machine file as the test user. On
    // Windows the driver refuses a machine file in a folder that this user
    // can write (S-1-5-... may write or change it), and that is the rule, so
    // an ordinary user cannot build a trusted machine file in a temp folder.
    #[cfg(unix)]
    #[test]
    fn precedence_of_the_sources_980() {
        let t = TmpDir::new("prec");
        let m = t.file("machine.conf", "[default]\npriority = LOW\nclient_user_id = m\ninlist_threshold = 5\n\
                                         [NPS1:5480/sales]\npriority = NORMAL\n", 0o644);
        let u = t.file("user.conf", "# comment\n; other comment\n[default]\nclient_user_id = u\nserializable = on\n", 0o600);
        let e = env(&[(ENV_MACHINE_FILE, &m), (ENV_USER_FILE, &u),
                      ("SMARTWIRE_SESSION_SERIALIZABLE", "off"), ("SMARTWIRE_SESSION_INLIST-THRESHOLD", "7")]);
        let r = res(&e, &[("Inlist.Threshold", "9")]).unwrap();
        let got: Vec<(&str, &str, &str)> = r.iter().map(|x| (x.name.as_str(), x.value.as_str(), x.source.as_str())).collect();
        assert!(got.contains(&("priority", "NORMAL", &*format!("machine file {m} [NPS1:5480/sales]"))), "{got:?}");
        assert!(got.contains(&("client_user_id", "u", &*format!("user file {u} [default]"))), "{got:?}");
        assert!(got.contains(&("serializable", "false", "environment SMARTWIRE_SESSION_*")), "{got:?}");
        assert!(got.contains(&("inlist_threshold", "9", "ConnectOpts::session")), "{got:?}");
        // rule_order decides the statement order.
        assert_eq!(sqls(&r), vec!["SET CLIENT_USER_ID TO 'u'", "ALTER SESSION SET PRIORITY TO NORMAL",
                                  "SET INLIST_THRESHOLD TO 9", "SET SERIALIZABLE TO FALSE"]);
        // No setting given: nothing to run (no extra round trip).
        assert!(res(&env(&[]), &[]).unwrap().is_empty());
    }

    /// Every type: good values, bad values and limits.
    #[test]
    fn every_type_good_bad_and_limits_980() {
        let e = env(&[]);
        let one = |n: &str, v: &str| res(&e, &[(n, v)]).map(|r| r[0].sql.clone().unwrap_or_else(|| r[0].value.clone()));
        for (v, want) in [("ON", "TRUE"), ("yes", "TRUE"), ("1", "TRUE"), ("off", "FALSE"), ("No", "FALSE"), ("0", "FALSE")] {
            assert_eq!(one("serializable", v).unwrap(), format!("SET SERIALIZABLE TO {want}"));
        }
        assert!(one("serializable", "maybe").unwrap_err().contains("is not true/false"));
        assert_eq!(one("inlist_threshold", "+2").unwrap(), "SET INLIST_THRESHOLD TO 2");
        assert!(one("inlist_threshold", "1").unwrap_err().contains("less than the minimum 2"));
        assert!(one("inlist_threshold", "2147483648").unwrap_err().contains("more than the maximum 2147483647"));
        assert!(one("inlist_threshold", "1.5").unwrap_err().contains("not a decimal integer"));
        assert!(one("inlist_threshold", "99999999999999999999").unwrap_err().contains("64-bit"));
        assert!(one("inlist_threshold", &"1".repeat(65)).unwrap_err().contains("too long"));
        for (v, want) in [("1000", "1000"), ("1500.0", "1500"), ("1e15", "1e15"), ("1.5e20", "1.5e20"), (" 2500.5 ", "2.5005e3")] {
            assert_eq!(one("factrel_size_threshold", v).unwrap(), format!("SET FACTREL_SIZE_THRESHOLD TO {want}"), "{v}");
        }
        assert!(one("factrel_size_threshold", "999").unwrap_err().contains("less than the minimum 1000"));
        assert!(one("factrel_size_threshold", "1e999").unwrap_err().contains("not a finite number"));
        assert!(one("factrel_size_threshold", "0x10").unwrap_err().contains("not a decimal number"));
        assert!(one("factrel_size_threshold", "nan").unwrap_err().contains("not a decimal number"));
        assert_eq!(one("priority", "high").unwrap(), "ALTER SESSION SET PRIORITY TO HIGH");
        assert!(one("priority", "urgent").unwrap_err().contains("is not one of LOW, NORMAL, HIGH, CRITICAL"));
        assert_eq!(one("client_name", "O'Brien app").unwrap(), "SET CLIENT_APPLICATION_NAME TO 'O''Brien app'");
        assert!(one("client_name", "caf\u{e9}").unwrap_err().contains("printable ASCII"));
        assert!(one("client_name", "a\nb").unwrap_err().contains("printable ASCII"));
        assert!(one("client_name", &"x".repeat(513)).unwrap_err().contains("more than the maximum 512"));
        assert_eq!(one("query_timeout", "30").unwrap(), "30");
        assert!(one("query_timeout", "-1").unwrap_err().contains("less than the minimum 0"));
        assert_eq!(one("timezone", "utc").unwrap(), "SET TIME ZONE 'UTC'");
        assert_eq!(one("time_zone", "ETC/utc").unwrap(), "SET TIME ZONE 'Etc/UTC'");
        for off in ["+05:30", "-3", "GMT+2", "Etc/GMT-5", "UTC+1", "5"] {
            assert!(one("time_zone", off).unwrap_err().contains("is an offset"), "{off}");
        }
    }

    /// The time zone check uses the client zone database and sends the
    /// canonical spelling. The database here is a test folder (TZDIR).
    #[test]
    fn time_zone_names_come_from_the_zone_database_980() {
        let z = zones(Some("/usr/share/zoneinfo"));
        if z.is_empty() {
            eprintln!("no zone database at /usr/share/zoneinfo; the unknown-name case still runs");
        } else {
            let e = env(&[]);
            let r = res(&e, &[("time_zone", "europe/warsaw")]).unwrap();
            assert_eq!(sqls(&r), vec!["SET TIME ZONE 'Europe/Warsaw'"]);
        }
        let e = env(&[]);
        assert!(res(&e, &[("time_zone", "Mars/Olympus")]).unwrap_err().contains("not a time zone name"));
    }

    /// An unknown name and an inactive row each give the error with the
    /// reason; a name given twice in one source is an error.
    #[test]
    fn unknown_inactive_and_twice_980() {
        let e = env(&[]);
        let err = res(&e, &[("no_such", "1")]).unwrap_err();
        assert_eq!(err, "unknown session setting 'no_such' (from ConnectOpts::session)");
        let err = res(&e, &[("datestyle", "ISO")]).unwrap_err();
        assert!(err.starts_with("session setting 'datestyle' is not enabled: ") && err.ends_with("(from ConnectOpts::session)"), "{err}");
        let err = res(&e, &[("timezone", "UTC"), ("time_zone", "UTC")]).unwrap_err();
        assert_eq!(err, "session setting 'time_zone' is given twice in ConnectOpts::session (as 'timezone' and 'time_zone')");
        let e2 = env(&[("SMARTWIRE_SESSION_NO_SUCH", "1")]);
        assert!(res(&e2, &[]).unwrap_err().contains("(from environment SMARTWIRE_SESSION_*)"));
    }

    /// Quoting: an injection attempt gives one literal; the statement never
    /// holds DROP outside the quotes.
    #[test]
    fn quoting_keeps_a_value_in_one_literal_980() {
        let e = env(&[]);
        let r = res(&e, &[("client_application_name", "x'; DROP TABLE t; --")]).unwrap();
        let sql = r[0].sql.clone().unwrap();
        assert_eq!(sql, "SET CLIENT_APPLICATION_NAME TO 'x''; DROP TABLE t; --'");
        let outside: String = sql.split('\'').step_by(2).collect();
        assert!(!outside.contains("DROP"), "{outside}");
    }

    /// A site catalog row switches a shipped row off, and another adds a
    /// new row: the behaviour changes with no code change.
    #[cfg(unix)]
    #[test]
    fn site_catalog_switches_off_and_adds_rows_980() {
        let t = TmpDir::new("site");
        let cat = t.file("site.json", r#"{"settings": [
            {"rule_order": 60, "name": "priority", "apply": "set", "type": "enum", "is_active": false,
             "sql_template": "ALTER SESSION SET PRIORITY TO {value}", "allowed": ["LOW"], "reason_excluded": "site policy"},
            {"rule_order": 500, "name": "site_flag", "apply": "set", "type": "bool", "is_active": true,
             "sql_template": "SET SITE_FLAG TO {value}", "aliases": ["sf"]}]}"#, 0o644);
        let e = env(&[(ENV_CATALOG, &cat)]);
        assert!(res(&e, &[("priority", "LOW")]).unwrap_err().contains("is not enabled: site policy"));
        assert_eq!(sqls(&res(&e, &[("SF", "yes")]).unwrap()), vec!["SET SITE_FLAG TO TRUE"]);
        // Without the site catalog the shipped rows apply again.
        assert!(res(&env(&[]), &[("site_flag", "1")]).unwrap_err().contains("unknown session setting"));
        // A missing site catalog is an error, never ignored.
        let e = env(&[(ENV_CATALOG, "/nonexistent/sw980.json")]);
        assert!(res(&e, &[]).unwrap_err().contains("does not exist"));
    }

    /// The load-time rules of a catalog (contract 9.1.2 to 9.1.5).
    #[test]
    fn catalog_rows_are_checked_at_load_980() {
        let row = |extra: &str| format!(r#"{{"settings": [{{"rule_order": 1, "name": "x", "apply": "set",
            "type": "enum", "is_active": true, {extra}}}]}}"#);
        let e = |extra: &str| parse_catalog(&row(extra), "t").unwrap_err();
        assert!(e(r#""sql_template": "SET X TO 1""#).contains("{value} exactly once"));
        assert!(e(r#""sql_template": "SELECT {value}""#).contains("must start with SET"));
        assert!(e(r#""sql_template": "SET X TO {value}; DROP""#).contains("must not contain \";\""));
        assert!(e(r#""sql_template": "SET X TO {value} -- c""#).contains("must not contain \"--\""));
        assert!(e(r#""sql_template": "SET X TO {value}", "allowed": ["A B"]"#).contains("not a plain word"));
        let client = r#"{"settings": [{"rule_order": 1, "name": "fetch_size", "apply": "client", "type": "int", "is_active": true}]}"#;
        assert!(parse_catalog(client, "t").unwrap_err().contains("apply=client is not implemented by this driver"));
        let a = parse_catalog(r#"{"settings": [{"rule_order": 1, "name": "a", "apply": "set", "type": "bool",
            "is_active": true, "sql_template": "SET A TO {value}", "aliases": ["time-zone"]}]}"#, "t").unwrap();
        assert!(build_index(shipped(), &a).unwrap_err().contains("the name 'time_zone' is used by both"));
    }

    /// File checks: a group- or world-writable file, a file of another
    /// owner and a symbolic link are refused; a bad line names its number;
    /// two sections for one target are an error.
    #[cfg(unix)]
    #[test]
    fn session_files_are_checked_980() {
        let t = TmpDir::new("files");
        let ww = t.file("ww.conf", "[default]\npriority = LOW\n", 0o666);
        assert!(res(&env(&[(ENV_USER_FILE, &ww)]), &[]).unwrap_err().contains("group-writable or world-writable"));
        let ok = t.file("ok.conf", "[default]\npriority = LOW\n", 0o644);
        let mut e = env(&[(ENV_MACHINE_FILE, &ok)]);
        e.machine_uid = current_uid().wrapping_add(1);
        assert!(res(&e, &[]).unwrap_err().contains("is owned by uid"));
        let link = t.0.join("link.conf");
        std::os::unix::fs::symlink(&ok, &link).unwrap();
        assert!(res(&env(&[(ENV_USER_FILE, link.to_str().unwrap())]), &[]).unwrap_err().contains("symbolic link"));
        let bad = t.file("bad.conf", "[default]\npriority LOW\n", 0o644);
        assert!(res(&env(&[(ENV_USER_FILE, &bad)]), &[]).unwrap_err().contains("line 2: not 'key = value'"));
        let nohdr = t.file("nohdr.conf", "priority = LOW\n", 0o644);
        assert!(res(&env(&[(ENV_USER_FILE, &nohdr)]), &[]).unwrap_err().contains("line 1: no [section] header"));
        let two = t.file("two.conf", "[nps1:5480/SALES]\npriority = LOW\n[NPS1:5480/sales]\npriority = HIGH\n", 0o644);
        let err = res(&env(&[(ENV_USER_FILE, &two)]), &[]).unwrap_err();
        assert!(err.contains("(line 1)") && err.contains("(line 3)") && err.contains("both match"), "{err}");
        // (#1054) A '..' after a folder link cannot get past the folder
        // check: the driver checks and reads the normalised path.
        std::fs::create_dir_all(t.0.join("real/sub")).unwrap();
        let inner = t.0.join("real/up.conf");
        std::fs::write(&inner, "[default]\npriority = LOW\n").unwrap();
        std::os::unix::fs::symlink(t.0.join("real/sub"), t.0.join("dirlink")).unwrap();
        let via_link = format!("{}/dirlink/../up.conf", t.0.display());
        assert!(res(&env(&[(ENV_USER_FILE, &via_link)]), &[]).unwrap().is_empty(),
                "the file behind the folder link must not be read");
        let direct = format!("{}/real/./sub/../up.conf", t.0.display());
        assert_eq!(sqls(&res(&env(&[(ENV_USER_FILE, &direct)]), &[]).unwrap()), vec!["ALTER SESSION SET PRIORITY TO LOW"]);
        assert_eq!(lexical_normal("/a/./b/../c"), "/a/c");
        assert_eq!(lexical_normal("/../x"), "/x");
        // A missing file is not an error; a relative path is.
        assert!(res(&env(&[(ENV_USER_FILE, "/nonexistent/sw980.conf")]), &[]).unwrap().is_empty());
        assert!(res(&env(&[(ENV_USER_FILE, "rel/session.conf")]), &[]).unwrap_err().contains("not absolute"));
        // Each section is its own source: an alias in [default] and the name
        // in the target section is not "given twice"; the target wins.
        let sec = t.file("sec.conf", "[default]\ntimezone = UTC\n[nps1:5480/sales]\ntime_zone = Etc/UTC\n", 0o644);
        assert_eq!(sqls(&res(&env(&[(ENV_USER_FILE, &sec)]), &[]).unwrap()), vec!["SET TIME ZONE 'Etc/UTC'"]);
    }

    /// (#1054) A unit test never reads a SMARTWIRE_SESSION_* variable of
    /// the shell, or the session files of the machine and the user.
    #[test]
    fn unit_tests_ignore_the_real_sources_1054() {
        std::env::set_var("SMARTWIRE_SESSION_PRIORITY", "LOW");
        let e = Env::process().unwrap();
        std::env::remove_var("SMARTWIRE_SESSION_PRIORITY");
        assert!(e.get("SMARTWIRE_SESSION_PRIORITY").is_none());
        assert_eq!((e.get(ENV_MACHINE_FILE), e.get(ENV_USER_FILE)), (Some(""), Some("")));
        assert!(resolve("nps1", 5480, "SALES", &[], &e).unwrap().is_empty());
    }

    #[test]
    fn section_names_match_the_target_980() {
        assert!(section_matches("NPS1:5480/sales", "nps1", 5480, "SALES"));
        assert!(section_matches(" ::1:5480/db ", "::1", 5480, "DB"));
        assert!(!section_matches("nps1:5481/sales", "nps1", 5480, "SALES"));
        assert!(!section_matches("nps1/sales", "nps1", 5480, "SALES"));
        assert!(!section_matches("default", "nps1", 5480, "SALES"));
    }
}
