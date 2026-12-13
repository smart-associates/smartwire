//! (#1014) Connection pools: the session-change allowlist that every pool
//! uses, and the adapters for r2d2, bb8 and deadpool (each behind its own
//! cargo feature).
//!
//! A pooled session goes to the next borrower only when it is the session
//! that a fresh connect gives. Three rules make that so:
//!
//! 1. A statement that can change the session marks the connection dirty
//!    ([`changes_session`], a fail-closed allowlist ported from the .NET
//!    driver, PR #1036). A dirty connection is discarded at checkin, never
//!    reused. [`crate::Connection::mark_session_dirty`] marks a change that
//!    the driver cannot see (a procedure called in a SELECT).
//! 2. An open transaction is rolled back at checkin. A failed ROLLBACK
//!    closes the connection, and the pool discards it.
//! 3. A health check: the socket must be idle (no EOF, no unexpected
//!    bytes) before the reuse, and [`crate::Connection::ping`] runs one
//!    round trip at checkout.
//!
//! See [`crate::Connection::recycle`] for the checkin steps.

/// The first keywords of the statements that cannot change the session.
/// CREATE and ALTER have extra checks in [`changes_session`].
const SESSION_SAFE: &[&str] = &[
    "SELECT", "WITH", "INSERT", "UPDATE", "DELETE", "TRUNCATE",
    "BEGIN", "START", "COMMIT", "END", "ROLLBACK", "ABORT",
    "SHOW", "EXPLAIN", "DROP", "GRANT", "REVOKE", "COMMENT", "GROOM", "GENERATE",
];

/// One token of SQL text outside comments: a word (upper case), a quoted
/// literal or identifier (`'` or `"`, its text dropped), or one other
/// character. `;` separates statements.
#[derive(Debug, PartialEq)]
enum Tok { Word(String), Quoted, Other(u8) }

/// The statements of `sql` as token lists. `None` when a literal, a quoted
/// identifier or a block comment does not end: the caller then fails closed.
fn statements(sql: &str) -> Option<Vec<Vec<Tok>>> {
    let b = sql.as_bytes();
    let (mut out, mut cur) = (Vec::new(), Vec::new());
    let mut i = 0;
    while i < b.len() {
        let c = b[i];
        if c.is_ascii_whitespace() { i += 1; }
        else if c == b'-' && b.get(i + 1) == Some(&b'-') {
            while i < b.len() && b[i] != b'\n' { i += 1; }
        } else if c == b'/' && b.get(i + 1) == Some(&b'*') {
            i = crate::sqllex::skip_block_comment(b, i)?;
        } else if c == b'\'' || c == b'"' {
            let mut j = i + 1;
            loop {
                if j >= b.len() { return None; }
                if b[j] == c {
                    if b.get(j + 1) == Some(&c) { j += 2; continue; }
                    break;
                }
                j += 1;
            }
            cur.push(Tok::Quoted);
            i = j + 1;
        } else if c.is_ascii_alphabetic() || c == b'_' || c >= 0x80 {
            let mut j = i;
            while j < b.len() && (b[j].is_ascii_alphanumeric() || b[j] == b'_' || b[j] == b'$' || b[j] >= 0x80) { j += 1; }
            cur.push(Tok::Word(sql[i..j].to_ascii_uppercase()));
            i = j;
        } else if c == b';' {
            out.push(std::mem::take(&mut cur));
            i += 1;
        } else {
            cur.push(Tok::Other(c));
            i += 1;
        }
    }
    out.push(cur);
    Some(out)
}

/// True when a statement of `sql` is COMMIT, ROLLBACK, END or ABORT (with
/// WORK or TRANSACTION). Text that the lexer cannot read counts as true: it
/// fails closed. Used by the `transaction()` guard.
pub(crate) fn ends_transaction(sql: &str) -> bool {
    let Some(stmts) = statements(sql) else { return true; };
    stmts.iter().any(|t| matches!(word(t.first()), "COMMIT" | "ROLLBACK" | "END" | "ABORT"))
}

fn word(t: Option<&Tok>) -> &str {
    match t { Some(Tok::Word(w)) => w, _ => "" }
}

/// (#1014, port of the .NET `ChangesSession`, #982 review S2) True when a
/// statement of `sql` can change the session. This is an allowlist and it
/// fails closed: a statement is clean only when its first keyword is in
/// the safe list, or it is a CREATE that is not CREATE TEMP / TEMPORARY /
/// GLOBAL / LOCAL, or an ALTER that is not ALTER SESSION. Every other
/// statement (SET, RESET, CALL, EXEC, EXECUTE, an unknown or a new
/// keyword, text the lexer cannot read) is a change. Measured on NPS 7.2
/// and 11.2: SELECT ... INTO TEMP [TABLE] t makes a temp table, so a
/// SELECT or WITH with INTO TEMP, TEMPORARY, GLOBAL or LOCAL is a change.
///
/// Why fail closed: a false change costs one new session, but a false
/// "clean" gives the next borrower a changed session and wrong data with
/// no error. Limit: a procedure called in a SELECT (`SELECT proc()`) is
/// not seen; call [`crate::Connection::mark_session_dirty`] after it.
pub fn changes_session(sql: &str) -> bool {
    let Some(stmts) = statements(sql) else { return true; };
    for t in &stmts {
        if t.is_empty() { continue; }
        let k = word(t.first());
        match k {
            "CREATE" => {
                if matches!(word(t.get(1)), "" | "TEMP" | "TEMPORARY" | "GLOBAL" | "LOCAL") { return true; }
            }
            "ALTER" => {
                if matches!(word(t.get(1)), "" | "SESSION") { return true; }
            }
            _ if !SESSION_SAFE.contains(&k) => return true,
            "SELECT" | "WITH" => {
                let into_temp = t.windows(2).any(|w| matches!(&w[0], Tok::Word(a) if a == "INTO")
                    && matches!(word(Some(&w[1])), "TEMP" | "TEMPORARY" | "GLOBAL" | "LOCAL"));
                if into_temp { return true; }
            }
            _ => {}
        }
    }
    false
}

#[cfg(test)]
mod tests {
    /// (#944 hardening) A nested block comment is one comment.
    #[test]
    fn block_comments_nest_944() {
        use super::changes_session;
        assert!(!changes_session("/* a /* b */ SET x = 1 */ SELECT 1"));
        assert!(changes_session("/* a /* b */ c */ SET x = 1"));
        assert!(changes_session("/* a /* b */ SELECT 1"), "no end: fail closed");
    }
    use super::*;

    /// (#1014) The allowlist fails closed: every statement that is not on
    /// it, and every text the lexer cannot read, is a change.
    #[test]
    fn session_change_allowlist_fails_closed_1014() {
        for q in ["SET TIME ZONE 'UTC'", "set nz_encoding to 'utf8'", "RESET ALL", "CALL p()", "EXEC p()",
                  "EXECUTE p()", "ALTER SESSION SET PRIORITY TO LOW", "alter session", "CREATE TEMP TABLE t (a int)",
                  "create temporary table t as select 1", "CREATE GLOBAL TEMPORARY TABLE t (a int)",
                  "CREATE LOCAL TEMP TABLE t (a int)", "CREATE", "SELECT 1 INTO TEMP t",
                  "select * into temporary table t from x", "WITH a AS (SELECT 1) SELECT * INTO TEMP t FROM a",
                  "SELECT 1; SET x = 1", "-- c\nSET x = 1", "/* c */ CALL p()", "LOCK TABLE t", "NEWKEYWORD x",
                  "(SELECT 1)", "SELECT 'unterminated", "SELECT /* open", "SELECT \"open",
                  "select 1 into /* c */ temp t", "SELECT 1 INTO\nLOCAL TABLE t"] {
            assert!(changes_session(q), "must be a change: {q:?}");
        }
        for q in ["SELECT 1", "select * from t where a = 'SET x'", "INSERT INTO t SELECT 1", "UPDATE t SET a = 1",
                  "DELETE FROM t", "TRUNCATE t", "BEGIN", "COMMIT", "ROLLBACK", "SHOW TIME ZONE", "EXPLAIN SELECT 1",
                  "DROP TABLE t", "GRANT SELECT ON t TO u", "CREATE TABLE t (a int)", "create view v as select 1",
                  "ALTER TABLE t ADD COLUMN b int", "SELECT 'INTO TEMP t'", "SELECT 1 AS \"INTO\", 2 AS temp",
                  "select 1;", " ; ;select 1", "-- only a comment", "GENERATE STATISTICS ON t", "GROOM TABLE t",
                  "SELECT a INTO t FROM x", "WITH a AS (SELECT 1) SELECT * FROM a", ""] {
            assert!(!changes_session(q), "must be clean: {q:?}");
        }
    }
}

/// (#1014) The checkin of a sync connection: true when the pool must
/// discard it. A discard for a reason other than a session change is
/// worth a warning (a lost link, a failed ROLLBACK).
#[cfg(feature = "r2d2")]
fn discard_at_checkin(conn: &mut crate::Connection) -> bool {
    match conn.recycle() {
        Ok(()) => false,
        Err(e) => {
            if !conn.session_changed() {
                eprintln!("WARNING: smartwire: the pool discards a connection: {}", e.message());
            }
            true
        }
    }
}

/// (#1014) The r2d2 adapter for the sync [`crate::Connection`] (feature
/// `r2d2`). Checkout runs [`crate::Connection::ping`] (when r2d2's
/// `test_on_check_out` is on, its default); checkin runs
/// [`crate::Connection::recycle`] in r2d2's `has_broken`, so an open
/// transaction is rolled back and a changed session is discarded before
/// the next borrower.
///
/// ```no_run
/// # use smartwire_rs::{ConnectOpts, pool::R2d2Manager};
/// let pool = r2d2::Pool::builder().max_size(8)
///     .build(R2d2Manager::new(ConnectOpts::new("nps-host", "DEV", "admin", "pw"))).unwrap();
/// let mut conn = pool.get().unwrap();
/// conn.query("SELECT 1").unwrap();
/// ```
#[cfg(feature = "r2d2")]
#[derive(Debug, Clone)]
pub struct R2d2Manager { opts: crate::ConnectOpts }

#[cfg(feature = "r2d2")]
impl R2d2Manager {
    pub fn new(opts: crate::ConnectOpts) -> Self { R2d2Manager { opts } }
}

#[cfg(feature = "r2d2")]
impl ::r2d2::ManageConnection for R2d2Manager {
    type Connection = crate::Connection;
    type Error = crate::Error;
    fn connect(&self) -> crate::Result<crate::Connection> { crate::Connection::connect(&self.opts) }
    fn is_valid(&self, conn: &mut crate::Connection) -> crate::Result<()> { conn.ping() }
    fn has_broken(&self, conn: &mut crate::Connection) -> bool { discard_at_checkin(conn) }
}

/// (#1014) The bb8 adapter for [`crate::AsyncConnection`] (feature `bb8`).
/// Checkout runs [`crate::AsyncConnection::ping`] (bb8's
/// `test_on_check_out`, on by default). bb8's checkin hook `has_broken`
/// cannot await, so at checkin the adapter discards a connection that is
/// closed, has a changed session or still runs a call (a dropped future),
/// and queues [`crate::Connection::recycle`] on the connection thread for
/// every other one. The connection thread runs that ROLLBACK and reset
/// before any call of the next borrower. When it fails, it closes the
/// connection, and the checkout health check discards it. Keep
/// `test_on_check_out` on.
#[cfg(feature = "bb8")]
#[derive(Debug, Clone)]
pub struct Bb8Manager { opts: crate::ConnectOpts }

#[cfg(feature = "bb8")]
impl Bb8Manager {
    pub fn new(opts: crate::ConnectOpts) -> Self { Bb8Manager { opts } }
}

#[cfg(feature = "bb8")]
impl ::bb8::ManageConnection for Bb8Manager {
    type Connection = crate::AsyncConnection;
    type Error = crate::Error;
    async fn connect(&self) -> crate::Result<crate::AsyncConnection> { crate::AsyncConnection::connect(&self.opts).await }
    async fn is_valid(&self, conn: &mut crate::AsyncConnection) -> crate::Result<()> { conn.ping().await }
    fn has_broken(&self, conn: &mut crate::AsyncConnection) -> bool {
        if conn.is_closed() || conn.session_changed() || conn.is_busy() { return true; }
        !conn.recycle_in_order()
    }
}

/// (#1014) The deadpool adapter for [`crate::AsyncConnection`] (feature
/// `deadpool`). deadpool has no checkin hook: it runs `recycle` when it
/// lends a connection again. So [`crate::Connection::recycle`] (ROLLBACK
/// of an open transaction, discard of a changed session, the idle check)
/// runs at that next checkout, and a transaction that a borrower left open
/// stays open until then. Commit or roll back before you drop the object.
#[cfg(feature = "deadpool")]
#[derive(Debug, Clone)]
pub struct DeadpoolManager { opts: crate::ConnectOpts }

#[cfg(feature = "deadpool")]
impl DeadpoolManager {
    pub fn new(opts: crate::ConnectOpts) -> Self { DeadpoolManager { opts } }
}

#[cfg(feature = "deadpool")]
impl ::deadpool::managed::Manager for DeadpoolManager {
    type Type = crate::AsyncConnection;
    type Error = crate::Error;
    async fn create(&self) -> crate::Result<crate::AsyncConnection> { crate::AsyncConnection::connect(&self.opts).await }
    async fn recycle(&self, conn: &mut crate::AsyncConnection, _: &::deadpool::managed::Metrics)
        -> ::deadpool::managed::RecycleResult<crate::Error> {
        if conn.is_busy() {
            return Err(::deadpool::managed::RecycleError::message("a dropped call still runs on the connection"));
        }
        conn.recycle().await.map_err(::deadpool::managed::RecycleError::Backend)
    }
}

#[cfg(all(test, any(feature = "r2d2", feature = "bb8", feature = "deadpool")))]
mod adapter_tests;
