//! (#1014) The pool adapters against the fake server: rollback at
//! checkin, discard of a changed session, health check at checkout.

#![allow(unused_imports)]
use super::*;
use crate::testsrv::{answer, fake_nps, rows, FakeNps, Reply};
use std::sync::atomic::Ordering;
use std::time::Duration;

fn server() -> FakeNps {
    fake_nps(|q| Reply::Now(match q.split_whitespace().next().unwrap_or("") {
        "SELECT" => rows(&["1"]),
        "BEGIN" => answer(&["BEGIN"]),
        "ROLLBACK" => answer(&["ROLLBACK"]),
        "INSERT" => answer(&["INSERT 0 1"]),
        _ => answer(&["SET VARIABLE"]),
    }))
}

fn wait_logins(srv: &FakeNps, n: usize) {
    for _ in 0..200 {
        if srv.logins.load(Ordering::SeqCst) >= n { return; }
        std::thread::sleep(Duration::from_millis(10));
    }
}

/// (#1014) r2d2: an open transaction is rolled back at checkin and the
/// session is reused; a changed session is discarded; checkout pings.
#[cfg(feature = "r2d2")]
#[test]
fn r2d2_checkin_rolls_back_and_discards_a_changed_session_1014() {
    let srv = server();
    let pool = ::r2d2::Pool::builder().max_size(1).build(R2d2Manager::new(srv.opts())).unwrap();
    {
        let mut c = pool.get().unwrap();
        c.begin().unwrap();
        c.execute("INSERT INTO t VALUES (1)").unwrap();
    }
    {
        let c = pool.get().unwrap();
        assert!(!c.in_transaction(), "the next borrower gets no open transaction");
    }
    assert_eq!(srv.logins.load(Ordering::SeqCst), 1, "the clean session was reused");
    assert_eq!(srv.sent(), ["SELECT 1", "BEGIN", "INSERT INTO t VALUES (1)", "ROLLBACK", "SELECT 1"]);
    {
        let mut c = pool.get().unwrap();
        c.execute("SET TIME ZONE 'UTC'").unwrap();
    }
    let c = pool.get().unwrap();
    assert!(!c.session_changed());
    wait_logins(&srv, 2);
    assert_eq!(srv.logins.load(Ordering::SeqCst), 2, "the changed session was discarded");
}

/// (#1014) bb8: the same rules for the async connection.
#[cfg(feature = "bb8")]
#[tokio::test]
async fn bb8_checkin_rolls_back_and_discards_a_changed_session_1014() {
    let srv = server();
    let pool = ::bb8::Pool::builder().max_size(1).build(Bb8Manager::new(srv.opts())).await.unwrap();
    {
        let mut c = pool.get().await.unwrap();
        c.begin().await.unwrap();
        c.execute("INSERT INTO t VALUES (1)").await.unwrap();
    }
    {
        let mut c = pool.get().await.unwrap();
        assert!(!c.in_transaction().await.unwrap(), "the next borrower gets no open transaction");
    }
    assert_eq!(srv.logins.load(Ordering::SeqCst), 1, "the clean session was reused");
    assert_eq!(srv.sent(), ["SELECT 1", "BEGIN", "INSERT INTO t VALUES (1)", "ROLLBACK", "SELECT 1"]);
    {
        let mut c = pool.get().await.unwrap();
        c.execute("SET TIME ZONE 'UTC'").await.unwrap();
    }
    let c = pool.get().await.unwrap();
    assert!(!c.session_changed());
    assert_eq!(srv.logins.load(Ordering::SeqCst), 2, "the changed session was discarded");
}

/// (#1014) deadpool: recycle runs when the connection is lent again.
#[cfg(feature = "deadpool")]
#[tokio::test]
async fn deadpool_recycle_rolls_back_and_discards_a_changed_session_1014() {
    let srv = server();
    let pool: ::deadpool::managed::Pool<DeadpoolManager> =
        ::deadpool::managed::Pool::builder(DeadpoolManager::new(srv.opts())).max_size(1).build().unwrap();
    {
        let mut c = pool.get().await.unwrap();
        c.begin().await.unwrap();
        c.execute("INSERT INTO t VALUES (1)").await.unwrap();
    }
    {
        let mut c = pool.get().await.unwrap();
        assert!(!c.in_transaction().await.unwrap(), "the next borrower gets no open transaction");
    }
    assert_eq!(srv.logins.load(Ordering::SeqCst), 1, "the clean session was reused");
    assert_eq!(srv.sent(), ["BEGIN", "INSERT INTO t VALUES (1)", "ROLLBACK"]);
    {
        let mut c = pool.get().await.unwrap();
        c.execute("SET TIME ZONE 'UTC'").await.unwrap();
    }
    let c = pool.get().await.unwrap();
    assert!(!c.session_changed());
    assert_eq!(srv.logins.load(Ordering::SeqCst), 2, "the changed session was discarded");
}
