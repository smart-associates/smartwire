//! (#816) Live E2E of the drain_timeout option, light (safe on NPS 7.2): an
//! early end of a small stream drains the rest with no cancel, in and out of
//! a transaction, and the connection stays usable. Run:
//!   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=u SMARTWIRE_TEST_PASSWORD=p \
//!   SMARTWIRE_TEST_DB=<test-db> cargo run --example drain_816_e2e
//! It creates the table T816D_RS and drops it at the end.
use std::time::Duration;

use smartwire_rs::{ConnectOpts, Connection};

fn main() {
    let env = |k: &str| std::env::var(k).unwrap_or_default();
    let (hosts, user, pwd) = (env("SMARTWIRE_TEST_HOSTS"), env("SMARTWIRE_TEST_USER"), env("SMARTWIRE_TEST_PASSWORD"));
    let db = Some(env("SMARTWIRE_TEST_DB")).filter(|d| !d.is_empty()).unwrap_or_default();
    if hosts.is_empty() || user.is_empty() || db.is_empty() {
        println!("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD (and SMARTWIRE_TEST_DB)");
        std::process::exit(2);
    }
    let mut fails = 0;
    for (n, host) in hosts.split(',').enumerate() {
        println!("-- host {}", n + 1);
        let mut check = |ok: bool, what: &str| { if !ok { fails += 1; } println!("{} {what}", if ok { "ok  " } else { "FAIL" }); };
        let opts = ConnectOpts { drain_timeout: Duration::from_secs(5), ..ConnectOpts::new(host, &db, &user, &pwd) };
        let mut c = match Connection::connect(&opts) { Ok(c) => c, Err(e) => { check(false, &format!("connect: {}", e.message())); continue; } };
        check(c.drain_timeout() == Duration::from_secs(5), "drain_timeout from ConnectOpts");
        let _ = c.execute("DROP TABLE T816D_RS");
        let setup = c.execute("CREATE TABLE T816D_RS (ID INT)").and_then(|_| c.execute("INSERT INTO T816D_RS VALUES (1)"));
        check(setup.is_ok(), "create T816D_RS");
        for i in 0..6 { let _ = c.execute(&format!("INSERT INTO T816D_RS SELECT ID + {} FROM T816D_RS", 1 << i)); }
        {
            let mut it = c.query_iter("SELECT ID FROM T816D_RS ORDER BY ID").unwrap();
            let got = it.by_ref().take(3).filter(|r| r.is_ok()).count();
            let r = it.finish();
            check(got == 3 && r.is_ok(), &format!("early end after 3 of 64 rows drains with no error: {r:?}"));
        }
        check(matches!(c.query("SELECT 42"), Ok(Some(r)) if r.rows[0][0].as_deref() == Some("42")), "next statement after the early end");
        let tx = (|| -> smartwire_rs::Result<i64> {
            let mut t = c.transaction()?;
            { let mut it = t.query_iter("SELECT ID FROM T816D_RS ORDER BY ID")?; it.next(); it.finish()?; }
            t.execute("INSERT INTO T816D_RS VALUES (1000)")?;
            t.commit()?;
            let r = c.query("SELECT COUNT(*) FROM T816D_RS")?.unwrap();
            Ok(r.rows[0][0].as_deref().unwrap_or("0").parse().unwrap_or(0))
        })();
        check(matches!(tx, Ok(65)), &format!("early end inside a transaction keeps it usable; commit gives 65 rows: {tx:?}"));
        check(c.execute("DROP TABLE T816D_RS").is_ok(), "drop T816D_RS");
    }
    println!("{}", if fails == 0 { "ALL PASS" } else { "FAILURES" });
    std::process::exit(if fails == 0 { 0 } else { 1 });
}
