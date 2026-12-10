//! (#188) Live E2E, light: a query timeout and a CancelHandle cancel a running
//! NZPLSQL loop procedure (no table data) without closing the socket; the
//! connection stays usable. Never a cross join: NPS 7.2 restarts when a
//! socket closes under a running query. Run:
//!   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=u SMARTWIRE_TEST_PASSWORD=p \
//!   SMARTWIRE_TEST_DB=<test-db> cargo run --features tls --example cancel_188_e2e
//! It creates the procedure SWR_188_SPIN(INTEGER) and drops it at the end.
use std::time::{Duration, Instant};

use smartwire_rs::{ConnectOpts, Connection, Error, Result};

const PROC: &str = "CREATE OR REPLACE PROCEDURE SWR_188_SPIN(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS BEGIN_PROC
DECLARE n ALIAS FOR $1; i INTEGER; s INTEGER;
BEGIN
  i := 0; s := 0;
  WHILE i < n LOOP i := i + 1; s := s + (i % 7); END LOOP;
  RETURN s;
END;
END_PROC;";

fn main() {
    let env = |k: &str| std::env::var(k).unwrap_or_default();
    let (hosts, user, pwd) = (env("SMARTWIRE_TEST_HOSTS"), env("SMARTWIRE_TEST_USER"), env("SMARTWIRE_TEST_PASSWORD"));
    let db = Some(env("SMARTWIRE_TEST_DB")).filter(|d| !d.is_empty()).unwrap_or_default();
    if hosts.is_empty() || user.is_empty() || db.is_empty() {
        println!("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD (and SMARTWIRE_TEST_DB)");
        std::process::exit(2);
    }
    let mut failed = 0;
    for host in hosts.split(',') {
        let mut ck = Checks { host: host.to_string(), pass: 0, fail: 0 };
        let opts = ConnectOpts::new(host, &db, &user, &pwd);
        if let Err(e) = run(&opts, &mut ck) { ck.bad("run", &e.message()); }
        if let Ok(mut c) = Connection::connect(&opts) {
            let _ = c.execute("DROP PROCEDURE SWR_188_SPIN(INTEGER)");
            match c.query("SELECT objname FROM _v_object_data WHERE objname LIKE 'SWR_%'") {
                Ok(Some(r)) if r.rows.is_empty() => ck.ok("cleanup: no SWR_ objects remain"),
                r => ck.bad("cleanup", &format!("{r:?}")),
            }
        }
        println!("[{host}] passed {} failed {}", ck.pass, ck.fail);
        if ck.fail > 0 { failed += 1; }
    }
    std::process::exit(if failed > 0 { 1 } else { 0 });
}

struct Checks { host: String, pass: u32, fail: u32 }
impl Checks {
    fn ok(&mut self, what: &str) { self.pass += 1; println!("[{}] PASS {what}", self.host); }
    fn bad(&mut self, what: &str, why: &str) { self.fail += 1; println!("[{}] FAIL {what}: {why}", self.host); }
    fn check(&mut self, what: &str, ok: bool, why: impl FnOnce() -> String) {
        if ok { self.ok(what) } else { let w = why(); self.bad(what, &w) }
    }
}

fn select42(c: &mut Connection) -> bool {
    matches!(c.query("SELECT 42"), Ok(Some(r)) if r.rows[0][0].as_deref() == Some("42"))
}
fn cancelled(e: &Error) -> bool {
    e.message().contains("Query was cancelled") || e.message().contains("Current transaction block is aborted")
}

fn run(opts: &ConnectOpts, ck: &mut Checks) -> Result<()> {
    let mut c = Connection::connect(opts)?;
    c.execute(PROC)?;
    // Calibrate: about 5 s per call, with a small first run.
    let t = Instant::now();
    c.query("CALL SWR_188_SPIN(20000)")?;
    let per = t.elapsed().as_secs_f64().max(0.01) / 20000.0;
    let n = ((5.0 / per) as i64).clamp(20000, 20_000_000);
    println!("[{}] 20000 iterations took {:?}; n = {n} for about 5 s", ck.host, t.elapsed());

    for (label, level) in [("plain", 0), ("TLS", 3)] {
        let mut o = opts.clone();
        o.security_level = level;
        let mut c = Connection::connect(&o)?;

        // 1. query timeout 1 s
        c.set_query_timeout(Some(Duration::from_secs(1)));
        let t = Instant::now();
        let r = c.query(&format!("CALL SWR_188_SPIN({n})"));
        let took = t.elapsed();
        ck.check(&format!("{label}: timeout cancels (57014), took {took:?}"),
                 matches!(&r, Err(e) if e.sqlstate() == Some("57014") && cancelled(e)) && took < Duration::from_secs(4),
                 || format!("{r:?}"));
        ck.check(&format!("{label}: after the timeout SELECT 42 returns 42"), select42(&mut c), || "no".into());

        // 2. BEGIN in the same call: the open transaction is rolled back
        let r = c.query(&format!("BEGIN; CALL SWR_188_SPIN({n})"));
        ck.check(&format!("{label}: cancel after BEGIN rolls back"),
                 matches!(&r, Err(e) if e.message().contains("rolled back")) && !c.in_transaction(), || format!("{r:?}"));
        ck.check(&format!("{label}: then SELECT 42 returns 42"), select42(&mut c), || "no".into());

        // 3. a call that ends in time is not touched
        c.set_query_timeout(Some(Duration::from_secs(10)));
        let r = c.query("CALL SWR_188_SPIN(1000)");
        ck.check(&format!("{label}: a call inside the timeout returns its result"), matches!(r, Ok(Some(_))), || format!("{r:?}"));
        c.set_query_timeout(None);

        // 4. CancelHandle from another thread after 1 s
        let h = c.cancel_handle().ok_or_else(|| Error::new("no cancel handle"))?;
        let th = std::thread::spawn(move || { std::thread::sleep(Duration::from_secs(1)); h.cancel() });
        let r = c.query(&format!("CALL SWR_188_SPIN({n})"));
        let hr = th.join().unwrap();
        ck.check(&format!("{label}: CancelHandle cancels"), matches!(&r, Err(e) if cancelled(e)) && matches!(hr, Ok(true)),
                 || format!("{r:?} {hr:?}"));
        ck.check(&format!("{label}: after the cancel SELECT 42 returns 42"), select42(&mut c), || "no".into());
    }
    c.execute("DROP PROCEDURE SWR_188_SPIN(INTEGER)")?;
    Ok(())
}
