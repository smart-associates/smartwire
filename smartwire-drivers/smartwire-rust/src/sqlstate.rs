//! (#817) The SQLSTATE of a server error.
//!
//! NPS sends no SQLSTATE in its error frame: the frame is only the text
//! "ERROR:  ...". The rows of `error-rules.json` map the text to a code. The
//! file is a copy of the sync Python driver's table (#337), so both drivers
//! give the same code; a test fails when the two copies differ. The first
//! active row in `rule_order` whose `match` is a case-insensitive substring
//! of the text wins. A text that no row matches has no code: the driver never
//! guesses one.

use std::sync::OnceLock;

const RULES_JSON: &str = include_str!("error-rules.json");

#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Rule {
    pub rule_order: i64,
    pub needle: String,
    pub sqlstate: String,
}

/// The active rules in `rule_order`. A broken file is a build defect that
/// a unit test catches; at run time it panics on first use instead of
/// giving every error "no code" in silence.
fn rules() -> &'static [Rule] {
    static RULES: OnceLock<Vec<Rule>> = OnceLock::new();
    RULES.get_or_init(|| parse_rules(RULES_JSON).expect("error-rules.json is invalid"))
}

/// The SQLSTATE for a server error text, or `None` when no rule matches.
pub(crate) fn for_server_text(text: &str) -> Option<&'static str> {
    let lower = text.to_lowercase();
    rules().iter().find(|r| lower.contains(&r.needle)).map(|r| r.sqlstate.as_str())
}

pub(crate) fn parse_rules(src: &str) -> Result<Vec<Rule>, String> {
    let doc = Json::parse(src)?;
    let rows = match doc.get("rules") { Some(Json::Arr(a)) => a, _ => return Err("no \"rules\" array".into()) };
    let mut out = Vec::new();
    for row in rows {
        let order = match row.get("rule_order") { Some(Json::Num(n)) => *n as i64, _ => return Err("rule without rule_order".into()) };
        let active = match row.get("is_active") { Some(Json::Bool(b)) => *b, _ => return Err(format!("rule {order}: no is_active")) };
        let needle = match row.get("match") { Some(Json::Str(s)) if !s.is_empty() => s.to_lowercase(), _ => return Err(format!("rule {order}: no match text")) };
        let code = match row.get("sqlstate") { Some(Json::Str(s)) => s.clone(), _ => return Err(format!("rule {order}: no sqlstate")) };
        if code.len() != 5 || !code.bytes().all(|b| b.is_ascii_alphanumeric()) {
            return Err(format!("rule {order}: sqlstate {code:?} is not 5 characters"));
        }
        if active { out.push(Rule { rule_order: order, needle, sqlstate: code }); }
    }
    out.sort_by_key(|r| r.rule_order);
    Ok(out)
}

/// A minimal JSON reader: the crate has no dependencies by design.
#[derive(Debug, Clone, PartialEq)]
/// A parsed JSON value. `Int` holds a whole number that an `f64` cannot
/// hold exactly (beyond 2^53): the BIGINT limits of `bulk-load.json`
/// (9223372036854775807) would otherwise round to 2^63, and a value of
/// 2^63 would pass the limit. Every other number is `Num`.
pub(crate) enum Json { Null, Bool(bool), Num(f64), Int(i128), Str(String), Arr(Vec<Json>), Obj(Vec<(String, Json)>) }

impl Json {
    pub(crate) fn get(&self, k: &str) -> Option<&Json> {
        match self { Json::Obj(m) => m.iter().find(|(n, _)| n == k).map(|(_, v)| v), _ => None }
    }
    pub(crate) fn parse(s: &str) -> Result<Json, String> {
        let b = s.as_bytes();
        let mut p = 0;
        let v = value(b, &mut p)?;
        ws(b, &mut p);
        if p != b.len() { return Err(format!("trailing data at byte {p}")); }
        Ok(v)
    }
}

fn ws(b: &[u8], p: &mut usize) { while *p < b.len() && b[*p].is_ascii_whitespace() { *p += 1; } }

fn value(b: &[u8], p: &mut usize) -> Result<Json, String> {
    ws(b, p);
    let lit = |p: &mut usize, w: &str, v: Json| -> Result<Json, String> {
        if b[*p..].starts_with(w.as_bytes()) { *p += w.len(); Ok(v) } else { Err(format!("bad literal at byte {p}")) }
    };
    match b.get(*p) {
        None => Err("unexpected end".into()),
        Some(b'n') => lit(p, "null", Json::Null),
        Some(b't') => lit(p, "true", Json::Bool(true)),
        Some(b'f') => lit(p, "false", Json::Bool(false)),
        Some(b'"') => string(b, p).map(Json::Str),
        Some(b'[') => {
            *p += 1;
            let mut a = Vec::new();
            ws(b, p);
            if b.get(*p) == Some(&b']') { *p += 1; return Ok(Json::Arr(a)); }
            loop {
                a.push(value(b, p)?);
                ws(b, p);
                match b.get(*p) { Some(b',') => *p += 1, Some(b']') => { *p += 1; return Ok(Json::Arr(a)); } _ => return Err(format!("bad array at byte {p}")) }
            }
        }
        Some(b'{') => {
            *p += 1;
            let mut m = Vec::new();
            ws(b, p);
            if b.get(*p) == Some(&b'}') { *p += 1; return Ok(Json::Obj(m)); }
            loop {
                ws(b, p);
                if b.get(*p) != Some(&b'"') { return Err(format!("bad key at byte {p}")); }
                let k = string(b, p)?;
                ws(b, p);
                if b.get(*p) != Some(&b':') { return Err(format!("no ':' at byte {p}")); }
                *p += 1;
                m.push((k, value(b, p)?));
                ws(b, p);
                match b.get(*p) { Some(b',') => *p += 1, Some(b'}') => { *p += 1; return Ok(Json::Obj(m)); } _ => return Err(format!("bad object at byte {p}")) }
            }
        }
        Some(_) => {
            let st = *p;
            while *p < b.len() && matches!(b[*p], b'-' | b'+' | b'.' | b'e' | b'E' | b'0'..=b'9') { *p += 1; }
            let text = std::str::from_utf8(&b[st..*p]).ok().ok_or_else(|| format!("bad value at byte {st}"))?;
            if let Ok(n) = text.parse::<i128>() {
                if n.unsigned_abs() > 1u128 << 53 { return Ok(Json::Int(n)); }
            }
            text.parse().ok().map(Json::Num).ok_or_else(|| format!("bad value at byte {st}"))
        }
    }
}

fn string(b: &[u8], p: &mut usize) -> Result<String, String> {
    *p += 1; // opening quote
    let mut out = Vec::new();
    loop {
        match b.get(*p) {
            None => return Err("unterminated string".into()),
            Some(b'"') => { *p += 1; return String::from_utf8(out).map_err(|e| e.to_string()); }
            Some(b'\\') => {
                let e = *b.get(*p + 1).ok_or("bad escape")?;
                *p += 2;
                match e {
                    b'"' | b'\\' | b'/' => out.push(e),
                    b'n' => out.push(b'\n'), b't' => out.push(b'\t'), b'r' => out.push(b'\r'),
                    b'b' => out.push(8), b'f' => out.push(12),
                    b'u' => {
                        let h = b.get(*p..*p + 4).and_then(|h| std::str::from_utf8(h).ok())
                            .and_then(|h| u32::from_str_radix(h, 16).ok()).ok_or("bad \\u escape")?;
                        *p += 4;
                        let c = char::from_u32(h).unwrap_or('\u{fffd}');
                        out.extend_from_slice(c.to_string().as_bytes());
                    }
                    _ => return Err(format!("bad escape at byte {p}")),
                }
            }
            Some(c) => { out.push(*c); *p += 1; }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The embedded table parses and holds the rows that the tests of the
    /// driver depend on.
    #[test]
    fn embedded_rules_parse_817() {
        let r = rules();
        assert!(r.len() >= 20, "{}", r.len());
        assert!(r.windows(2).all(|w| w[0].rule_order <= w[1].rule_order));
        assert_eq!(for_server_text("ERROR:  Relation does not exist X"), Some("42P01"));
        assert_eq!(for_server_text("ERROR:  no rule for this"), None);
    }

    /// The copy must equal the sync Python table (#337): one mapping for
    /// every driver. Change both files together.
    #[test]
    fn rules_match_the_python_table_817() {
        let py = concat!(env!("CARGO_MANIFEST_DIR"), "/../smartwire-python/driver-src/smartwire/error-rules.json");
        // The path is fixed when the test is built. A test binary that runs
        // on another machine (a Windows run of a cross-built binary) or a
        // crate from a registry has no repository: skip with a clear
        // message, as session::tests::catalog_copy_equals_the_source_980
        // does. In the repository a missing table is still a failure.
        let in_repo = std::path::Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/../../.git")).exists();
        if !in_repo {
            eprintln!("SKIPPED rules_match_the_python_table_817: not in the smartwire repository, so {py} cannot be compared");
            return;
        }
        let other = std::fs::read_to_string(py).expect("the Python table must be readable from the repo");
        assert_eq!(parse_rules(&other).unwrap(), parse_rules(RULES_JSON).unwrap(),
                   "src/error-rules.json differs from {py}");
    }

    /// The table is data: an inactive row does not fire, and the first
    /// active row in rule_order wins, whatever the row order in the file.
    #[test]
    fn rule_order_and_is_active_decide_817() {
        let src = r#"{"rules": [
            {"rule_order": 20, "is_active": true, "match": "boom", "sqlstate": "22000"},
            {"rule_order": 10, "is_active": true, "match": "BOOM here", "sqlstate": "42601"},
            {"rule_order": 5, "is_active": false, "match": "boom", "sqlstate": "XX000"}]}"#;
        let r = parse_rules(src).unwrap();
        let hit = |t: &str| { let l = t.to_lowercase(); r.iter().find(|x| l.contains(&x.needle)).map(|x| x.sqlstate.clone()) };
        assert_eq!(hit("ERROR: boom here").as_deref(), Some("42601"));
        assert_eq!(hit("ERROR: boom").as_deref(), Some("22000"));
        assert!(parse_rules(r#"{"rules":[{"rule_order":1,"is_active":true,"match":"x","sqlstate":"123"}]}"#).is_err());
    }
}
