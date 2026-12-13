//! Unit tests of private parts of the bulk load (`conn::load`) for the
//! cross-driver rules after PR #1118 and PR #1127.

use super::*;

// ---- EXCEPTION PRIVACY (review of jdbc #1117) --------------------------------

/// (SERVER REASON CLASS) A reason that holds a letters-only value: no part of
/// it is in the text of a message. The full reason stays in the bad row.
#[test]
fn bad_row_text_holds_no_part_of_the_reason() {
    let bad = [BadRow { row: 4, line: None, column: "N".into(), column_type: "INTEGER".into(),
                        reason: "Bad numeric value Smith in column 3".into() }];
    let text = describe(&bad);
    assert!(!text.contains("Smith") && !text.contains("Bad numeric"), "{text}");
    assert!(text.contains("row 4") && text.contains("column N") && text.contains("refused by the server"), "{text}");
    assert!(describe_full(&bad).contains("Smith"), "the full reason is for DEBUG");
}

/// A CSV value that no text rule reads, and a character after a closing
/// quote: the error does not hold the value.
#[test]
fn csv_errors_hold_no_value() {
    let rules = TextRules(vec![(Regex::new("^[0-9]+$", false).unwrap(), Kind::Integer)]);
    let e = rules.kind("SECRET_7").unwrap_err();
    assert!(!e.message().contains("SECRET_7") && e.message().contains("8 characters"), "{e}");

    let dir = std::env::temp_dir().join(format!("sw-fu-csvq-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("q.csv");
    std::fs::write(&path, "a,b\n\"x\"Z,2\n").unwrap();
    let rd = CsvReader { path: path.clone(), delimiter: ',', quote: Some('"'),
                         rules: CsvRules { strip_bom: true, skip_empty_lines: true } };
    let e = rd.each(&mut |_, _| Ok(true)).unwrap_err();
    assert!(e.message().contains("U+005A") && !e.message().contains("'Z'"), "{e}");
    let _ = std::fs::remove_dir_all(&dir);
}

// ---- RULE KEYS (contract 7.5 rule 11) ----------------------------------------

/// The shipped file with one text replaced, parsed.
fn doc_with(from: &str, to: &str) -> Json {
    let text = include_str!("../../bulk-load.json");
    assert!(text.contains(from), "the shipped file has no {from:?}");
    Json::parse(&text.replacen(from, to, 1)).unwrap()
}

#[test]
fn shipped_rules_file_passes_the_key_check() {
    check_document(document().unwrap()).unwrap();
}

/// One bad copy of the file for each of the five checks: the file is refused.
#[test]
fn rule_keys_are_refused() {
    let cases = [
        ("(a) stat", r#""stat": "min_value""#, r#""stat": "min_valu""#),
        ("(a) limit key", r#"{"stat": "precision", "max": 38}"#, r#"{"stat": "precision", "maxx": 38}"#),
        ("(b) template", "NUMERIC({precision},{scale})", "NUMERIC({precison},{scale})"),
        ("(c) option", "{logdir}", "{log_dir}"),
        ("(d) ignore_case", r#""ignore_case": true"#, r#""ignore_case": "yes""#),
        ("(e) escape", r#""escape": "\\""#, r#""escape": "\\\\""#),
    ];
    for (what, from, to) in cases {
        let text = include_str!("../../bulk-load.json");
        if !text.contains(from) { panic!("{what}: the shipped file lacks {from:?}"); }
        let doc = doc_with(from, to);
        let e = check_document(&doc).expect_err(what);
        assert!(e.message().contains("does not implement it"), "{what}: {}", e.message());
    }
}

/// A row that is switched off may name a value that the driver does not know.
#[test]
fn inactive_rows_are_not_key_checked() {
    let doc = doc_with(r#""kind": "integer", "template": "BIGINT""#, r#""kind": "integer", "template": "BIGINT{nope}""#);
    // The BIGINT row is active, so this one is refused ...
    assert!(check_document(&doc).is_err());
    // ... and the same text in a row with is_active false is not.
    let text = include_str!("../../bulk-load.json");
    let i = text.find(r#""kind": "integer", "template": "BIGINT""#).unwrap();
    let start = text[..i].rfind("{\"rule_order\"").unwrap();
    let mut t = text.to_string();
    let row_end = i;
    let head = &text[start..row_end];
    let off = head.replacen("\"is_active\": true", "\"is_active\": false", 1);
    t.replace_range(start..row_end, &off);
    let t = t.replacen(r#""template": "BIGINT""#, r#""template": "BIGINT{nope}""#, 1);
    check_document(&Json::parse(&t).unwrap()).unwrap();
}

/// (TYPE-RULE MESSAGE) The error that no type rule fits names no min_value or
/// max_value: they are field values.
#[test]
fn no_type_rule_message_holds_a_value() {
    let n = "1234567890123456789012345678901234567890";
    assert_eq!(n.len(), 40);
    let mut c = Col::new("A".to_string(), None);
    c.kinds.insert(Kind::Integer);
    c.observe_int_text(n);
    let e = type_for(document().unwrap(), &[11, 2], &c, "integer", "load_rows");
    let e = e.expect_err("40 digits fit no type rule");
    {
        assert!(!e.message().contains("min_value") && !e.message().contains("max_value") && !e.message().contains("1234567"),
                "{}", e.message());
    }
}

/// (EXCEPTION PRIVACY) A date outside the years 1 to 9999 is refused, and the
/// message holds no part of the date (the year 12345 is a value).
#[test]
fn date_error_holds_no_year() {
    let d = crate::Date::new(12345, 6, 7).expect("a date with a large year");
    let e = date_text(d).unwrap_err();
    assert!(!e.contains("12345") && !e.contains("06") , "{e}");
}
