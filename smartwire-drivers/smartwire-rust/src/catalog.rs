//! (#1013) The catalog API and the DDL reconstruction.
//!
//! Every catalog query and every DDL rule is DATA: the crate embeds a
//! byte-equal copy of the shared file `smartwire-drivers/catalog-queries.json`
//! (`src/catalog-queries.json`), and this module is only its reader. There
//! is no catalog SQL in the code. A query or DDL change is a change of that
//! file. The reference reader is `packaging/catalog_queries.py`.
//!
//! Rules of the reader (the `_about` texts of the file are the contract):
//!
//! - For a key, the reader takes the first row in `rule_order` that is
//!   active and whose version range holds the server version.
//! - A `value`, `like` or `int` parameter goes through the driver's bound
//!   parameter path ([`Connection::query_params`]). An `identifier`
//!   parameter becomes a quoted identifier (`"` doubled). A NUL byte or an
//!   empty identifier is refused before anything is sent.
//! - Names are given as NPS stores them: an unquoted name is upper case.
//! - A failed read is an error. A lookup of one object that finds no row
//!   is an error ("no such object"), never an empty answer.
//!
//! ```no_run
//! # use smartwire_rs::{Connection, ConnectOpts};
//! # let mut conn = Connection::connect(&ConnectOpts::new("h", "d", "u", "p")).unwrap();
//! let mut cat = conn.catalog();
//! for t in cat.tables(None, Some("ADMIN"), None).unwrap().iter() {
//!     println!("{:?}", t.get("tablename"));
//! }
//! for stmt in cat.ddl_table(None, "ADMIN", "CUSTOMERS").unwrap() {
//!     println!("{stmt}");
//! }
//! ```

use std::sync::OnceLock;

use crate::conn::{Connection, Error, Result, Value};
use crate::sqlstate::Json;

const CATALOG_JSON: &str = include_str!("catalog-queries.json");

pub(crate) fn doc() -> Result<&'static Json> {
    static DOC: OnceLock<std::result::Result<Json, String>> = OnceLock::new();
    DOC.get_or_init(|| Json::parse(CATALOG_JSON)).as_ref()
        .map_err(|e| Error::new(format!("catalog: the embedded catalog-queries.json is not valid: {e}")))
}

fn err(msg: impl Into<String>) -> Error { Error::new(format!("catalog: {}", msg.into())) }

// ---- small readers of the JSON data ----------------------------------------

fn jstr<'a>(j: &'a Json, k: &str) -> Option<&'a str> {
    match j.get(k) { Some(Json::Str(s)) => Some(s), _ => None }
}
fn jbool(j: &Json, k: &str) -> bool { matches!(j.get(k), Some(Json::Bool(true))) }
fn jarr<'a>(j: &'a Json, k: &str) -> &'a [Json] {
    match j.get(k) { Some(Json::Arr(a)) => a, _ => &[] }
}
fn jobj<'a>(j: &'a Json, k: &str) -> &'a [(String, Json)] {
    match j.get(k) { Some(Json::Obj(m)) => m, _ => &[] }
}
/// The default of a parameter as text: a text, or a whole number.
fn jdefault(p: &Json) -> Option<String> {
    match p.get("default") {
        Some(Json::Str(s)) => Some(s.clone()),
        Some(Json::Num(n)) => Some(format!("{}", *n as i64)),
        _ => None,
    }
}

/// `Release 7.2.1.11-P2 [Build 7]` or `11.2.1.10` gives `[11, 2, 1, 10]`.
pub fn parse_version(text: &str) -> Result<Vec<u32>> {
    let tail = text.rsplit("Release").next().unwrap_or(text);
    let start = tail.find(|c: char| c.is_ascii_digit())
        .ok_or_else(|| err(format!("no NPS version in {text:?}")))?;
    let digits: String = tail[start..].chars().take_while(|c| c.is_ascii_digit() || *c == '.').collect();
    let mut out = Vec::new();
    for part in digits.split('.') {
        if part.is_empty() { break; }
        out.push(part.parse::<u32>().map_err(|_| err(format!("no NPS version in {text:?}")))?);
    }
    if out.is_empty() { return Err(err(format!("no NPS version in {text:?}"))); }
    Ok(out)
}

/// A bound compares on as many numbers as it has: max_nps "7.2" holds 7.2.1.11.
fn in_range(row: &Json, version: &[u32]) -> Result<bool> {
    for (field, is_min) in [("min_nps", true), ("max_nps", false)] {
        let Some(b) = jstr(row, field) else { continue; };
        let b = parse_version(b)?;
        let head: Vec<u32> = version.iter().copied().take(b.len()).collect();
        if (is_min && head < b) || (!is_min && head > b) { return Ok(false); }
    }
    Ok(true)
}

fn rule_order(r: &Json) -> f64 {
    match r.get("rule_order") { Some(Json::Num(n)) => *n, _ => f64::MAX }
}

/// The first active row, in rule_order, whose version range holds `version`.
fn pick<'a>(rows: Vec<&'a Json>, version: &[u32], what: &str) -> Result<&'a Json> {
    let mut rows = rows;
    rows.sort_by(|a, b| rule_order(a).partial_cmp(&rule_order(b)).unwrap_or(std::cmp::Ordering::Equal));
    for r in rows {
        if jbool(r, "is_active") && in_range(r, version)? { return Ok(r); }
    }
    let v: Vec<String> = version.iter().map(|n| n.to_string()).collect();
    Err(err(format!("no active row for {what} on NPS {}", v.join("."))))
}

pub(crate) fn query_row<'a>(doc: &'a Json, key: &str, version: &[u32]) -> Result<&'a Json> {
    pick(jarr(doc, "queries").iter().filter(|r| jstr(r, "key") == Some(key)).collect(), version,
         &format!("query {key:?}"))
}

pub(crate) fn ddl_object<'a>(doc: &'a Json, name: &str, version: &[u32]) -> Result<&'a Json> {
    let objects = doc.get("ddl").map(|d| jarr(d, "objects")).unwrap_or(&[]);
    pick(objects.iter().filter(|o| jstr(o, "object") == Some(name)).collect(), version,
         &format!("DDL object {name:?}"))
}

// ---- SQL building ------------------------------------------------------------

/// A quoted identifier: `"` doubled. An empty name and a NUL byte are
/// refused: an empty database name must not mean "the current database".
pub fn quote_ident(name: &str) -> Result<String> {
    if name.is_empty() { return Err(err("an identifier is empty")); }
    if name.contains('\0') { return Err(err("an identifier holds a NUL byte")); }
    Ok(format!("\"{}\"", name.replace('"', "\"\"")))
}

fn quote_literal(text: &str) -> Result<String> {
    if text.contains('\0') { return Err(err("a text value holds a NUL byte")); }
    Ok(format!("'{}'", text.replace('\'', "''")))
}

/// Put a backslash before each `_`, `%` and backslash, so that a LIKE
/// pattern matches the name as such (NPS LIKE takes backslash as the
/// escape character with no ESCAPE clause).
pub fn escape_like(name: &str) -> String {
    let mut out = String::with_capacity(name.len() + 4);
    for c in name.chars() {
        if matches!(c, '_' | '%' | '\\') { out.push('\\'); }
        out.push(c);
    }
    out
}

fn is_name_start(c: u8) -> bool { c.is_ascii_alphabetic() || c == b'_' }
fn is_name_char(c: u8) -> bool { c.is_ascii_alphanumeric() || c == b'_' }

/// The SQL of a query row and its bound values, in order. `{FROM}`,
/// `{FROM:_v_x}` and `{IDENT:x}` are filled in ONE pass (a value put in by
/// one placeholder is never scanned again); then each `:name` outside
/// literals, quoted names and `::` casts becomes `?`.
pub(crate) fn build(row: &Json, params: &[(&str, &str)]) -> Result<(String, Vec<Value>)> {
    let key = jstr(row, "key").unwrap_or("?");
    let defs = jarr(row, "params");
    let def = |name: &str| defs.iter().find(|p| jstr(p, "name") == Some(name));
    for (i, (name, _)) in params.iter().enumerate() {
        if def(name).is_none() { return Err(err(format!("query {key:?} has no parameter {name:?}"))); }
        if params[..i].iter().any(|(n, _)| n == name) {
            return Err(err(format!("query {key:?}: the parameter {name:?} is given twice")));
        }
    }
    // name -> (kind, value); a parameter that is not given takes its default.
    let mut values: Vec<(&str, &str, Option<String>)> = Vec::new();
    for p in defs {
        let name = jstr(p, "name").ok_or_else(|| err(format!("query {key:?}: a parameter has no name")))?;
        let kind = jstr(p, "kind").unwrap_or("");
        let v = params.iter().find(|(n, _)| *n == name).map(|(_, v)| v.to_string()).or_else(|| jdefault(p));
        if v.is_none() && jbool(p, "required") {
            return Err(err(format!("query {key:?} needs the parameter {name:?}")));
        }
        if kind == "identifier" && v.as_deref() == Some("") {
            return Err(err(format!("query {key:?}: the identifier {name:?} is empty")));
        }
        values.push((name, kind, v));
    }
    let value = |name: &str| values.iter().find(|(n, _, _)| *n == name);

    // Pass 1: {FROM}, {FROM:_v_view} and {IDENT:name}.
    let sql = jstr(row, "sql").ok_or_else(|| err(format!("query {key:?} has no sql")))?;
    let mut filled = String::with_capacity(sql.len() + 32);
    let mut rest = sql;
    while let Some(i) = rest.find('{') {
        filled.push_str(&rest[..i]);
        let tail = &rest[i..];
        let Some(end) = tail.find('}') else { filled.push_str(tail); rest = ""; break; };
        let inner = &tail[1..end];
        if inner == "FROM" || inner.starts_with("FROM:_v_") {
            let view = match inner.strip_prefix("FROM:") {
                Some(v) => v,
                None => jstr(row, "view").ok_or_else(|| err(format!("query {key:?} has {{FROM}} and no view")))?,
            };
            if !view.bytes().all(is_name_char) {
                return Err(err(format!("query {key:?}: {view:?} is not a view name")));
            }
            if let Some((_, _, Some(db))) = value("database") {
                filled.push_str(&quote_ident(db)?);
                filled.push_str("..");
            }
            filled.push_str(view);
        } else if let Some(name) = inner.strip_prefix("IDENT:") {
            match value(name) {
                Some((_, "identifier", Some(v))) => filled.push_str(&quote_ident(v)?),
                _ => return Err(err(format!("query {key:?} needs the identifier {name:?}"))),
            }
        } else {
            // Not a placeholder of this file: keep the text.
            filled.push_str(&tail[..=end]);
        }
        rest = &tail[end + 1..];
    }
    filled.push_str(rest);

    // Pass 2: :name -> ?
    let b = filled.as_bytes();
    let (mut out, mut ordered) = (String::with_capacity(filled.len()), Vec::new());
    let (mut i, mut last) = (0, 0);
    while i < b.len() {
        let c = b[i];
        if c == b'\'' || c == b'"' {
            let mut j = i + 1;
            while j < b.len() {
                if b[j] == c {
                    if b.get(j + 1) == Some(&c) { j += 2; continue; }
                    break;
                }
                j += 1;
            }
            i = j + 1;
            continue;
        }
        // A `:name` in a comment is text, not a parameter.
        if c == b'-' && b.get(i + 1) == Some(&b'-') {
            while i < b.len() && b[i] != b'\n' { i += 1; }
            continue;
        }
        if c == b'/' && b.get(i + 1) == Some(&b'*') {
            i = crate::sqllex::skip_block_comment(b, i)
                .ok_or_else(|| err(format!("query {key:?}: a block comment has no end")))?;
            continue;
        }
        if c == b':' {
            if b.get(i + 1) == Some(&b':') { i += 2; continue; }
            if b.get(i + 1).copied().is_some_and(is_name_start) {
                let mut j = i + 1;
                while j < b.len() && is_name_char(b[j]) { j += 1; }
                let name = &filled[i + 1..j];
                let Some((_, kind, v)) = value(name) else {
                    return Err(err(format!("query {key:?} uses :{name}, which is not in its params")));
                };
                out.push_str(&filled[last..i]);
                out.push('?');
                ordered.push(match (v, *kind) {
                    (None, _) => return Err(err(format!("query {key:?} needs the parameter {name:?}"))),
                    (Some(v), "int") => Value::Int(v.trim().parse::<i64>().map_err(|_| err(format!(
                        "query {key:?}: the parameter {name:?} must be a whole number, not {v:?}")))?),
                    (Some(v), "value") | (Some(v), "like") => Value::Text(v.clone()),
                    (Some(_), other) => return Err(err(format!(
                        "query {key:?}: the parameter {name:?} of kind {other:?} cannot be a bound value"))),
                });
                last = j;
                i = j;
                continue;
            }
        }
        i += 1;
    }
    out.push_str(&filled[last..]);
    Ok((out, ordered))
}

// ---- results -----------------------------------------------------------------

/// The rows of one catalog query. The column names are those of the
/// `columns` list of the query row (lower case), in order.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct CatalogRows {
    pub columns: Vec<String>,
    pub rows: Vec<Vec<Option<String>>>,
}

/// One row of [`CatalogRows`].
#[derive(Debug, Clone, Copy)]
pub struct CatalogRow<'a> {
    columns: &'a [String],
    values: &'a [Option<String>],
}

impl<'a> CatalogRow<'a> {
    /// The value of the column `name`; `None` for SQL NULL and for a
    /// column that the query does not have.
    pub fn get(&self, name: &str) -> Option<&'a str> {
        let i = self.columns.iter().position(|c| c == name)?;
        self.values.get(i)?.as_deref()
    }
    /// True when the query has the column `name`.
    pub fn has(&self, name: &str) -> bool { self.columns.iter().any(|c| c == name) }
    /// The values in column order.
    pub fn values(&self) -> &'a [Option<String>] { self.values }
}

impl CatalogRows {
    pub fn len(&self) -> usize { self.rows.len() }
    pub fn is_empty(&self) -> bool { self.rows.is_empty() }
    pub fn row(&self, i: usize) -> Option<CatalogRow<'_>> {
        self.rows.get(i).map(|v| CatalogRow { columns: &self.columns, values: v })
    }
    pub fn iter(&self) -> impl Iterator<Item = CatalogRow<'_>> {
        self.rows.iter().map(|v| CatalogRow { columns: &self.columns, values: v })
    }
}

/// The keys of one table; see [`Catalog::keys`].
#[derive(Debug, Clone, PartialEq, Default)]
pub struct Keys {
    pub primary: CatalogRows,
    pub unique: CatalogRows,
    /// The foreign keys of the table.
    pub foreign: CatalogRows,
    /// The foreign keys of other tables that refer to this table.
    pub referencing: CatalogRows,
}

// ---- DDL rendering -------------------------------------------------------------

const FALSE_TEXTS: [&str; 5] = ["", "f", "false", "0", "no"];

/// 'if': a BOOLEAN test. NULL is false.
pub(crate) fn is_true(v: Option<&str>) -> bool {
    v.is_some_and(|s| !FALSE_TEXTS.contains(&s.trim().to_ascii_lowercase().as_str()))
}
/// 'if_set': a value is there. DEFAULT 0 is set although '0' is not true.
pub(crate) fn is_set(v: Option<&str>) -> bool { v.is_some_and(|s| !s.is_empty()) }

/// The fields that a template can name: lists of a group, then the parts
/// of the clause, the current row, the object row, the parameters.
struct Fields<'a> {
    extra: &'a [(String, String)],
    parts: &'a [(String, Json)],
    row: Option<CatalogRow<'a>>,
    obj: CatalogRow<'a>,
    params: &'a [(&'a str, &'a str)],
}

impl Fields<'_> {
    /// `Ok(None)` is SQL NULL. A field that nothing has is an error.
    fn get(&self, name: &str, depth: usize) -> Result<Option<String>> {
        if let Some((_, v)) = self.extra.iter().find(|(n, _)| n == name) { return Ok(Some(v.clone())); }
        if let Some((_, p)) = self.parts.iter().find(|(n, _)| n == name) {
            if depth > 8 { return Err(err(format!("DDL part {name:?} refers to itself"))); }
            let t = if self.passes(p, depth + 1)? { jstr(p, "then").unwrap_or("") } else { jstr(p, "else").unwrap_or("") };
            return self.fmt(t, depth + 1, false).map(Some);
        }
        for src in [self.row, Some(self.obj)].into_iter().flatten() {
            if src.has(name) { return Ok(src.get(name).map(str::to_string)); }
        }
        if let Some((_, v)) = self.params.iter().find(|(n, _)| *n == name) { return Ok(Some(v.to_string())); }
        Err(err(format!("DDL field {name:?} is not in the row, the object row or the parameters")))
    }

    /// The test of a clause or a part.
    fn passes(&self, spec: &Json, depth: usize) -> Result<bool> {
        if let Some(f) = jstr(spec, "if") {
            if !is_true(self.get(f, depth)?.as_deref()) { return Ok(false); }
        }
        if let Some(f) = jstr(spec, "if_set") {
            if !is_set(self.get(f, depth)?.as_deref()) { return Ok(false); }
        }
        Ok(true)
    }

    /// `{field}`, `{field:ident}` and `{field:literal}`.
    ///
    /// A raw value (`{field}`) of a row or a parameter is text that the
    /// owner of the object wrote. It is checked before it goes in, so it
    /// cannot end its place in the statement ([`check_fragment`],
    /// [`check_body`]). Lists and parts are text of the renderer: their
    /// values were checked when they were made. `ends` is true when the
    /// template ends a statement; then a value at the end of the template
    /// may end with one `;`.
    fn fmt(&self, template: &str, depth: usize, ends: bool) -> Result<String> {
        let mut out = String::with_capacity(template.len() + 32);
        let mut rest = template;
        while let Some(i) = rest.find('{') {
            out.push_str(&rest[..i]);
            let tail = &rest[i..];
            let end = tail.find('}');
            let inner = end.map(|e| &tail[1..e]).unwrap_or("");
            let (name, how) = match inner.split_once(':') { Some((n, h)) => (n, h), None => (inner, "") };
            let is_field = end.is_some() && !name.is_empty() && is_name_start(name.as_bytes()[0])
                && name.bytes().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'_')
                && matches!(how, "" | "ident" | "literal");
            if !is_field {
                out.push('{');
                rest = &tail[1..];
                continue;
            }
            let v = self.get(name, depth)?;
            match (how, v) {
                ("", v) => {
                    let raw = v.as_deref().unwrap_or("");
                    let made_here = self.extra.iter().any(|(n, _)| n == name) || self.parts.iter().any(|(n, _)| n == name);
                    if !made_here {
                        let before = &template[..template.len() - tail.len()];
                        let after = &tail[end.unwrap_or(0) + 1..];
                        let checked = if before.ends_with(BODY_OPEN) && after.starts_with(BODY_CLOSE) {
                            check_body(raw)
                        } else {
                            check_fragment(raw, ends && after.is_empty())
                        };
                        if let Err(why) = checked {
                            return Err(err(format!("the catalog value {name:?} is refused: {why}: {UNSAFE_DDL}")));
                        }
                    }
                    out.push_str(raw);
                }
                // A NULL name must never become a quoted word in DDL.
                (_, None) => return Err(err(format!("DDL field {name:?} is NULL, so the DDL cannot name it"))),
                ("ident", Some(v)) => out.push_str(&quote_ident(&v)?),
                (_, Some(v)) => out.push_str(&quote_literal(&v)?),
            }
            rest = &tail[end.unwrap_or(0) + 1..];
        }
        out.push_str(rest);
        Ok(out)
    }
}

/// The text in the error of a DDL request that the renderer refused
/// because a catalog value could end its statement.
pub const UNSAFE_DDL: &str = "a catalog value could end its place in the DDL text";

/// The marks of a procedure body in NPS DDL. Between them the text is not
/// SQL: only the close mark ends it.
const BODY_OPEN: &str = "BEGIN_PROC";
const BODY_CLOSE: &str = "END_PROC";

/// Check a catalog value that goes into a statement as raw SQL text (a
/// column default, a view definition, a type text). Another user can own
/// the object, so the value must not end its place in the statement: the
/// "DDL of one object" would then run other SQL. The check reads the text
/// with the lexer rules of the driver and refuses:
///
/// - a `;` outside literals, names and comments (a second statement); with
///   `final_semicolon`, one `;` at the end is allowed, because NPS keeps a
///   view definition with it;
/// - a literal, a quoted name or a block comment with no end, and a `--`
///   comment that runs to the end of the value: each takes the text after
///   the value into itself;
/// - a NUL byte.
///
/// Block comments nest on NPS, so the check counts their depth: a `;` in
/// `/* a /* b */ ; */` is inside the comment, and `/* a /* b */ ; ` has no
/// end.
///
/// The check does not make the DDL safe to run: a default expression, a
/// view query and a procedure body still run with the rights of the user
/// who runs the DDL.
pub fn check_fragment(text: &str, final_semicolon: bool) -> std::result::Result<(), String> {
    let b = text.as_bytes();
    if b.contains(&0) { return Err("a NUL byte".into()); }
    let n = b.len();
    let mut i = 0;
    while i < n {
        let ch = b[i];
        if ch == b'\'' || ch == b'"' {
            i += 1;
            loop {
                if i >= n {
                    return Err(if ch == b'\'' { "a string literal with no end" } else { "a quoted name with no end" }.into());
                }
                if b[i] == ch {
                    i += 1;
                    if i < n && b[i] == ch { i += 1; continue; }
                    break;
                }
                i += 1;
            }
        } else if ch == b'-' && b.get(i + 1) == Some(&b'-') {
            while i < n && b[i] != b'\n' && b[i] != b'\r' { i += 1; }
            if i >= n { return Err("a -- comment that runs to the end of the value".into()); }
        } else if ch == b'/' && b.get(i + 1) == Some(&b'*') {
            // NPS block comments nest: the depth is counted.
            i = crate::sqllex::skip_block_comment(b, i).ok_or("a block comment with no end")?;
        } else if ch == b';' {
            let only_space_after = b[i + 1..].iter().all(|c| matches!(c, b' ' | b'\t' | b'\r' | b'\n'));
            if !final_semicolon || !only_space_after {
                return Err(format!("a ';' outside literals at byte offset {i}: a second statement"));
            }
            i += 1;
        } else {
            i += 1;
        }
    }
    Ok(())
}

/// Check a value that a template puts between BEGIN_PROC and END_PROC. The
/// body ends at the first END_PROC, in any case, so a body with that text
/// would end early and the rest would run as SQL. The check refuses the
/// text also inside a longer word: the word rule of the server is not
/// assumed.
pub(crate) fn check_body(text: &str) -> std::result::Result<(), String> {
    if text.as_bytes().contains(&0) { return Err("a NUL byte".into()); }
    if text.to_ascii_uppercase().contains(BODY_CLOSE) {
        return Err(format!("the text {BODY_CLOSE} inside the procedure body"));
    }
    Ok(())
}

/// Render the DDL statements of one object from its fetched source rows.
/// `sources` holds the rows of each source name of the object row.
pub(crate) fn render(doc: &Json, obj: &Json, name: &str, params: &[(&str, &str)], sources: &[(String, CatalogRows)])
    -> Result<Vec<String>> {
    let term = doc.get("ddl").and_then(|d| jstr(d, "statement_terminator"))
        .ok_or_else(|| err("the DDL rules have no statement_terminator"))?;
    let rows_of = |src: &str| sources.iter().find(|(n, _)| n == src).map(|(_, r)| r)
        .ok_or_else(|| err(format!("DDL object {name:?}: the source {src:?} is not in its sources")));
    let object_source = jstr(obj, "object_source").ok_or_else(|| err(format!("DDL object {name:?} has no object_source")))?;
    let found = rows_of(object_source)?;
    if found.len() != 1 {
        // Two object rows must not give the DDL of one of them.
        return Err(err(format!("{name} {params:?}: {} object rows, not 1", found.len())));
    }
    let obj_row = found.row(0).ok_or_else(|| err("no object row"))?;
    for g in jarr(obj, "guards") {
        let field = jstr(g, "field").unwrap_or("");
        let v = obj_row.get(field);
        let reason = jstr(g, "reason").unwrap_or("");
        let fails = match g.get("in") {
            Some(Json::Arr(list)) => !list.iter().any(|x| matches!(x, Json::Str(s) if Some(s.as_str()) == v)),
            _ => false,
        } || (jbool(g, "set") && !is_set(v));
        if fails { return Err(err(format!("{name} {params:?}: {field} is {v:?}: {reason}"))); }
    }
    let clauses = jobj(obj, "clauses");
    let mut statements: Vec<String> = Vec::new();
    let mut current: Option<usize> = None;
    let order = jarr(obj, "clause_order");
    let clause_named = |n: &Json| match n {
        Json::Str(n) => clauses.iter().find(|(c, _)| c == n).map(|(_, c)| c),
        _ => None,
    };
    for (ci, cname) in order.iter().enumerate() {
        let Json::Str(cname) = cname else { continue; };
        let clause = clauses.iter().find(|(n, _)| n == cname).map(|(_, c)| c)
            .ok_or_else(|| err(format!("DDL object {name:?}: clause_order names the unknown clause {cname:?}")))?;
        let template = jstr(clause, "template").ok_or_else(|| err(format!("DDL clause {cname:?} has no template")))?;
        let parts = jobj(clause, "parts");
        let source = jstr(clause, "source");
        let single;
        let src_rows: Vec<CatalogRow<'_>> = match source {
            Some(s) => rows_of(s)?.iter().collect(),
            None => { single = [obj_row]; single.to_vec() }
        };
        let no_extra: [(String, String); 0] = [];
        let mut kept = Vec::new();
        for r in src_rows {
            let f = Fields { extra: &no_extra, parts, row: Some(r), obj: obj_row, params };
            if f.passes(clause, 0)? { kept.push(r); }
        }
        let mut items = Vec::new();
        if let Some(gb) = jstr(clause, "group_by") {
            // Groups in the order of their first row.
            let mut groups: Vec<(Option<&str>, Vec<CatalogRow<'_>>)> = Vec::new();
            for r in kept {
                let k = if gb == "*" { Some("*") } else { r.get(gb) };
                match groups.iter_mut().find(|(g, _)| *g == k) {
                    Some((_, v)) => v.push(r),
                    None => groups.push((k, vec![r])),
                }
            }
            for (_, grp) in &groups {
                let mut extra = Vec::new();
                for (list_name, field) in jobj(clause, "lists") {
                    let Json::Str(field) = field else { continue; };
                    let mut names = Vec::new();
                    for r in grp {
                        let v = r.get(field).ok_or_else(|| err(format!("DDL list field {field:?} is NULL")))?;
                        names.push(quote_ident(v)?);
                    }
                    extra.push((list_name.clone(), names.join(", ")));
                }
                let f = Fields { extra: &extra, parts, row: Some(grp[0]), obj: obj_row, params };
                items.push(f.fmt(template, 0, false)?);
            }
        } else {
            // A template ends a statement when its clause makes one
            // statement for each row, or when it renders the object row
            // only and the next clause starts a new statement. Rows that a
            // separator joins do not end a statement.
            let ends = if source.is_some() { jbool(clause, "new_statement") } else {
                order.get(ci + 1).is_none_or(|next| clause_named(next).is_some_and(|c| jbool(c, "new_statement")))
            };
            for r in kept {
                let f = Fields { extra: &no_extra, parts, row: Some(r), obj: obj_row, params };
                items.push(f.fmt(template, 0, ends)?);
            }
        }
        let (prefix, suffix) = (jstr(clause, "prefix").unwrap_or(""), jstr(clause, "suffix").unwrap_or(""));
        let new_statement = jbool(clause, "new_statement");
        let text = if !items.is_empty() {
            if source.is_some() && new_statement {
                for t in items { statements.push(format!("{prefix}{t}{suffix}")); }
                current = None;
                continue;
            }
            format!("{prefix}{}{suffix}", items.join(jstr(clause, "separator").unwrap_or("")))
        } else if let (Some(_), Some(e)) = (source, jstr(clause, "if_empty")) {
            e.to_string()
        } else {
            continue;
        };
        match current {
            Some(i) if !new_statement => statements[i].push_str(&text),
            _ => { statements.push(text); current = Some(statements.len() - 1); }
        }
    }
    Ok(statements.into_iter().map(|s| {
        if s.trim_end().ends_with(term) { s } else { format!("{}{term}", s.trim_end_matches('\n')) }
    }).collect())
}

// ---- the API -----------------------------------------------------------------

/// The catalog of the connected NPS system; see [`Connection::catalog`]
/// and the module notes. Each method runs one or more catalog queries on
/// the connection. `database: None` reads the current database.
pub struct Catalog<'a> {
    conn: &'a mut Connection,
}

impl Connection {
    /// (#1013) The catalog API and the DDL reconstruction of this
    /// connection; see [`Catalog`].
    pub fn catalog(&mut self) -> Catalog<'_> { Catalog { conn: self } }
}

/// The parameters that are given (not `None`), as (name, value) pairs.
fn given<'a>(pairs: &[(&'a str, Option<&'a str>)]) -> Vec<(&'a str, &'a str)> {
    pairs.iter().filter_map(|(n, v)| v.map(|v| (*n, v))).collect()
}

/// `include_system`: min_objid 0 lists the system objects too.
fn system<'a>(mut params: Vec<(&'a str, &'a str)>, include_system: bool) -> Vec<(&'a str, &'a str)> {
    if include_system { params.push(("min_objid", "0")); }
    params
}

impl Catalog<'_> {
    /// The version numbers of the server, for example `[11, 2, 1, 10]`.
    /// The connection keeps them after the first read.
    pub fn nps_version(&mut self) -> Result<Vec<u32>> {
        if let Some(v) = &self.conn.nps_version { return Ok(v.clone()); }
        let doc = doc()?;
        // The version is not known yet: the first active row in rule_order.
        let mut rows: Vec<&Json> = jarr(doc, "queries").iter()
            .filter(|r| jstr(r, "key") == Some("nps_version") && jbool(r, "is_active")).collect();
        rows.sort_by(|a, b| rule_order(a).partial_cmp(&rule_order(b)).unwrap_or(std::cmp::Ordering::Equal));
        let row = *rows.first().ok_or_else(|| err("no active row for query \"nps_version\""))?;
        let rows = self.run_row(row, &[])?;
        let text = rows.row(0).and_then(|r| r.values().first().cloned().flatten())
            .ok_or_else(|| err("the version query gave no value"))?;
        let v = parse_version(&text)?;
        self.conn.nps_version = Some(v.clone());
        Ok(v)
    }

    fn run_row(&mut self, row: &Json, params: &[(&str, &str)]) -> Result<CatalogRows> {
        let key = jstr(row, "key").unwrap_or("?");
        let (sql, values) = build(row, params)?;
        let got = self.conn.query_params(&sql, &values)
            .map_err(|e| Error::with_sqlstate(format!("catalog query {key:?} failed: {}", e.message()), e.sqlstate()))?
            .ok_or_else(|| err(format!("query {key:?} gave no result set")))?;
        let columns: Vec<String> = jarr(row, "columns").iter()
            .filter_map(|c| match c { Json::Str(s) => Some(s.clone()), _ => None }).collect();
        if got.columns.len() != columns.len() {
            return Err(err(format!("query {key:?} gave {} columns, and its row lists {}", got.columns.len(), columns.len())));
        }
        if got.rows.is_empty() && jstr(row, "empty_means") == Some("not_found") {
            return Err(err(format!("query {key:?} found no row: no such object")));
        }
        Ok(CatalogRows { columns, rows: got.rows })
    }

    /// Run the catalog query `key` of the embedded file with these
    /// parameters, as (name, value) pairs. A parameter that is not given
    /// takes its default. The typed methods below call this.
    pub fn query(&mut self, key: &str, params: &[(&str, &str)]) -> Result<CatalogRows> {
        let version = self.nps_version()?;
        let row = query_row(doc()?, key, &version)?;
        self.run_row(row, params)
    }

    /// Run a list query for ALL databases with its cross-database view.
    /// NPS refuses that view to a user without the right ("Permission
    /// denied"): the reader then runs the query in each database of
    /// [`Catalog::databases`]. A failure in one database is an error; the
    /// answer is never a part of the rows. A query with no cross-database
    /// view is an error. Do not give a `database` parameter.
    pub fn query_all_databases(&mut self, key: &str, params: &[(&str, &str)]) -> Result<CatalogRows> {
        if params.iter().any(|(n, _)| *n == "database") {
            return Err(err(format!("query {key:?} for all databases takes no database parameter")));
        }
        let version = self.nps_version()?;
        let row = query_row(doc()?, key, &version)?;
        let xdb = jstr(row, "xdb_view").ok_or_else(|| err(format!("query {key:?} has no cross-database view")))?;
        // The same row with the cross-database view as its view.
        let Json::Obj(fields) = row else { return Err(err("a query row is not an object")); };
        let xrow = Json::Obj(fields.iter().map(|(k, v)| {
            (k.clone(), if k == "view" { Json::Str(xdb.to_string()) } else { v.clone() })
        }).collect());
        match self.run_row(&xrow, params) {
            Ok(r) => Ok(r),
            Err(e) if e.message().to_ascii_lowercase().contains("permission denied") => {
                // The failed statement aborted an open transaction: say so.
                if self.conn.transaction_failed() {
                    return Err(err(format!("query {key:?}: the cross-database view is refused, and the refusal \
                        failed the open transaction; roll it back, or call this outside a transaction: {}", e.message())));
                }
                let dbs = self.databases(None)?;
                let mut all = CatalogRows::default();
                for d in dbs.iter() {
                    let db = d.get("database").ok_or_else(|| err("a database row has no name"))?;
                    let mut p = params.to_vec();
                    p.push(("database", db));
                    let part = self.run_row(row, &p)
                        .map_err(|e| Error::with_sqlstate(format!("{} (database {db:?})", e.message()), e.sqlstate()))?;
                    all.columns = part.columns;
                    all.rows.extend(part.rows);
                }
                Ok(all)
            }
            Err(e) => Err(e),
        }
    }

    /// The databases whose name matches the LIKE pattern (`None`: all).
    pub fn databases(&mut self, database_pattern: Option<&str>) -> Result<CatalogRows> {
        self.query("databases", &given(&[("database_pattern", database_pattern)]))
    }
    /// The schemas of a database.
    pub fn schemas(&mut self, database: Option<&str>, schema_pattern: Option<&str>) -> Result<CatalogRows> {
        self.query("schemas", &given(&[("database", database), ("schema_pattern", schema_pattern)]))
    }
    /// The tables (all table types) of a database.
    pub fn tables(&mut self, database: Option<&str>, schema_pattern: Option<&str>, table_pattern: Option<&str>)
        -> Result<CatalogRows> {
        self.query("tables", &given(&[("database", database), ("schema_pattern", schema_pattern),
                                      ("table_pattern", table_pattern)]))
    }
    /// The views of a database.
    pub fn views(&mut self, database: Option<&str>, schema_pattern: Option<&str>, view_pattern: Option<&str>)
        -> Result<CatalogRows> {
        self.query("views", &given(&[("database", database), ("schema_pattern", schema_pattern),
                                     ("view_pattern", view_pattern)]))
    }
    /// The columns of one table or view, in column order. No such relation
    /// is an error.
    pub fn columns(&mut self, database: Option<&str>, schema: &str, relation: &str) -> Result<CatalogRows> {
        self.query("columns", &given(&[("database", database), ("schema", Some(schema)), ("relation", Some(relation))]))
    }
    /// The stored procedures of a database.
    pub fn procedures(&mut self, database: Option<&str>, schema_pattern: Option<&str>, procedure_pattern: Option<&str>)
        -> Result<CatalogRows> {
        self.query("procedures", &given(&[("database", database), ("schema_pattern", schema_pattern),
                                          ("procedure_pattern", procedure_pattern)]))
    }
    /// The synonyms of a database.
    pub fn synonyms(&mut self, database: Option<&str>, schema_pattern: Option<&str>, synonym_pattern: Option<&str>)
        -> Result<CatalogRows> {
        self.query("synonyms", &given(&[("database", database), ("schema_pattern", schema_pattern),
                                        ("synonym_pattern", synonym_pattern)]))
    }
    /// The sequences of a database.
    pub fn sequences(&mut self, database: Option<&str>, schema_pattern: Option<&str>, sequence_pattern: Option<&str>)
        -> Result<CatalogRows> {
        self.query("sequences", &given(&[("database", database), ("schema_pattern", schema_pattern),
                                         ("sequence_pattern", sequence_pattern)]))
    }
    /// The storage of each table and external table: `allocated_bytes`,
    /// `used_bytes` and `skew`. They are NULL for a table with no data on
    /// disk: NULL means "no storage", never 0. `include_system` also lists
    /// the system objects.
    pub fn table_sizes(&mut self, database: Option<&str>, schema_pattern: Option<&str>, table_pattern: Option<&str>,
                       include_system: bool) -> Result<CatalogRows> {
        self.query("table_sizes", &system(given(&[("database", database), ("schema_pattern", schema_pattern),
                                                  ("table_pattern", table_pattern)]), include_system))
    }
    /// The sessions. A user without the ADMIN privilege sees only some
    /// sessions: a short list is a valid answer, not an error.
    pub fn sessions(&mut self, user_pattern: Option<&str>, database_pattern: Option<&str>) -> Result<CatalogRows> {
        self.query("sessions", &given(&[("user_pattern", user_pattern), ("database_pattern", database_pattern)]))
    }
    /// The queries that run now. An empty list is a valid answer.
    pub fn running_queries(&mut self) -> Result<CatalogRows> { self.query("running_queries", &[]) }
    /// The recent queries, newest first. NPS keeps only the recent ones.
    /// Without the ADMIN privilege, NPS gives the rows of other users with
    /// `qh_user`, `qh_database` and `qh_sql` NULL; a pattern skips them.
    pub fn query_history(&mut self, user_pattern: Option<&str>, database_pattern: Option<&str>)
        -> Result<CatalogRows> {
        self.query("query_history", &given(&[("user_pattern", user_pattern), ("database_pattern", database_pattern)]))
    }
    /// The users. Without the ADMIN privilege: only the own user.
    pub fn users(&mut self, user_pattern: Option<&str>) -> Result<CatalogRows> {
        self.query("users", &given(&[("user_pattern", user_pattern)]))
    }
    /// The groups that the user may see.
    pub fn groups(&mut self, group_pattern: Option<&str>) -> Result<CatalogRows> {
        self.query("groups", &given(&[("group_pattern", group_pattern)]))
    }
    /// The (`groupname`, `username`) pairs of the groups.
    pub fn group_members(&mut self, group_pattern: Option<&str>, user_pattern: Option<&str>) -> Result<CatalogRows> {
        self.query("group_members", &given(&[("group_pattern", group_pattern), ("user_pattern", user_pattern)]))
    }
    /// The user-defined functions, one row for each signature.
    /// `include_system` also lists the built-in functions.
    pub fn functions(&mut self, database: Option<&str>, schema_pattern: Option<&str>, function_pattern: Option<&str>,
                     include_system: bool) -> Result<CatalogRows> {
        self.query("functions", &system(given(&[("database", database), ("schema_pattern", schema_pattern),
                                                ("function_pattern", function_pattern)]), include_system))
    }
    /// The user-defined aggregates, one row for each signature.
    /// `include_system` also lists the built-in aggregates.
    pub fn aggregates(&mut self, database: Option<&str>, schema_pattern: Option<&str>, aggregate_pattern: Option<&str>,
                      include_system: bool) -> Result<CatalogRows> {
        self.query("aggregates", &system(given(&[("database", database), ("schema_pattern", schema_pattern),
                                                 ("aggregate_pattern", aggregate_pattern)]), include_system))
    }
    /// A search across the object types of a database: tables, external
    /// tables, views, sequences, synonyms, procedures and more (`objtype`).
    pub fn objects(&mut self, database: Option<&str>, schema_pattern: Option<&str>, object_pattern: Option<&str>,
                   objtype_pattern: Option<&str>, include_system: bool) -> Result<CatalogRows> {
        self.query("objects", &system(given(&[("database", database), ("schema_pattern", schema_pattern),
                                              ("object_pattern", object_pattern),
                                              ("objtype_pattern", objtype_pattern)]), include_system))
    }
    /// The plain views only (`objtype` VIEW): never a materialized, system
    /// or management view. The DDL export lists views with it.
    pub fn plain_views(&mut self, database: Option<&str>, schema_pattern: Option<&str>, view_pattern: Option<&str>)
        -> Result<CatalogRows> {
        self.query("plain_views", &given(&[("database", database), ("schema_pattern", schema_pattern),
                                           ("view_pattern", view_pattern)]))
    }
    /// The options of one external table: one row (`dataobject` and each
    /// option of the USING clause). No such external table is an error.
    pub fn external_table(&mut self, database: Option<&str>, schema: &str, relation: &str) -> Result<CatalogRows> {
        self.query("external_table", &given(&[("database", database), ("schema", Some(schema)),
                                              ("relation", Some(relation))]))
    }
    /// The primary key, the unique keys, the foreign keys of one table,
    /// and the foreign keys of other tables that refer to it. A table with
    /// no key gives empty lists.
    pub fn keys(&mut self, database: Option<&str>, schema: &str, relation: &str) -> Result<Keys> {
        let p = given(&[("database", database), ("schema", Some(schema)), ("relation", Some(relation))]);
        Ok(Keys {
            primary: self.query("primary_key", &p)?,
            unique: self.query("unique_keys", &p)?,
            foreign: self.query("foreign_keys", &p)?,
            referencing: self.query("referencing_keys", &p)?,
        })
    }

    /// The CREATE statements (and COMMENT statements) of one object, each
    /// with its terminator. `kind` is an object of the DDL rules: `table`,
    /// `view`, `procedure`, `synonym` or `sequence`. `params` are the
    /// parameters of that rule as (name, value) pairs. No such object is
    /// an error, and so is an object that the rule refuses (for example an
    /// external table).
    pub fn ddl(&mut self, kind: &str, params: &[(&str, &str)]) -> Result<Vec<String>> {
        let version = self.nps_version()?;
        let doc = doc()?;
        let obj = ddl_object(doc, kind, &version)?;
        let defs = jarr(obj, "params");
        for (name, _) in params {
            if !defs.iter().any(|p| jstr(p, "name") == Some(name)) {
                return Err(err(format!("DDL object {kind:?} has no parameter {name:?}")));
            }
        }
        let mut sources = Vec::new();
        for (src, key) in jobj(obj, "sources") {
            let Json::Str(key) = key else { continue; };
            let row = query_row(doc, key, &version)?;
            let own: Vec<(&str, &str)> = params.iter().copied()
                .filter(|(n, _)| jarr(row, "params").iter().any(|p| jstr(p, "name") == Some(n))).collect();
            let rows = self.run_row(row, &own)
                .map_err(|e| Error::with_sqlstate(format!("no {kind} {params:?}: {}", e.message()), e.sqlstate()))?;
            sources.push((src.clone(), rows));
        }
        render(doc, obj, kind, params, &sources)
    }

    /// The DDL of a permanent table: columns, types, NOT NULL, DEFAULT,
    /// constraints, DISTRIBUTE ON, ORGANIZE ON, and the comments.
    pub fn ddl_table(&mut self, database: Option<&str>, schema: &str, table: &str) -> Result<Vec<String>> {
        self.ddl("table", &given(&[("database", database), ("schema", Some(schema)), ("relation", Some(table))]))
    }
    /// The DDL of a view.
    pub fn ddl_view(&mut self, database: Option<&str>, schema: &str, view: &str) -> Result<Vec<String>> {
        self.ddl("view", &given(&[("database", database), ("schema", Some(schema)), ("view", Some(view))]))
    }
    /// The DDL of a stored procedure. `arguments` is the argument list as
    /// the catalog stores it, for example `(INTEGER, CHARACTER VARYING(10))`
    /// (the `arguments` column of [`Catalog::procedures`]).
    pub fn ddl_procedure(&mut self, database: Option<&str>, schema: &str, procedure: &str, arguments: &str)
        -> Result<Vec<String>> {
        self.ddl("procedure", &given(&[("database", database), ("schema", Some(schema)),
                                       ("procedure", Some(procedure)), ("arguments", Some(arguments))]))
    }
    /// The DDL of a synonym.
    pub fn ddl_synonym(&mut self, database: Option<&str>, schema: &str, synonym: &str) -> Result<Vec<String>> {
        self.ddl("synonym", &given(&[("database", database), ("schema", Some(schema)), ("synonym", Some(synonym))]))
    }
    /// The DDL of a sequence. The rule needs the database name.
    pub fn ddl_sequence(&mut self, database: &str, schema: &str, sequence: &str) -> Result<Vec<String>> {
        self.ddl("sequence", &[("database", database), ("schema", schema), ("sequence", sequence)])
    }
    /// The DDL of an external table: CREATE EXTERNAL TABLE with its columns,
    /// DATAOBJECT and options. A fixed-length or compressed external table,
    /// or one with an option that the rule does not render, is an error.
    pub fn ddl_external_table(&mut self, database: Option<&str>, schema: &str, table: &str) -> Result<Vec<String>> {
        self.ddl("external_table", &given(&[("database", database), ("schema", Some(schema)), ("relation", Some(table))]))
    }

    /// The DDL of the objects of one schema, in the order in which they
    /// must run (the `ddl.export` order of the file).
    ///
    /// The export holds six kinds: sequence, table, external_table, view,
    /// procedure and synonym. It does not export functions, aggregates,
    /// libraries or materialized views; a schema that holds them is not an
    /// error. `schema` is the name as NPS stores it (upper case unless it
    /// was quoted). A schema that does not exist, or a name in the wrong
    /// case, is an error. `database: None` is the current database.
    /// `objects` limits the kinds (case does not matter); an empty list
    /// and a kind with no active row are errors. A rule that refuses a
    /// listed object, or a listed object that is gone, is an error that
    /// names the object: the call never returns a partial export. An
    /// existing schema with no object of the six kinds gives an empty list.
    pub fn export_ddl(&mut self, schema: &str, database: Option<&str>, objects: Option<&[&str]>)
        -> Result<Vec<String>> {
        if schema.is_empty() { return Err(err("the DDL export needs a schema name")); }
        let version = self.nps_version()?;
        let doc = doc()?;
        let rows = export_rows(doc, &version, objects)?;
        let check = doc.get("ddl").and_then(|d| d.get("export")).and_then(|e| e.get("schema_check"))
            .filter(|c| matches!(c, Json::Obj(_))).ok_or_else(|| err("the catalog file has no ddl.export schema_check"))?;
        let list = |this: &mut Self, row: &Json| -> Result<CatalogRows> {
            let key = jstr(row, "list_query").ok_or_else(|| err("a DDL export row has no list_query"))?;
            let params = list_params(doc, &version, row, schema, database)?;
            let p: Vec<(&str, &str)> = params.iter().map(|(n, v)| (n.as_str(), v.as_str())).collect();
            this.query(key, &p)
        };
        let found = list(self, check)?;
        let field = jstr(check, "match_field").ok_or_else(|| err("the schema_check has no match_field"))?;
        // The list query matches with LIKE; the check needs the exact name,
        // so an empty export never stands for a schema that is not there.
        if !found.iter().any(|r| r.get(field) == Some(schema)) {
            return Err(err(format!("the DDL export found no schema {schema:?}{}: no such schema (NPS keeps names \
                in upper case unless they were quoted)",
                database.map(|d| format!(" in database {d:?}")).unwrap_or_default())));
        }
        let mut statements = Vec::new();
        for row in rows {
            let kind = jstr(row, "object").unwrap_or("?");
            let mut listed = list(self, row)?;
            if let Some(sf) = jstr(row, "sort_field") {
                let i = listed.columns.iter().position(|c| c == sf)
                    .ok_or_else(|| err(format!("the DDL export of {kind} sorts by {sf:?}, which its list lacks")))?;
                // A stable sort: equal values keep the order of the list.
                // A number sorts as a number (objid).
                let mut keyed = Vec::with_capacity(listed.rows.len());
                for r in std::mem::take(&mut listed.rows) {
                    let v = r[i].clone().ok_or_else(|| err(format!("the DDL export of {kind}: {sf:?} is NULL")))?;
                    keyed.push((v.trim().parse::<i128>().map_err(|_| v.clone()), r));
                }
                keyed.sort_by(|a, b| match (&a.0, &b.0) {
                    (Ok(x), Ok(y)) => x.cmp(y),
                    (Err(x), Err(y)) => x.cmp(y),
                    (Ok(_), Err(_)) => std::cmp::Ordering::Less,
                    (Err(_), Ok(_)) => std::cmp::Ordering::Greater,
                });
                listed.rows = keyed.into_iter().map(|(_, r)| r).collect();
            }
            for item in listed.iter() {
                let mut dparams: Vec<(String, String)> = Vec::new();
                for (p, f) in jobj(row, "ddl_params") {
                    let Json::Str(f) = f else { continue; };
                    let v = item.get(f).ok_or_else(|| err(format!(
                        "DDL export of {kind}: the listed column {f:?} is NULL or missing")))?;
                    dparams.push((p.clone(), v.to_string()));
                }
                let p: Vec<(&str, &str)> = dparams.iter().map(|(n, v)| (n.as_str(), v.as_str())).collect();
                // A refused or vanished object stops the export and names
                // the object: a skip would give a schema with a hole.
                let got = self.ddl(kind, &p).map_err(|e| Error::with_sqlstate(
                    format!("DDL export of {kind} {dparams:?}: {}", e.message()), e.sqlstate()))?;
                statements.extend(got);
            }
        }
        Ok(statements)
    }
}

/// The rows of `ddl.export.order` for the server version, in rule_order.
/// A kind in `kinds` with no row is an error: the export must not leave a
/// kind out in silence.
pub(crate) fn export_rows<'a>(doc: &'a Json, version: &[u32], kinds: Option<&[&str]>) -> Result<Vec<&'a Json>> {
    let order = match doc.get("ddl").and_then(|d| d.get("export")).and_then(|e| e.get("order")) {
        Some(Json::Arr(a)) => a,
        _ => return Err(err("the catalog file has no ddl.export order")),
    };
    let mut rows: Vec<&Json> = order.iter().collect();
    rows.sort_by(|a, b| rule_order(a).partial_cmp(&rule_order(b)).unwrap_or(std::cmp::Ordering::Equal));
    let mut kept = Vec::new();
    for r in rows { if jbool(r, "is_active") && in_range(r, version)? { kept.push(r); } }
    let Some(kinds) = kinds else { return Ok(kept); };
    // An empty filter exports nothing: that is a caller error, not an empty schema.
    if kinds.is_empty() {
        return Err(err("objects is empty: give at least one DDL kind, or None for every kind"));
    }
    let kinds: Vec<String> = kinds.iter().map(|k| k.to_lowercase()).collect();
    let mut missing: Vec<&str> = kinds.iter().map(String::as_str)
        .filter(|k| !kept.iter().any(|r| jstr(r, "object") == Some(k))).collect();
    missing.sort();
    missing.dedup();
    if !missing.is_empty() {
        let v: Vec<String> = version.iter().map(|n| n.to_string()).collect();
        return Err(err(format!("the DDL export has no active row for {} on NPS {}", missing.join(", "), v.join("."))));
    }
    Ok(kept.into_iter().filter(|r| kinds.iter().any(|k| jstr(r, "object") == Some(k))).collect())
}

/// The parameters of the list query of an export row or of the
/// `schema_check` of `ddl.export`.
pub(crate) fn list_params(doc: &Json, version: &[u32], row: &Json, schema: &str, database: Option<&str>)
    -> Result<Vec<(String, String)>> {
    let key = jstr(row, "list_query").ok_or_else(|| err("a DDL export row has no list_query"))?;
    let q = query_row(doc, key, version)?;
    let mut out: Vec<(String, String)> = Vec::new();
    for (n, v) in jobj(row, "list_values") {
        out.push((n.clone(), match v {
            Json::Str(s) => s.clone(),
            Json::Num(x) => format!("{}", *x as i64),
            _ => return Err(err(format!("list_values {n:?} of {key:?} is not a text or a number"))),
        }));
    }
    for (n, arg) in jobj(row, "list_args") {
        let value = match arg { Json::Str(a) if a == "schema" => Some(schema), Json::Str(a) if a == "database" => database,
            _ => return Err(err(format!("list_args {n:?} of {key:?} names neither schema nor database"))) };
        let Some(value) = value else { continue; };
        let kind = jarr(q, "params").iter().find(|p| jstr(p, "name") == Some(n)).and_then(|p| jstr(p, "kind"))
            .ok_or_else(|| err(format!("query {key:?} has no parameter {n:?}")))?;
        // The schema goes to a LIKE parameter: escape it, so that the
        // schema MY_S does not also list the objects of MYXS.
        out.push((n.clone(), if kind == "like" { escape_like(value) } else { value.to_string() }));
    }
    Ok(out)
}
