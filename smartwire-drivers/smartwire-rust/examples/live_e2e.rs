//! Live E2E against both appliance generations. Run:
//!   cargo run --example live_e2e
//! Exercises: connect+auth, typed real-table decode (dbos), NULL handling,
//! injection-safe params, external-table unload+reload round-trip.
use smartwire_rs::{ConnectOpts, Connection, Value};

fn main() {
    // Hosts come from the environment so no lab address is committed.
    //   SMARTWIRE_TEST_HOSTS="hostA,hostB" cargo run --example live_e2e
    let hosts_env = std::env::var("SMARTWIRE_TEST_HOSTS").unwrap_or_default();
    if hosts_env.is_empty() {
        println!("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances");
        std::process::exit(2);
    }
    let mut fail = false;
    for host in hosts_env.split(',') {
        match run(host) {
            Ok(()) => println!("[{host}] [OK]"),
            Err(e) => { println!("[{host}] [FAIL] {e}"); fail = true; }
        }
    }
    std::process::exit(if fail { 1 } else { 0 });
}

fn run(host: &str) -> smartwire_rs::Result<()> {
    let mut c = Connection::connect(&ConnectOpts::new(host, "DEVELOPMENT", "admin", "password"))?;

    // -- typed real-table decode (dbos path), incl. LATIN9/UTF-8 + NULL --
    let _ = c.execute("DROP TABLE rust_e2e_t"); // may not exist; error is drained
    c.execute("CREATE TABLE rust_e2e_t (i1 byteint, i8 bigint, f8 double precision, \
               num numeric(12,3), big numeric(30,5), b bool, d date, t time, ts timestamp, \
               ch char(6), vc varchar(20), nvc nvarchar(20), nul int)")?;
    let n = c.execute("INSERT INTO rust_e2e_t VALUES (7, 9000000000, 2.25, 1234.567, \
               1234567890123456789.98765, true, '2026-07-22', '13:45:06', \
               '2026-07-22 13:45:06.5', 'ab', 'café €', '数据 €', NULL)")?;
    assert_eq(host, "insert count", &n.to_string(), "1")?;
    let rows = c.query("SELECT * FROM rust_e2e_t")?.ok_or(smartwire_rs::Error("no rows".into()))?;
    let r = &rows.rows[0];
    let want = ["7", "9000000000", "2.25", "1234.567", "1234567890123456789.98765",
                "true", "2026-07-22", "13:45:06", "2026-07-22 13:45:06.5",
                "ab    ", "café €", "数据 €"];
    for (i, w) in want.iter().enumerate() {
        assert_eq(host, &format!("col{}", i + 1), r[i].as_deref().unwrap_or("<null>"), w)?;
    }
    if r[12].is_some() { return Err(smartwire_rs::Error("col13 expected NULL".into())); }

    // -- injection-safe params --
    let rows = c.query_params(
        "SELECT ?::varchar(40) AS a, ?::int AS b",
        &[Value::Text("o'brien; DROP TABLE x--".into()), Value::Int(2026)],
    )?.ok_or(smartwire_rs::Error("no param rows".into()))?;
    assert_eq(host, "param str", rows.rows[0][0].as_deref().unwrap(), "o'brien; DROP TABLE x--")?;
    assert_eq(host, "param int", rows.rows[0][1].as_deref().unwrap(), "2026")?;

    // -- external tables: unload then reload round-trip --
    let f = format!("/tmp/rust_exttab_{}.dat", host.replace('.', "_"));
    let _ = std::fs::remove_file(&f);
    c.execute(&format!(
        "CREATE EXTERNAL TABLE '{f}' USING (REMOTESOURCE 'odbc' DELIMITER '|' ENCODING 'internal') \
         AS SELECT i8, nvc FROM rust_e2e_t"))?;
    let _ = c.execute("DROP TABLE rust_e2e_dst");
    c.execute("CREATE TABLE rust_e2e_dst (i8 bigint, nvc nvarchar(20))")?;
    c.execute(&format!(
        "INSERT INTO rust_e2e_dst SELECT * FROM EXTERNAL '{f}' (i8 bigint, nvc nvarchar(20)) \
         USING (REMOTESOURCE 'odbc' DELIMITER '|' ENCODING 'internal')"))?;
    let rows = c.query("SELECT i8, nvc FROM rust_e2e_dst")?.unwrap();
    assert_eq(host, "exttab i8", rows.rows[0][0].as_deref().unwrap(), "9000000000")?;
    assert_eq(host, "exttab nvc", rows.rows[0][1].as_deref().unwrap(), "数据 €")?;
    let _ = std::fs::remove_file(&f);

    c.execute("DROP TABLE rust_e2e_t")?;
    c.execute("DROP TABLE rust_e2e_dst")?;
    Ok(())
}

fn assert_eq(host: &str, what: &str, got: &str, want: &str) -> smartwire_rs::Result<()> {
    if got != want {
        return Err(smartwire_rs::Error(format!("[{host}] {what}: want [{want}] got [{got}]")));
    }
    Ok(())
}
