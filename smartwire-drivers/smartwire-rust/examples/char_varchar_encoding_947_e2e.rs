//! Live check for #947: char_varchar_encoding. Creates I947_ENC and drops it.
//!
//! latin9 returns '€uro Š ž œ Ÿ' unchanged, latin1 returns the LATIN1
//! characters of the same bytes ('¤uro ¦ ¸ ½ ¾'), and NVARCHAR stays UTF-8.
//! utf8 fails with SQLSTATE 22021 on the LATIN9 bytes, and the connection
//! stays usable. An unknown value is refused before any network I/O.
//!
//!   SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
//!   SMARTWIRE_TEST_DB=<test-db> cargo run --example char_varchar_encoding_947_e2e
use smartwire_rs::{ConnectOpts, Connection};

const TEXT: &str = "€uro Š ž œ Ÿ";
const AS_LATIN1: &str = "¤uro ¦ ¸ ½ ¾";

fn main() {
    let env = |k: &str| std::env::var(k).unwrap_or_default();
    let hosts = env("SMARTWIRE_TEST_HOSTS");
    if hosts.is_empty() { eprintln!("set SMARTWIRE_TEST_HOSTS"); std::process::exit(2); }
    let opts = |host: &str, enc: &str| {
        let mut o = ConnectOpts::new(host, &env("SMARTWIRE_TEST_DB"), &env("SMARTWIRE_TEST_USER"),
                                     &env("SMARTWIRE_TEST_PASSWORD"));
        o.char_varchar_encoding = enc.into();
        o
    };
    let mut fails = 0;
    for (k, host) in hosts.split(',').enumerate() {
        let h = format!("host{}", k + 1);
        let mut check = |name: &str, ok: bool, detail: String| {
            if !ok { fails += 1; }
            println!("{} {h} {name}: {detail}", if ok { "ok  " } else { "FAIL" });
        };
        // An unknown value: refused, no socket.
        match Connection::connect(&opts(host, "latin2")) {
            Ok(_) => check("unknown value", false, "connected".into()),
            Err(e) => check("unknown value", e.message().contains("not valid"), e.message().to_string()),
        }
        let mut c9 = match Connection::connect(&opts(host, "latin9")) {
            Ok(c) => c,
            Err(e) => { check("connect latin9", false, e.to_string()); continue; }
        };
        let _ = c9.query("DROP TABLE I947_ENC IF EXISTS");
        c9.query("CREATE TABLE I947_ENC (v varchar(40), c char(12), n nvarchar(40)) DISTRIBUTE ON RANDOM").unwrap();
        c9.query(&format!("INSERT INTO I947_ENC VALUES ('{TEXT}', '{TEXT}', '{TEXT}')")).unwrap();
        let sql = "SELECT v, c, n FROM I947_ENC";

        let r = c9.query(sql).unwrap().unwrap();
        check("latin9", r.rows[0][0].as_deref() == Some(TEXT) && r.rows[0][1].as_deref() == Some(TEXT)
              && r.rows[0][2].as_deref() == Some(TEXT), format!("{:?} enc={}", r.rows[0], c9.char_varchar_encoding()));

        match Connection::connect(&opts(host, "LATIN1")) {
            Ok(mut c1) => {
                let r = c1.query(sql).unwrap().unwrap();
                check("latin1", r.rows[0][0].as_deref() == Some(AS_LATIN1) && r.rows[0][1].as_deref() == Some(AS_LATIN1)
                      && r.rows[0][2].as_deref() == Some(TEXT), format!("{:?} enc={}", r.rows[0], c1.char_varchar_encoding()));
            }
            Err(e) => check("connect latin1", false, e.to_string()),
        }

        match Connection::connect(&opts(host, "utf-8")) {
            Ok(mut cu) => {
                match cu.query(sql) {
                    Ok(r) => check("utf8 invalid bytes", false, format!("no error: {r:?}")),
                    Err(e) => check("utf8 invalid bytes", e.sqlstate() == Some("22021"), e.message().to_string()),
                }
                let one = cu.query("SELECT 1").ok().flatten().and_then(|r| r.rows[0][0].clone());
                check("utf8 connection usable", one.as_deref() == Some("1"), format!("{one:?}"));
                let r = cu.query("SELECT n FROM I947_ENC").unwrap().unwrap();
                check("utf8 nvarchar", r.rows[0][0].as_deref() == Some(TEXT), format!("{:?}", r.rows[0]));
            }
            Err(e) => check("connect utf8", false, e.to_string()),
        }

        let dropped = c9.query("DROP TABLE I947_ENC").is_ok();
        check("drop table", dropped, String::new());
    }
    std::process::exit(if fails == 0 { 0 } else { 1 });
}
