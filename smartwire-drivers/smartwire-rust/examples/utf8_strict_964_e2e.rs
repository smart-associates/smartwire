//! Live check for #964 (strict UTF-8 of NCHAR, NVARCHAR, JSON and text
//! rows) and the owed live proof of #947 (UTF-8 bytes in a VARCHAR with
//! char_varchar_encoding=utf8). Creates I964_NV and drops it.
//!
//! Valid NVARCHAR and NCHAR values read unchanged with latin9 and utf8,
//! a text row (no FROM) reads unchanged, and JSON reads unchanged where
//! the server sends the type. NPS 7.2 has no JSON type, and NPS 11.2
//! refuses to send JSON to this client type: the run prints "skip". With utf8, a VARCHAR that holds the UTF-8
//! bytes of 'café ż €' (built with chr()) reads as exactly 'café ż €'.
//! The server refuses bytes that are not UTF-8 in an NVARCHAR (load and
//! cast), so the offline tests in src/conn.rs prove the error path.
//!
//!   SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
//!   SMARTWIRE_TEST_DB=<test-db> cargo run --example utf8_strict_964_e2e
use smartwire_rs::{ConnectOpts, Connection};

const EURO: &str = "€uro Š ž œ Ÿ";
const CAFE: &str = "café ż €";

/// SQL that builds the UTF-8 bytes of `s` as a VARCHAR, one chr() per byte.
fn utf8_bytes_sql(s: &str) -> String {
    s.as_bytes().iter().map(|b| format!("chr({b})")).collect::<Vec<_>>().join(" || ")
}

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
        let mut c9 = match Connection::connect(&opts(host, "latin9")) {
            Ok(c) => c,
            Err(e) => { check("connect latin9", false, e.to_string()); continue; }
        };
        let version = c9.query("SELECT version()").ok().flatten().and_then(|r| r.rows[0][0].clone());
        check("version", version.is_some(), format!("{version:?}"));
        let _ = c9.query("DROP TABLE I964_NV IF EXISTS");
        c9.query("CREATE TABLE I964_NV (k int, n nvarchar(40), c nchar(12), v varchar(40)) DISTRIBUTE ON RANDOM").unwrap();
        c9.query(&format!("INSERT INTO I964_NV VALUES (1, '{EURO}', '{EURO}', 'x')")).unwrap();
        c9.query(&format!("INSERT INTO I964_NV VALUES (2, '{CAFE}', '{CAFE}', {})", utf8_bytes_sql(CAFE))).unwrap();
        // NCHAR(12) pads to 12 characters.
        let cafe_nchar = format!("{CAFE:<12}");

        for enc in ["latin9", "utf8"] {
            let mut c = match Connection::connect(&opts(host, enc)) {
                Ok(c) => c,
                Err(e) => { check(&format!("connect {enc}"), false, e.to_string()); continue; }
            };
            match c.query("SELECT n, c FROM I964_NV ORDER BY k") {
                Ok(Some(r)) => {
                    let got: Vec<_> = r.rows.iter().map(|row| (row[0].clone(), row[1].clone())).collect();
                    let want = vec![(Some(EURO.to_string()), Some(EURO.to_string())),
                                    (Some(CAFE.to_string()), Some(cafe_nchar.clone()))];
                    check(&format!("{enc} nvarchar+nchar unchanged"), got == want, format!("{got:?}"));
                }
                other => check(&format!("{enc} nvarchar+nchar unchanged"), false, format!("{other:?}")),
            }
            for text in [EURO, CAFE] {
                let got = c.query(&format!("SELECT '{text}' AS t")).ok().flatten().and_then(|r| r.rows[0][0].clone());
                check(&format!("{enc} text row {text:?}"), got.as_deref() == Some(text), format!("{got:?}"));
            }
            let json = format!("{{\"t\": \"{CAFE}\"}}");
            match c.query(&format!("SELECT '{json}'::json AS j")) {
                Ok(Some(r)) => {
                    let got = r.rows[0][0].clone();
                    check(&format!("{enc} json"), got.as_deref().map(|g| g.contains(CAFE)) == Some(true), format!("{got:?}"));
                }
                Ok(None) => check(&format!("{enc} json"), false, "no rows".into()),
                // NPS 7.2 has no JSON type, and NPS 11.2 sends no JSON to
                // this client type: record it, do not count it.
                Err(e) => println!("skip {h} {enc} json: {}", e.message()),
            }
            let one = c.query("SELECT 1").ok().flatten().and_then(|r| r.rows[0][0].clone());
            check(&format!("{enc} connection usable"), one.as_deref() == Some("1"), format!("{one:?}"));
        }

        // #947 owed proof: UTF-8 bytes in a VARCHAR, read with utf8.
        match Connection::connect(&opts(host, "utf8")) {
            Ok(mut cu) => {
                let got = cu.query("SELECT v FROM I964_NV WHERE k = 2").ok().flatten().and_then(|r| r.rows[0][0].clone());
                check("947 utf8 varchar exact", got.as_deref() == Some(CAFE), format!("{got:?}"));
                let len = cu.query("SELECT length(v) FROM I964_NV WHERE k = 2").ok().flatten().and_then(|r| r.rows[0][0].clone());
                check("947 stored bytes", len.as_deref() == Some(&CAFE.len().to_string()), format!("{len:?} bytes"));
            }
            Err(e) => check("connect utf8", false, e.to_string()),
        }

        let dropped = c9.query("DROP TABLE I964_NV").is_ok();
        check("drop table", dropped, String::new());
    }
    std::process::exit(if fails == 0 { 0 } else { 1 });
}
