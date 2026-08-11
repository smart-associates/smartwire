//! Live TLS test: securityLevel 2 (prefer) and 3 (require) on both
//! generations. Run: cargo run --features tls --example tls_e2e
use smartwire_rs::{ConnectOpts, Connection};

fn main() {
    // Hosts come from the environment so no lab address is committed.
    //   SMARTWIRE_TEST_HOSTS="hostA,hostB" cargo run --features tls --example tls_e2e
    let hosts_env = std::env::var("SMARTWIRE_TEST_HOSTS").unwrap_or_default();
    if hosts_env.is_empty() {
        println!("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances");
        std::process::exit(2);
    }
    let mut fail = false;
    for host in hosts_env.split(',') {
        for lvl in [2, 3] {
            let mut o = ConnectOpts::new(host, "DEVELOPMENT", "admin", "password");
            o.security_level = lvl;
            match Connection::connect(&o).and_then(|mut c| c.query("SELECT 1")) {
                Ok(Some(rows)) => println!("[{host}] securityLevel={lvl} -> SELECT 1 = {:?}",
                    rows.rows[0][0].as_deref().unwrap_or("?")),
                Ok(None) => { println!("[{host}] securityLevel={lvl} -> no rows?!"); fail = true; }
                Err(e) => { println!("[{host}] securityLevel={lvl} -> [FAIL] {e}"); fail = true; }
            }
        }
    }
    std::process::exit(if fail { 1 } else { 0 });
}
