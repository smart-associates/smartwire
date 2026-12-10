//! Live check for #670: a query with no FROM gives BOOLEAN as true, as the
//! table path does. Creates SW670_RS and drops it.
//!
//!   SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
//!   SMARTWIRE_TEST_DB=<test-db> cargo run --example text_row_boolean_670_e2e
use smartwire_rs::{ConnectOpts, Connection};

fn main() {
    let env = |k: &str| std::env::var(k).unwrap_or_default();
    let hosts = env("SMARTWIRE_TEST_HOSTS");
    if hosts.is_empty() { eprintln!("set SMARTWIRE_TEST_HOSTS"); std::process::exit(2); }
    let mut fails = 0;
    for (k, host) in hosts.split(',').enumerate() {
        let o = ConnectOpts::new(host, &env("SMARTWIRE_TEST_DB"), &env("SMARTWIRE_TEST_USER"),
                                 &env("SMARTWIRE_TEST_PASSWORD"));
        let mut c = match Connection::connect(&o) {
            Ok(c) => c,
            Err(e) => { println!("FAIL host{} connect: {e}", k + 1); fails += 1; continue; }
        };
        let _ = c.query("DROP TABLE SW670_RS IF EXISTS");
        c.query("CREATE TABLE SW670_RS (b boolean) DISTRIBUTE ON RANDOM").unwrap();
        c.query("INSERT INTO SW670_RS VALUES (true)").unwrap();
        c.query("INSERT INTO SW670_RS VALUES (false)").unwrap();
        let t = c.query("SELECT b FROM SW670_RS ORDER BY b DESC").unwrap().unwrap();
        let n = c.query("SELECT true, false").unwrap().unwrap();
        let _ = c.query("DROP TABLE SW670_RS IF EXISTS");
        let ok = t.rows[0][0] == n.rows[0][0] && t.rows[1][0] == n.rows[0][1]
            && n.rows[0][0].as_deref() == Some("true") && n.rows[0][1].as_deref() == Some("false");
        if !ok { fails += 1; }
        println!("{} host{}: table={:?} nofrom={:?}", if ok { "ok  " } else { "FAIL" }, k + 1,
                 (&t.rows[0][0], &t.rows[1][0]), &n.rows[0]);
    }
    std::process::exit(if fails == 0 { 0 } else { 1 });
}
