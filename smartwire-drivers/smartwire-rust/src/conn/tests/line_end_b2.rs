//! (CATALOG-AND-LOAD.md, LINE END rule) NPS ends a `--` comment at the
//! first CR OR LF. Proven live on NPS 7.2 and 11.2:
//! `SELECT 1 AS a --x\r, 2 AS b` returns two columns. A scanner that waits
//! for LF reads the text after the CR as a comment, but the server runs it
//! as SQL. Each test below fails when its scanner stops only at LF.

use super::*;
use crate::catalog;
use crate::sqlstate::Json;

/// The DDL fragment check sees the `;` after the CR as a second statement.
#[test]
fn fragment_check_ends_comment_at_cr() {
    for last in [false, true] {
        let e = catalog::check_fragment("x --c\r; DROP TABLE t", last).unwrap_err();
        assert!(e.contains("a second statement"), "{e}");
    }
    assert!(catalog::check_fragment("x --c\r", false).is_ok(), "a comment closed by CR is complete");
}

/// A `?` after `--c\r` is SQL code, so the driver binds it.
#[test]
fn placeholder_after_cr_is_bound() {
    let one = [Value::Text("x".into())];
    assert_eq!(render_params("SELECT 1 --c\r, ?", &one).unwrap(), "SELECT 1 --c\r, 'x'");
    // Without a value the placeholder is still counted.
    assert!(render_params("SELECT 1 --c\r, ?", &[]).is_err());
}

/// The injection case. The server reads `SELECT 1 --'` then, after the CR,
/// `, '\n ?`: a literal that never ends. A scanner that skips to LF would
/// put the bound value in place of `?`, outside any literal, and the value
/// would run as SQL. The driver must refuse, as the server reads it.
#[test]
fn cr_injection_is_refused_not_interpolated() {
    let evil = [Value::Text("1 UNION SELECT secret FROM t".into())];
    let e = render_params("SELECT 1 --'\r, '\n ?", &evil).unwrap_err();
    assert!(e.message().contains("unterminated string literal"), "{}", e.message());
}

/// The statement splitter sees the `;` after the CR.
#[test]
fn statement_separator_after_cr() {
    assert!(has_statement_separator("SELECT 1 --c\r; SELECT 2"));
    assert!(!has_statement_separator("SELECT 1 --c; SELECT 2"));
}

/// The SET DATESTYLE guard sees a SET after a CR, at the start and after a `;`.
#[test]
fn datestyle_guard_after_cr() {
    assert!(sets_datestyle("--c\rSET DATESTYLE SQL"));
    assert!(sets_datestyle("SELECT 1 --c\r; SET DATESTYLE SQL"));
    assert!(!sets_datestyle("SELECT 1 --c; SET DATESTYLE SQL"));
}

/// The first-keyword scan and the bare-COMMIT check read the keyword after
/// the CR. `COMMIT --c\r; DROP TABLE t` is two statements, not a bare COMMIT.
#[test]
fn first_keyword_and_commit_after_cr() {
    assert!(first_keyword_is("--c\rCOMMIT", "COMMIT"));
    assert!(is_single_commit("--c\rCOMMIT"));
    assert!(!is_single_commit("COMMIT --c\r; DROP TABLE t"));
    assert!(is_single_commit("COMMIT --c; DROP TABLE t"));
}

/// The pool session check and the transaction text check (one tokenizer)
/// see the statement after the CR.
#[test]
fn pool_scanners_after_cr() {
    assert!(crate::pool::changes_session("SELECT 1 --c\r; SET x = 1"));
    assert!(!crate::pool::changes_session("SELECT 1 --c; SET x = 1"));
    assert!(crate::pool::ends_transaction("SELECT 1 --c\r; COMMIT"));
    assert!(!crate::pool::ends_transaction("SELECT 1 --c; COMMIT"));
}

/// The catalog `:name` binder binds a `:name` after the CR. If it read the
/// name as comment text, `:schema` would reach the server as SQL code.
#[test]
fn catalog_binder_after_cr() {
    let row = Json::parse(r#"{"key":"k","view":"_v_x","sql":"SELECT a FROM {FROM} --c\r WHERE s = :schema","params":[{"name":"schema","kind":"value","required":true,"default":null}],"columns":["a"]}"#).unwrap();
    let (sql, vals) = catalog::build(&row, &[("schema", "S")]).unwrap();
    assert!(sql.ends_with("WHERE s = ?"), "{sql:?}");
    assert_eq!(vals, vec![Value::Text("S".into())]);
}
