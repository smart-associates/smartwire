//! Unit tests of private parts of the bulk load (`conn::load`) for the
//! cross-driver rules after PR #1118 and PR #1127.

use super::*;

// ---- EXCEPTION PRIVACY (review of jdbc #1117) --------------------------------

/// The error class of an NPS reason is the text before the quoted field.
#[test]
fn error_class_drops_the_field() {
    assert_eq!(error_class("text field too long for column, \"toolong\"[o]"), "text field too long for column");
    assert_eq!(error_class("month greater than 12, \"2024-13-45\""), "month greater than 12");
    assert_eq!(error_class("bad value: 'abc'"), "bad value");
    assert_eq!(error_class("no quote here"), "no quote here");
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
