//! (CATALOG-AND-LOAD.md section 6) The small API: `status_message`,
//! `ConnectOpts::with_on_connect` and the rules of `transaction()`. They run
//! against the fake server of `testsrv`: the real connect and the real
//! statement path, with no appliance.

use crate::testsrv::{answer, fake_nps, failed, rows, FakeNps, Reply};
use crate::{ConnectOpts, Connection};

/// A fake server that follows BEGIN, COMMIT and ROLLBACK with their tags,
/// answers INSERT with "INSERT 0 5", BAD with an error, and any other
/// statement with one row.
fn server() -> FakeNps {
    fake_nps(|q| Reply::Now(match q {
        "BEGIN" => answer(&["BEGIN"]),
        "COMMIT" => answer(&["COMMIT"]),
        "ROLLBACK" => answer(&["ROLLBACK"]),
        "INSERT" => answer(&["INSERT 0 5"]),
        "CREATE" => answer(&["CREATE TABLE"]),
        "BAD" => failed("ERROR:  boom"),
        q => rows(&[q]),
    }))
}

/// The tag of the last statement is readable; a statement that failed, and
/// a statement that has no tag yet, leave `None` (never an old tag).
#[test]
fn status_message_is_the_last_command_tag() {
    let srv = server();
    let mut c = Connection::connect(&srv.opts()).unwrap();
    assert_eq!(c.status_message(), None, "no statement yet");
    c.execute("INSERT").unwrap();
    assert_eq!(c.status_message(), Some("INSERT 0 5"));
    c.execute("CREATE").unwrap();
    assert_eq!(c.status_message(), Some("CREATE TABLE"));
    assert!(c.execute("BAD").is_err());
    assert_eq!(c.status_message(), None, "a failed statement must not show the tag of the one before");
}

/// The function runs after the login and before connect returns; it runs
/// for each new connection.
#[test]
fn on_connect_runs_on_each_new_connection() {
    let srv = server();
    let opts = srv.opts().with_on_connect(|c| { c.execute("SET x = 1")?; Ok(()) });
    let c1 = Connection::connect(&opts).unwrap();
    assert_eq!(srv.sent(), ["SET x = 1"], "the function ran before connect returned");
    assert!(!c1.in_transaction());
    assert!(!c1.session_dirty, "the statements of the function are the base session");
    let _c2 = Connection::connect(&opts).unwrap();
    assert_eq!(srv.sent(), ["SET x = 1", "SET x = 1"]);
}

/// An error of the function reaches the caller as it is: no connection.
#[test]
fn on_connect_error_reaches_the_caller() {
    let srv = server();
    let opts = srv.opts().with_on_connect(|c| { c.execute("BAD")?; Ok(()) });
    let e = Connection::connect(&opts).err().expect("connect must fail");
    assert!(e.message().contains("boom"), "{}", e.message());
    let opts = srv.opts().with_on_connect(|_| Err(crate::Error::new("my own refusal")));
    assert_eq!(Connection::connect(&opts).err().unwrap().message(), "my own refusal");
}

/// A function that leaves a transaction open fails the connect; the driver
/// rolls the transaction back first.
#[test]
fn on_connect_with_an_open_transaction_is_refused() {
    let srv = server();
    let opts = srv.opts().with_on_connect(|c| c.begin());
    let e = Connection::connect(&opts).err().expect("connect must fail");
    assert_eq!(e.sqlstate(), Some("25001"), "{}", e.message());
    assert_eq!(srv.sent(), ["BEGIN", "ROLLBACK"]);
    // A function that commits is fine.
    let opts = srv.opts().with_on_connect(|c| { c.begin()?; c.commit() });
    assert!(Connection::connect(&opts).is_ok());
}

/// Nested, COMMIT and ROLLBACK inside the guard are refused and nothing is
/// sent; commit and rollback of the guard work; a drop rolls back.
#[test]
fn transaction_guard_rules() {
    let srv = server();
    let mut c = Connection::connect(&srv.opts()).unwrap();
    {
        let mut tx = c.transaction().unwrap();
        for sql in ["COMMIT", "rollback", "END", "ABORT", "SELECT 1; COMMIT", "/* x */ COMMIT WORK", "SELECT 'a' /* ' */ ; ROLLBACK"] {
            let e = tx.execute(sql).unwrap_err();
            assert!(e.message().contains("refused inside transaction()"), "{sql}: {}", e.message());
        }
        // Words in a literal, a comment and a name are not statements.
        tx.query("SELECT 'COMMIT; ROLLBACK' /* COMMIT */").unwrap();
        let e = tx.transaction().err().expect("nested must fail");
        assert_eq!(e.sqlstate(), Some("25001"), "{}", e.message());
        tx.commit().unwrap();
    }
    assert_eq!(srv.sent(), ["BEGIN", "SELECT 'COMMIT; ROLLBACK' /* COMMIT */", "COMMIT"]);
    // The guard is gone: SQL text works again.
    c.execute("COMMIT").unwrap();         // not refused: no guard lives
    // A drop rolls back and removes the refusal.
    { let _tx = c.transaction().unwrap(); }
    assert_eq!(srv.sent().last().map(String::as_str), Some("ROLLBACK"));
    c.begin().unwrap();
    c.execute("COMMIT").unwrap();
    // An explicit rollback.
    let tx = c.transaction().unwrap();
    tx.rollback().unwrap();
    assert!(!c.in_transaction());
}

/// A transaction that failed does not commit: the guard reports it.
#[test]
fn transaction_guard_commit_of_a_failed_transaction_is_an_error() {
    let srv = server();
    let mut c = Connection::connect(&srv.opts()).unwrap();
    let mut tx = c.transaction().unwrap();
    assert!(tx.execute("BAD").is_err());
    let e = tx.commit().unwrap_err();
    assert_eq!(e.sqlstate(), Some("40000"), "{}", e.message());
    assert!(!c.in_transaction());
    assert_eq!(srv.sent().last().map(String::as_str), Some("ROLLBACK"));
    let _ = ConnectOpts::default();
}
