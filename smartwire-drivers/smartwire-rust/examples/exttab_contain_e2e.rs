//! Live proof of external-table path containment (GH #5), both generations.
//!
//! Negative-paired: an allowed unload must still work, and a path outside the
//! allowlist must be REFUSED with nothing written. The traversal and
//! sibling-sharing-the-prefix cases are explicit, because a naive string-prefix
//! check passes both.
//!
//!   SMARTWIRE_TEST_HOSTS="a,b" cargo run --example exttab_contain_e2e
use smartwire_rs::{ConnectOpts, Connection};

fn main() {
    let hosts = std::env::var("SMARTWIRE_TEST_HOSTS").unwrap_or_default();
    if hosts.is_empty() {
        eprintln!("set SMARTWIRE_TEST_HOSTS");
        std::process::exit(2);
    }
    let pid = std::process::id();
    let mut failures = 0;

    for host in hosts.split(',') {
        let tag = host.replace('.', "_");
        let allowed = format!("/tmp/sw_allowed_{pid}_{tag}");
        let sibling = format!("{allowed}evil");   // shares the prefix, NOT inside
        std::fs::create_dir_all(&allowed).ok();
        std::fs::create_dir_all(&sibling).ok();
        let inside = format!("{allowed}/unload.dat");

        let mut o = ConnectOpts::new(host, "DEVELOPMENT", "admin", "password");
        o.local_data_dir = Some(allowed.clone());
        let mut c = match Connection::connect(&o) {
            Ok(c) => c,
            Err(e) => { println!("[{host}] [FAIL] connect -> {e}"); failures += 1; continue; }
        };
        let _ = c.query("DROP TABLE rs_contain_t");
        c.query("CREATE TABLE rs_contain_t (i int, v varchar(10))").unwrap();
        c.query("INSERT INTO rs_contain_t VALUES (1, 'a')").unwrap();

        let unload = |p: &str| format!(
            "CREATE EXTERNAL TABLE '{p}' USING (REMOTESOURCE 'odbc' DELIMITER '|' \
             ENCODING 'internal') AS SELECT i, v FROM rs_contain_t");

        match c.query(&unload(&inside)) {
            Ok(_) if std::fs::metadata(&inside).map(|m| m.len() > 0).unwrap_or(false) =>
                println!("[{host}] [OK] unload inside local_data_dir -> written normally"),
            Ok(_) => { println!("[{host}] [FAIL] unload inside -> no data written"); failures += 1; }
            Err(e) => { println!("[{host}] [FAIL] unload inside -> {e}"); failures += 1; }
        }

        let traverse = format!("{allowed}/../sw_trav_{pid}.dat");
        for (label, path) in [
            ("outside local_data_dir", format!("/tmp/sw_escape_{pid}.dat")),
            ("sibling sharing the prefix", format!("{sibling}/unload.dat")),
            ("..-traversal", traverse),
        ] {
            let _ = std::fs::remove_file(&path);
            match c.query(&unload(&path)) {
                Ok(_) => { println!("[{host}] [FAIL] {label} -> the unload was ALLOWED"); failures += 1; }
                Err(e) if e.to_string().contains("outside the configured local_data_dir") => {
                    if std::path::Path::new(&path).exists() {
                        println!("[{host}] [FAIL] {label} -> refused but file created"); failures += 1;
                    } else {
                        println!("[{host}] [OK] {label} -> refused, nothing written");
                    }
                }
                Err(e) => { println!("[{host}] [FAIL] {label} -> wrong error: {e}"); failures += 1; }
            }
        }

        // the connection must still be in sync after refusals
        match c.query("SELECT 1") {
            Ok(Some(_)) => println!("[{host}] [OK] connection still in sync after refusals"),
            other => { println!("[{host}] [FAIL] connection unusable after refusals: {other:?}"); failures += 1; }
        }

        let _ = c.query("DROP TABLE rs_contain_t");
        let _ = std::fs::remove_file(&inside);
        let _ = std::fs::remove_dir_all(&allowed);
        let _ = std::fs::remove_dir_all(&sibling);
    }

    println!("{}", if failures == 0 { "\nall checks passed".to_string() }
                   else { format!("\n{failures} CHECK(S) FAILED") });
    if failures != 0 { std::process::exit(1); }
}
