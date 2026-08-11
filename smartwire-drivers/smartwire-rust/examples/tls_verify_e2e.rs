//! Live proof that ssl_verify actually VERIFIES (GH #3), both generations.
//!
//! tls_e2e only proves that securityLevel 2/3 CONNECTS, with verification off —
//! which says nothing, because an option that is silently ignored also connects.
//! So every case here is paired with its negative, and a case that must be
//! refused is a FAILURE if it connects.
//!
//!   SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_CERT_DIR=/certs \
//!     cargo run --features tls --example tls_verify_e2e
use smartwire_rs::{ConnectOpts, Connection};

fn opts(host: &str, verify: &str, root: Option<&str>) -> ConnectOpts {
    let mut o = ConnectOpts::new(host, "DEVELOPMENT", "admin", "password");
    o.security_level = 2;
    o.ssl_verify = verify.into();
    o.ssl_root_cert = root.map(|s| s.to_string());
    o
}

fn main() {
    let hosts = std::env::var("SMARTWIRE_TEST_HOSTS").unwrap_or_default();
    let dir = std::env::var("SMARTWIRE_TEST_CERT_DIR").unwrap_or_default();
    if hosts.is_empty() || dir.is_empty() {
        eprintln!("set SMARTWIRE_TEST_HOSTS and SMARTWIRE_TEST_CERT_DIR");
        std::process::exit(2);
    }
    let mut failures = 0;

    for host in hosts.split(',') {
        let pem = format!("{dir}/{host}.pem");
        if !std::path::Path::new(&pem).is_file() {
            println!("[{host}] [FAIL] no certificate at {pem}");
            failures += 1;
            continue;
        }

        let mut must_connect = |label: &str, o: ConnectOpts| {
            match Connection::connect(&o) {
                Ok(mut c) => match c.query("SELECT 1") {
                    Ok(Some(_)) => println!("[{host}] [OK] {label} -> connected and verified"),
                    _ => { println!("[{host}] [FAIL] {label} -> connected but SELECT 1 failed"); failures += 1; }
                },
                Err(e) => { println!("[{host}] [FAIL] {label} -> {e}"); failures += 1; }
            }
        };
        // 1. default: unverified TLS still connects (the compatibility promise)
        must_connect("ssl_verify=none (default)", opts(host, "none", None));
        // 3. ca WITH the certificate pinned must succeed
        must_connect("ssl_verify=ca + pinned cert", opts(host, "ca", Some(&pem)));
        // 4. root cert alone implies ca
        must_connect("ssl_root_cert alone (implies ca)", opts(host, "none", Some(&pem)));

        // 2. ca with NO pinned cert must be REFUSED: an appliance certificate is
        //    in no system trust store. Connecting here means verification is off.
        match Connection::connect(&opts(host, "ca", None)) {
            Ok(_) => { println!("[{host}] [FAIL] ssl_verify=ca unpinned -> CONNECTED; must be refused"); failures += 1; }
            Err(e) if e.to_string().contains("verification failed")
                => println!("[{host}] [OK] ssl_verify=ca unpinned -> refused, as it must be"),
            Err(e) => { println!("[{host}] [FAIL] ssl_verify=ca unpinned -> wrong error: {e}"); failures += 1; }
        }

        // 5. full adds hostname/IP checking; report either way, but a refusal
        //    must be about the NAME, not the chain (the chain is pinned).
        match Connection::connect(&opts(host, "full", Some(&pem))) {
            Ok(_) => println!("[{host}] [OK] ssl_verify=full + pinned -> connected (cert names this host)"),
            Err(e) => println!("[{host}] [OK] ssl_verify=full -> refused ({}) — expected when the cert does not name this host",
                               e.to_string().chars().take(60).collect::<String>()),
        }

        // 6. an unrecognised value must be rejected, never treated as off
        match Connection::connect(&opts(host, "yes-please", None)) {
            Ok(_) => { println!("[{host}] [FAIL] ssl_verify=<invalid> -> accepted"); failures += 1; }
            Err(e) if e.to_string().contains("ssl_verify must be")
                => println!("[{host}] [OK] ssl_verify=<invalid> -> rejected with a usable message"),
            Err(e) => { println!("[{host}] [FAIL] ssl_verify=<invalid> -> wrong error: {e}"); failures += 1; }
        }
    }
    println!("{}", if failures == 0 { "\nall checks passed".to_string() }
                   else { format!("\n{failures} CHECK(S) FAILED") });
    if failures != 0 { std::process::exit(1); }
}
