//! Live check for #1063 (contract 9.11): JSON, JSONB and JSONPATH values
//! decode as UTF-8 and, when the bytes are not valid UTF-8, as LATIN9.
//! Creates I1063_J, I1063_B and I1063_P and drops them. NPS 7.2 has no
//! JSON types: there the check says so and runs nothing else.
//!
//!   SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
//!   SMARTWIRE_TEST_DB=<test-db> cargo run --example json_1063_e2e
use smartwire_rs::{ConnectOpts, Connection};

fn main() {
    let env = |k: &str| std::env::var(k).unwrap_or_default();
    let hosts = env("SMARTWIRE_TEST_HOSTS");
    if hosts.is_empty() { eprintln!("set SMARTWIRE_TEST_HOSTS"); std::process::exit(2); }
    let opts = |host: &str| ConnectOpts::new(host, &env("SMARTWIRE_TEST_DB"), &env("SMARTWIRE_TEST_USER"),
                                             &env("SMARTWIRE_TEST_PASSWORD"));
    let mut fails = 0;
    for (k, host) in hosts.split(',').enumerate() {
        let h = format!("host{}", k + 1);
        let mut check = |name: &str, ok: bool, detail: String| {
            if !ok { fails += 1; }
            println!("{} {h} {name}: {detail}", if ok { "ok  " } else { "FAIL" });
        };
        let mut c = match Connection::connect(&opts(host)) {
            Ok(c) => c,
            Err(e) => { check("connect", false, e.to_string()); continue; }
        };
        check("json_encoding default", c.json_encoding() == "auto", c.json_encoding().into());
        let tables = [("I1063_J", "JSON", "{\"a\":\"é€\"}", "{\"a\":\"é€ż\"}"),
                      ("I1063_B", "JSONB", "{\"a\": \"é€\"}", "{\"a\": \"é€ż\"}"),
                      ("I1063_P", "JSONPATH", "$.\"é€\"", "$.\"é€ż\"")];
        for (t, _, _, _) in tables { let _ = c.execute(&format!("DROP TABLE {t}")); }
        if let Err(e) = c.execute("CREATE TABLE I1063_J (K INT, V JSON)") {
            let none = e.message().to_ascii_lowercase().contains("json");
            check("this server has no JSON type (expected on NPS 7.2)", none, e.to_string());
            continue;
        }
        let _ = c.execute("DROP TABLE I1063_J");
        for (t, ty, latin, wide) in tables {
            let r = (|| -> smartwire_rs::Result<()> {
                c.execute(&format!("CREATE TABLE {t} (K INT, V {ty})"))?;
                c.execute(&format!("INSERT INTO {t} VALUES (1, '{latin}')"))?;
                c.execute(&format!("INSERT INTO {t} VALUES (2, '{wide}')"))?;
                Ok(())
            })();
            if let Err(e) = r { check(&format!("{ty} setup"), false, e.to_string()); continue; }
            // The table path: both byte forms read as the text that went in.
            // JSONB normalises the spaces, so compare without them.
            let squeeze = |s: &str| s.replace(' ', "");
            let got = c.query(&format!("SELECT V FROM {t} ORDER BY K"));
            let vals: Vec<String> = match &got {
                Ok(Some(r)) => r.rows.iter().map(|r| r[0].clone().unwrap_or_default()).collect(),
                _ => Vec::new(),
            };
            check(&format!("{ty} table path, auto"),
                  vals.len() == 2 && squeeze(&vals[0]) == squeeze(latin) && squeeze(&vals[1]) == squeeze(wide),
                  format!("{vals:?} {:?}", got.as_ref().err()));
            // The text-row path: a cast with no FROM.
            for (name, text) in [("LATIN9 form", latin), ("UTF-8 form", wide)] {
                let got = c.query(&format!("SELECT '{text}'::{ty}"));
                let v = match &got { Ok(Some(r)) => r.rows[0][0].clone().unwrap_or_default(), _ => String::new() };
                check(&format!("{ty} text-row path, {name}"), squeeze(&v) == squeeze(text),
                      format!("{v:?} {:?}", got.as_ref().err()));
            }
        }
        // json_encoding utf8: the LATIN9 form is 22021, the UTF-8 form reads,
        // and the open transaction stays usable (decode-error rule).
        let mut o = opts(host);
        o.json_encoding = "utf8".into();
        match Connection::connect(&o) {
            Err(e) => check("connect with json_encoding utf8", false, e.to_string()),
            Ok(mut s) => {
                let _ = s.begin();
                let e = s.query("SELECT V FROM I1063_J WHERE K = 1").err();
                check("utf8: the LATIN9 form is 22021", e.as_ref().and_then(|e| e.sqlstate()) == Some("22021"),
                      format!("{e:?}"));
                check("utf8: the transaction is still usable", s.in_transaction() && !s.transaction_failed(),
                      format!("in_tx={} failed={}", s.in_transaction(), s.transaction_failed()));
                let got = s.query("SELECT V FROM I1063_J WHERE K = 2");
                let v = match &got { Ok(Some(r)) => r.rows[0][0].clone().unwrap_or_default(), _ => String::new() };
                check("utf8: the UTF-8 form reads", v == "{\"a\":\"é€ż\"}", format!("{v:?} {:?}", got.as_ref().err()));
                let _ = s.rollback();
            }
        }
        // json_encoding latin9: the LATIN9 form reads.
        let mut o = opts(host);
        o.json_encoding = "latin9".into();
        match Connection::connect(&o) {
            Err(e) => check("connect with json_encoding latin9", false, e.to_string()),
            Ok(mut s) => {
                let got = s.query("SELECT V FROM I1063_J WHERE K = 1");
                let v = match &got { Ok(Some(r)) => r.rows[0][0].clone().unwrap_or_default(), _ => String::new() };
                check("latin9: the LATIN9 form reads", v == "{\"a\":\"é€\"}", format!("{v:?} {:?}", got.as_ref().err()));
            }
        }
        for (t, _, _, _) in tables {
            let r = c.execute(&format!("DROP TABLE {t}"));
            check(&format!("drop {t}"), r.is_ok(), format!("{:?}", r.err()));
        }
    }
    if fails > 0 { eprintln!("{fails} check(s) failed"); std::process::exit(1); }
    println!("all checks passed");
}
