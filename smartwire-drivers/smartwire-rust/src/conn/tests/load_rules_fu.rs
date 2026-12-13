//! The cross-driver rules from the reviews of #1117, #1126, go #1113 and
//! python-async #1112, checked for the Rust driver after its bulk load
//! (PR #1118, PR #1127). Each test fails when its fix is removed.

use super::*;

// ---- QUOTED SET NAME (review of #1126) ---------------------------------------

/// NPS accepts SET "DATESTYLE" TO 'SQL' and SET "datestyle" TO 'SQL' (proven
/// live on 7.2 and 11.2), and the date parse of the driver then breaks. The
/// guard reads a double-quoted name by its content, case-insensitive, with
/// "" as one quote.
#[test]
fn quoted_datestyle_name_is_refused() {
    for sql in [
        r#"SET "DATESTYLE" TO 'SQL'"#,
        r#"SET "datestyle" TO 'SQL'"#,
        r#"SET "DateStyle" = 'ISO'"#,
        r#"SET SESSION "DATESTYLE" TO 'SQL'"#,
        r#"SET LOCAL "DATESTYLE" TO 'SQL'"#,
        r#"/* c */ SET "DATESTYLE" TO 'SQL'"#,
        "-- c\nSET \"DATESTYLE\" TO 'SQL'",
        "-- c\rSET \"datestyle\" TO 'SQL'",
        r#"SELECT 1; SET "DATESTYLE" TO 'SQL'"#,
        r#"ALTER SESSION SET "DATESTYLE" TO 'SQL'"#,
    ] {
        assert!(sets_datestyle(sql), "not refused: {sql}");
        let e = refuse_set_datestyle(sql).unwrap_err();
        assert!(e.message().contains("SET DATESTYLE is refused"), "{sql}: {}", e.message());
    }
    // Other quoted names, a doubled quote and a literal are not DATESTYLE.
    for sql in [
        r#"SET "DATESTYLEX" TO 'SQL'"#,
        r#"SET "DATE""STYLE" TO 'SQL'"#,
        r#"SET "TIMEZONE" TO 'UTC'"#,
        r#"SELECT 'SET "DATESTYLE" TO x'"#,
        r#"SELECT "DATESTYLE" FROM t"#,
        r#"SET "DATESTYLE"#,
    ] {
        assert!(!sets_datestyle(sql), "refused in error: {sql}");
    }
}

/// The refusal reaches the API: nothing is sent to the server.
#[test]
fn quoted_datestyle_name_sends_nothing() {
    let srv = crate::testsrv::fake_nps(|q| crate::testsrv::Reply::Now(crate::testsrv::rows(&[q])));
    let mut c = Connection::connect(&srv.opts()).unwrap();
    for sql in [r#"SET "DATESTYLE" TO 'SQL'"#, r#"SET "datestyle" TO 'SQL'"#] {
        assert!(c.execute(sql).is_err(), "{sql}");
        assert!(c.query(sql).is_err(), "{sql}");
        assert!(c.query_all(sql).is_err(), "{sql}");
    }
    assert_eq!(srv.sent(), Vec::<String>::new(), "a refused SET reached the server");
}
