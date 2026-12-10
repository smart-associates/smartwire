//! Live check for #488 and #466: SET DATESTYLE is refused and a query still
//! runs; two unloads to a relative and an absolute name give the rows once.
//! Creates SW466_RS and drops it.
//!
//!   SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
//!   SMARTWIRE_TEST_DB=<test-db> cargo run --example unload_datestyle_466_e2e
use smartwire_rs::{ConnectOpts, Connection};

fn main() {
    let env = |k: &str| std::env::var(k).unwrap_or_default();
    let hosts = env("SMARTWIRE_TEST_HOSTS");
    if hosts.is_empty() { eprintln!("set SMARTWIRE_TEST_HOSTS"); std::process::exit(2); }
    let mut fails = 0;
    let mut check = |ok: bool, label: &str, what: &str| {
        println!("{} {label} {what}", if ok { "ok  " } else { "FAIL" });
        if !ok { fails += 1; }
    };
    for (k, host) in hosts.split(',').enumerate() {
        let label = format!("host{}", k + 1);
        let dir = format!("/tmp/rs466_{}_{k}", std::process::id());
        std::fs::create_dir_all(&dir).unwrap();
        let mut o = ConnectOpts::new(host, &env("SMARTWIRE_TEST_DB"), &env("SMARTWIRE_TEST_USER"),
                                     &env("SMARTWIRE_TEST_PASSWORD"));
        o.local_data_dir = Some(dir.clone());
        o.unload_overwrite = true; // #656: this e2e unloads the same name twice
        let mut c = match Connection::connect(&o) {
            Ok(c) => c,
            Err(e) => { check(false, &label, &format!("connect: {e}")); continue; }
        };
        let r = c.query("SET DATESTYLE TO 'GERMAN'");
        check(matches!(&r, Err(e) if e.message().contains("#488")), &label, "SET DATESTYLE refused");
        check(c.query("SELECT DATE '2024-03-04'").is_ok(), &label, "query after the refusal");
        let _ = c.query("DROP TABLE SW466_RS IF EXISTS");
        c.query("CREATE TABLE SW466_RS (i INTEGER, v VARCHAR(20))").unwrap();
        for v in ["1,'a'", "2,NULL", "3,'c,d'"] { c.query(&format!("INSERT INTO SW466_RS VALUES ({v})")).unwrap(); }
        for name in ["rel.txt".to_string(), format!("{dir}/abs.txt")] {
            for _ in 0..2 {
                if let Err(e) = c.query(&format!("CREATE EXTERNAL TABLE '{name}' USING (REMOTESOURCE 'odbc' \
                    DELIMITER '|' NULLVALUE 'NULL') AS SELECT * FROM SW466_RS")) { println!("unload: {e}"); }
            }
            let base = std::path::Path::new(&name).file_name().unwrap().to_string_lossy().into_owned();
            let n = std::fs::read_to_string(format!("{dir}/{base}")).map(|s| s.lines().count() as i64).unwrap_or(-1);
            check(n == 3, &label, &format!("two unloads to {base} give 3 lines (got {n})"));
        }
        let _ = c.query("DROP TABLE SW466_RS IF EXISTS");
        let _ = std::fs::remove_dir_all(&dir);
    }
    std::process::exit(if fails > 0 { 1 } else { 0 });
}
