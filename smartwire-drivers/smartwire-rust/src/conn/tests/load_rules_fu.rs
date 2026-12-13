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

// ---- TRANSACTION GUARD RULE (review of go #1113 round 2) ---------------------

/// A fake that follows BEGIN, COMMIT and ROLLBACK, holds SLOW until a cancel
/// comes, fails BAD, and answers any other statement with one row.
fn tx_server() -> crate::testsrv::FakeNps {
    use crate::testsrv::{answer, failed, rows, Reply};
    crate::testsrv::fake_nps(|q| match q {
        "BEGIN" => Reply::Now(answer(&["BEGIN"])),
        "COMMIT" => Reply::Now(answer(&["COMMIT"])),
        "ROLLBACK" => Reply::Now(answer(&["ROLLBACK"])),
        "SLOW" => Reply::UntilCancel,
        "BAD" => Reply::Now(failed("ERROR:  boom")),
        q => Reply::Now(rows(&[q])),
    })
}

/// The guard of transaction() refuses COMMIT/ROLLBACK TEXT of the caller
/// only. The driver's own COMMIT and ROLLBACK (the API calls, the block end,
/// the rollback after a cancel or a timeout) never meet it.
#[test]
fn own_commit_and_rollback_never_meet_the_guard() {
    // A timeout inside the block, then the API rollback() through the
    // block (a helper that takes &mut Connection): ROLLBACK is sent.
    let srv = tx_server();
    let mut c = Connection::connect(&srv.opts()).unwrap();
    {
        let mut tx = c.transaction().unwrap();
        tx.set_query_timeout(Some(std::time::Duration::from_millis(300)));
        let e = tx.query("SLOW").unwrap_err();
        assert_eq!(e.sqlstate(), Some("57014"), "{e}");
        tx.set_query_timeout(None);
        let helper = |conn: &mut Connection| conn.rollback();
        helper(&mut tx).expect("the API rollback() inside the block must not meet the text guard");
        assert!(!tx.in_transaction());
        // The guard still refuses the text of the caller.
        assert!(tx.execute("ROLLBACK").unwrap_err().message().contains("refused inside transaction()"));
    }
    assert_eq!(srv.sent().iter().filter(|q| *q == "ROLLBACK").count(), 1, "{:?}", srv.sent());
    assert_eq!(c.query("SELECT 1").map(|_| ()).err().map(|e| e.to_string()), None, "the connection stays usable");

    // A cancel inside the block, then the API commit(): the transaction
    // failed, so the driver sends its own ROLLBACK and returns 40000.
    let srv = tx_server();
    let mut c = Connection::connect(&srv.opts()).unwrap();
    {
        let mut tx = c.transaction().unwrap();
        let h = tx.cancel_handle().expect("a cancel handle");
        let th = std::thread::spawn(move || { std::thread::sleep(std::time::Duration::from_millis(300)); h.cancel() });
        let e = tx.query("SLOW").unwrap_err();
        assert!(matches!(th.join().unwrap(), Ok(true)));
        assert_eq!(e.sqlstate(), Some("57014"), "{e}");
        let helper = |conn: &mut Connection| conn.commit();
        let e = helper(&mut tx).unwrap_err();
        assert_eq!(e.sqlstate(), Some("40000"), "{e}");
        assert!(!e.message().contains("refused inside transaction()"), "the driver's own ROLLBACK met the guard: {e}");
        assert!(!tx.in_transaction());
    }
    assert_eq!(srv.sent().last().map(String::as_str), Some("ROLLBACK"), "{:?}", srv.sent());
    assert!(c.query("SELECT 1").is_ok());

    // A timeout inside the block and the block end: the drop rolls back.
    let srv = tx_server();
    let mut c = Connection::connect(&srv.opts()).unwrap();
    {
        let mut tx = c.transaction().unwrap();
        tx.set_query_timeout(Some(std::time::Duration::from_millis(300)));
        assert!(tx.query("SLOW").is_err());
        tx.set_query_timeout(None);
    }
    assert_eq!(srv.sent().last().map(String::as_str), Some("ROLLBACK"), "{:?}", srv.sent());
    assert!(!c.in_transaction());
    assert!(c.query("SELECT 1").is_ok());
}
