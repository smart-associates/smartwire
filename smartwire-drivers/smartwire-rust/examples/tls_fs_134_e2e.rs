//! (#134, #179) Live E2E: TLS 1.2 floor, forward-secrecy warning and the
//! require_forward_secrecy refusal. Light: it runs only SELECT 1. Run:
//!   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=u SMARTWIRE_TEST_PASSWORD=p \
//!   SMARTWIRE_TEST_DB=<test-db> [SMARTWIRE_TEST_CERTS="pemA,pemB"] \
//!   cargo run --features tls --example tls_fs_134_e2e
//! SMARTWIRE_TEST_CERTS (optional) pins one certificate per host for ssl_verify=ca.
use smartwire_rs::{ConnectOpts, Connection};

fn main() {
    let env = |k: &str| std::env::var(k).unwrap_or_default();
    let (hosts, user, pwd) = (env("SMARTWIRE_TEST_HOSTS"), env("SMARTWIRE_TEST_USER"), env("SMARTWIRE_TEST_PASSWORD"));
    let db = Some(env("SMARTWIRE_TEST_DB")).filter(|d| !d.is_empty()).unwrap_or_default();
    if hosts.is_empty() || user.is_empty() || db.is_empty() {
        println!("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD (and SMARTWIRE_TEST_DB)");
        std::process::exit(2);
    }
    let certs = env("SMARTWIRE_TEST_CERTS");
    let certs: Vec<&str> = certs.split(',').filter(|c| !c.is_empty()).collect();
    let mut failed = 0;
    for (i, host) in hosts.split(',').enumerate() {
        let (mut pass, mut fail) = (0, 0);
        let mut check = |what: &str, ok: bool, why: String| {
            if ok { pass += 1; println!("[{host}] PASS {what}"); }
            else { fail += 1; println!("[{host}] FAIL {what}: {why}"); }
        };
        let mut o = ConnectOpts::new(host, &db, &user, &pwd);
        o.security_level = 3;
        let select1 = |c: &mut Connection| matches!(c.query("SELECT 1"), Ok(Some(r)) if r.rows[0][0].as_deref() == Some("1"));

        // 1. default: connects, at TLS 1.2 or higher
        let info = match Connection::connect(&o) {
            Ok(mut c) => {
                let info = c.tls_info().cloned();
                check("default connect + SELECT 1", select1(&mut c), String::new());
                info
            }
            Err(e) => { check("default connect", false, e.message().to_string()); None }
        };
        let Some(info) = info else { failed += 1; continue };
        println!("[{host}] session {} {} forward_secret={}", info.protocol, info.cipher, info.forward_secret);
        check("protocol is TLS 1.2 or higher", info.protocol == "TLSv1.2" || info.protocol == "TLSv1.3", info.protocol.clone());

        // 2. require_forward_secrecy
        o.require_forward_secrecy = true;
        match (Connection::connect(&o), info.forward_secret) {
            (Ok(mut c), true) => check("require_forward_secrecy connects (forward secret)", select1(&mut c), String::new()),
            (Err(e), false) => check("require_forward_secrecy refuses (no forward secrecy), names protocol and cipher",
                                      e.message().to_string().contains(&info.protocol) && e.message().to_string().contains(&info.cipher), e.message().to_string()),
            (Ok(_), false) => check("require_forward_secrecy", false, "connected without forward secrecy".into()),
            (Err(e), true) => check("require_forward_secrecy", false, e.message().to_string()),
        }
        o.require_forward_secrecy = false;

        // 3. pinned certificate, ssl_verify=ca
        if let Some(pem) = certs.get(i) {
            o.ssl_verify = "ca".into();
            o.ssl_root_cert = Some(pem.to_string());
            match Connection::connect(&o) {
                Ok(mut c) => check("ssl_verify=ca with the pinned certificate", select1(&mut c), String::new()),
                Err(e) => check("ssl_verify=ca with the pinned certificate", false, e.message().to_string()),
            }
        }
        println!("[{host}] passed {pass} failed {fail}");
        if fail > 0 { failed += 1; }
    }
    std::process::exit(if failed > 0 { 1 } else { 0 });
}
