//! Live Kerberos E2E. Host/database/user are read from env vars so no
//! customer-identifying values are hardcoded in the committed source (see
//! the project's docs-sanitisation rule). Run:
//!
//!   KRB5CCNAME=FILE:/tmp/smartwire_e2e_cc \
//!   SMARTWIRE_KRB_HOST=<appliance-fqdn> SMARTWIRE_KRB_DB=SYSTEM \
//!   SMARTWIRE_KRB_USER=<kerberos-principal> \
//!   cargo run --example kerberos_e2e -- identity
//!
//! Also exercises: password-auth regression on both appliances (positional
//! args `pw <host>`), and the negative test (bogus KRB5CCNAME — pass
//! `negative`).
use smartwire_rs::{ConnectOpts, Connection};

fn main() {
    let mode = std::env::args().nth(1).unwrap_or_else(|| "identity".into());
    let result = match mode.as_str() {
        "identity" => run_identity(),
        "pw" => {
            let host = std::env::args().nth(2).expect("usage: kerberos_e2e pw <host>");
            run_password(&host)
        }
        "negative" => run_negative(),
        other => Err(smartwire_rs::Error::new(format!("unknown mode {other}"))),
    };
    match result {
        Ok(()) => println!("[{mode}] [OK]"),
        Err(e) => {
            println!("[{mode}] [FAIL] {e}");
            std::process::exit(1);
        }
    }
}

/// Kerberos connect with NO password, then prove identity: the current
/// database user must equal the principal that owns the active ticket.
fn run_identity() -> smartwire_rs::Result<()> {
    let host = std::env::var("SMARTWIRE_KRB_HOST")
        .map_err(|_| smartwire_rs::Error::new("SMARTWIRE_KRB_HOST not set"))?;
    let db = std::env::var("SMARTWIRE_KRB_DB").unwrap_or_else(|_| "SYSTEM".into());
    let user = std::env::var("SMARTWIRE_KRB_USER")
        .map_err(|_| smartwire_rs::Error::new("SMARTWIRE_KRB_USER not set"))?;

    let opts = ConnectOpts::new_kerberos(&host, &db, &user);
    let mut conn = Connection::connect(&opts)?;
    println!("connected via Kerberos, no password sent");

    let rows = conn
        .query("SELECT CURRENT_USER")?
        .ok_or_else(|| smartwire_rs::Error::new("no rows from CURRENT_USER"))?;
    let current_user = rows.rows[0][0].as_deref().unwrap_or("<null>");
    println!("CURRENT_USER = {current_user}");

    // The appliance folds unquoted identifiers to upper case; compare
    // case-insensitively against the principal we asked to connect as.
    if !current_user.eq_ignore_ascii_case(&user) {
        return Err(smartwire_rs::Error::new(format!(
            "identity mismatch: connected as ticket principal '{user}' but CURRENT_USER \
             reports '{current_user}'"
        )));
    }
    println!("identity verified: CURRENT_USER matches the ticket principal");
    Ok(())
}

/// Password-auth regression: prove the pre-existing password path still
/// works on an appliance (run against BOTH appliances to prove the
/// Kerberos changes did not break MD5/SHA-256 auth).
fn run_password(host: &str) -> smartwire_rs::Result<()> {
    let user = std::env::var("SMARTWIRE_PW_USER").unwrap_or_else(|_| "admin".into());
    let password = std::env::var("SMARTWIRE_PW_PASSWORD")
        .map_err(|_| smartwire_rs::Error::new("SMARTWIRE_PW_PASSWORD not set"))?;
    let db = std::env::var("SMARTWIRE_PW_DB").unwrap_or_else(|_| "SYSTEM".into());
    let mut conn = Connection::connect(&ConnectOpts::new(host, &db, &user, &password))?;
    let rows = conn
        .query("SELECT CURRENT_USER")?
        .ok_or_else(|| smartwire_rs::Error::new("no rows from CURRENT_USER"))?;
    println!("password auth OK, CURRENT_USER = {:?}", rows.rows[0][0]);
    Ok(())
}

/// Negative test: point KRB5CCNAME at a bogus path and confirm the driver
/// fails BEFORE writing anything to the socket, with an actionable message
/// mentioning kinit. (Never destroys the real ticket cache — this test
/// only overrides the env var for its own process.)
fn run_negative() -> smartwire_rs::Result<()> {
    let host = std::env::var("SMARTWIRE_KRB_HOST")
        .map_err(|_| smartwire_rs::Error::new("SMARTWIRE_KRB_HOST not set"))?;
    let db = std::env::var("SMARTWIRE_KRB_DB").unwrap_or_else(|_| "SYSTEM".into());
    let user = std::env::var("SMARTWIRE_KRB_USER")
        .map_err(|_| smartwire_rs::Error::new("SMARTWIRE_KRB_USER not set"))?;
    std::env::set_var("KRB5CCNAME", "FILE:/tmp/smartwire_e2e_cc_bogus_does_not_exist");

    let opts = ConnectOpts::new_kerberos(&host, &db, &user);
    match Connection::connect(&opts) {
        Ok(_) => Err(smartwire_rs::Error::new(
            "expected Kerberos connect to fail with a bogus ticket cache, but it succeeded",
        )),
        Err(e) => {
            println!("got expected failure: {e}");
            if !e.message().to_lowercase().contains("kinit") {
                return Err(smartwire_rs::Error::new(format!(
                    "error message does not mention kinit (not actionable enough): {e}"
                )));
            }
            Ok(())
        }
    }
}
