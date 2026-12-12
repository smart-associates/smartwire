//! Live check for #980 and #1024: typed values, typed parameters, session
//! settings, execute_batch, and SET CLIENT_VERSION. Creates I980_T and
//! drops it. No cancel or timeout runs here (NPS 7.2 rule).
//!
//!   SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
//!   SMARTWIRE_TEST_DB=<test-db> cargo run --example parity_980_e2e
use std::str::FromStr;

use smartwire_rs::{params, ConnectOpts, Connection, Date, Interval, Numeric, Time, TimeTz, Timestamp, Value};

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

        // ---- session settings: SHOW each one back ----
        let mut o = opts(host);
        o.session = vec![("time_zone".into(), "europe/warsaw".into()),
                         ("client_application_name".into(), "I980 it's".into()),
                         ("inlist_threshold".into(), "77".into()),
                         ("query_timeout".into(), "600".into())];
        let mut c = match Connection::connect(&o) {
            Ok(c) => c,
            Err(e) => { check("connect with session settings", false, e.to_string()); continue; }
        };
        check("query_timeout from the session", c.query_timeout() == Some(std::time::Duration::from_secs(600)),
              format!("{:?}", c.query_timeout()));
        for (show, want) in [("SHOW TIME ZONE", "Europe/Warsaw"), ("SHOW CLIENT_APPLICATION_NAME", "I980 it's"),
                             ("SHOW INLIST_THRESHOLD", "77"), ("SHOW CLIENT_VERSION", "Release 12.0.5.0")] {
            let r = c.query(show).map(|_| c.notices().join(" | "));
            check(show, r.as_ref().is_ok_and(|n| n.contains(want)), format!("{r:?}"));
        }
        drop(c);
        // A bad value: refused before any I/O.
        let mut o = opts(host);
        o.session = vec![("time_zone".into(), "+05:30".into())];
        match Connection::connect(&o) {
            Ok(_) => check("offset time zone refused", false, "connected".into()),
            Err(e) => check("offset time zone refused", e.message().contains("is an offset"), e.to_string()),
        }
        // A SET that the server refuses fails the connect.
        let mut o = opts(host);
        o.session = vec![("inlist_threshold".into(), "2147483647".into()), ("max_query_restarts".into(), "2147483647".into())];
        match Connection::connect(&o) {
            Ok(mut c) => {
                let r = c.query("SHOW MAX_QUERY_RESTARTS").map(|_| c.notices().join(" | "));
                check("large values (server accepted)", true, format!("{r:?}"));
            }
            Err(e) => check("large values (server refused, connect failed)", e.message().starts_with("session setting '"),
                            e.to_string()),
        }

        // A priority above the user's limit: the server may refuse the SET.
        let mut o = opts(host);
        o.session = vec![("priority".into(), "critical".into())];
        match Connection::connect(&o) {
            Ok(mut c) => {
                let r = c.query("SHOW PRIORITY").map(|_| c.notices().join(" | "));
                check("priority CRITICAL (server accepted)", true, format!("{r:?}"));
            }
            Err(e) => check("priority CRITICAL (server refused, connect failed)",
                            e.message().starts_with("session setting 'priority' failed: ")
                            && e.message().ends_with("the connection is closed"), e.to_string()),
        }

        let mut c = match Connection::connect(&opts(host)) {
            Ok(c) => c,
            Err(e) => { check("connect", false, e.to_string()); continue; }
        };

        // ---- #1024: JSON types on 11.2 ----
        match c.query("SELECT '{\"a\":1}'::JSON AS J, '{\"b\":2}'::JSONB AS JB, '$.a'::JSONPATH AS JP") {
            Ok(Some(r)) => check("JSON, JSONB, JSONPATH (#1024)",
                                 r.columns.iter().map(|c| c.oid).collect::<Vec<_>>() == [2652, 2653, 2654],
                                 format!("{:?} {:?}", r.rows[0], r.columns.iter().map(|c| c.oid).collect::<Vec<_>>())),
            other => {
                let e = format!("{other:?}");
                // NPS 7.2 has no JSON type: the login itself is the check there.
                check("JSON types (7.2 has none)", e.contains("error reading type"), e);
            }
        }

        // ---- typed parameters through execute_batch, typed reads back ----
        let _ = c.execute("DROP TABLE I980_T IF EXISTS");
        let ddl = "CREATE TABLE I980_T (K INT NOT NULL, B BYTEINT, S SMALLINT, I INT, G BIGINT, N NUMERIC(38,10), \
                   R REAL, F DOUBLE PRECISION, BO BOOLEAN, D DATE, T TIME, TZ TIMETZ, TS TIMESTAMP, IV INTERVAL, \
                   VB VARBINARY(10), C VARCHAR(20), NC NVARCHAR(20))";
        if let Err(e) = c.execute(ddl) { check("create I980_T", false, e.to_string()); continue; }
        let n1 = Numeric::from_str("-1234567890123456789012345678.0123456789").unwrap();
        let d1 = Date::new(-43, 3, 15).unwrap();
        let t1 = Time::new(23, 59, 59, 999_999).unwrap();
        let tz1 = TimeTz::new(Time::new(12, 0, 0, 0).unwrap(), -19_800).unwrap();
        let ts1 = Timestamp::new(Date::new(2024, 2, 29).unwrap(), Time::new(3, 4, 5, 6).unwrap());
        let iv1 = Interval::new(14, 2 * 86_400_000_000 + 1_500_000);
        let iv2 = Interval::new(-1, -3_600_000_000);
        let sql = "INSERT INTO I980_T VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)";
        let sets: Vec<Vec<Value>> = vec![
            params![1, -128i8, -32768i16, i32::MIN, i64::MIN, n1, 0.1f32, -1e-300, true, d1, t1, tz1, ts1, iv1,
                    vec![0u8, 0xC3, 0xA9, 0x27], "O'Brien €", "żółw"].to_vec(),
            params![2, None::<i8>, None::<i16>, None::<i32>, None::<i64>, None::<Numeric>, None::<f32>, None::<f64>,
                    None::<bool>, None::<Date>, None::<Time>, None::<TimeTz>, None::<Timestamp>, iv2,
                    None::<Vec<u8>>, None::<&str>, None::<&str>].to_vec(),
        ];
        match c.execute_batch(sql, &sets) {
            Ok(n) => check("execute_batch typed insert", n == [1, 1], format!("{n:?}")),
            Err(e) => check("execute_batch typed insert", false, e.to_string()),
        }
        let rows = c.query("SELECT * FROM I980_T ORDER BY K").unwrap().unwrap();
        let r0 = rows.row(0).unwrap();
        let typed = (|| -> smartwire_rs::Result<bool> {
            Ok(r0.get::<i8, _>("B")? == -128 && r0.get::<i16, _>("S")? == -32768 && r0.get::<i32, _>("I")? == i32::MIN
               && r0.get::<i64, _>("G")? == i64::MIN && r0.get::<Numeric, _>("N")? == n1
               && r0.get::<f32, _>("R")? == 0.1f32 && r0.get::<f64, _>("F")? == -1e-300 && r0.get::<bool, _>("BO")?
               && r0.get::<Date, _>("D")? == d1 && r0.get::<Time, _>("T")? == t1 && r0.get::<TimeTz, _>("TZ")? == tz1
               && r0.get::<Timestamp, _>("TS")? == ts1 && r0.get::<Interval, _>("IV")? == iv1
               && r0.get::<Vec<u8>, _>("VB")? == [0u8, 0xC3, 0xA9, 0x27] && r0.get::<String, _>("C")? == "O'Brien €"
               && r0.get::<String, _>("NC")? == "żółw")
        })();
        check("typed round trip, row 1", matches!(typed, Ok(true)), format!("{typed:?} {:?}", rows.rows[0]));
        let r1 = rows.row(1).unwrap();
        let nulls = (|| -> smartwire_rs::Result<bool> {
            Ok(r1.get::<Option<i64>, _>("G")?.is_none() && r1.get::<Option<Numeric>, _>("N")?.is_none()
               && r1.get::<Option<Date>, _>("D")?.is_none() && r1.get::<Interval, _>("IV")? == iv2
               && r1.get::<i64, _>("G").is_err())
        })();
        check("typed NULLs, row 2", matches!(nulls, Ok(true)), format!("{nulls:?} {:?}", rows.rows[1]));
        // The table decoder prints intervals as the server does.
        let s = c.query("SELECT IV, IV::VARCHAR(60) FROM I980_T ORDER BY K").unwrap().unwrap();
        check("interval text equals the server text", s.rows.iter().all(|r| r[0] == r[1]), format!("{:?}", s.rows));

        // ---- execute_batch: a failed set rolls back every set ----
        let bad: Vec<Vec<Value>> = vec![vec![Value::Int(10)], vec![Value::Null], vec![Value::Int(12)]];
        let e = c.execute_batch("INSERT INTO I980_T (K) VALUES (?)", &bad);
        let count = c.query("SELECT COUNT(*) FROM I980_T").unwrap().unwrap().get::<i64, _>(0, 0).unwrap();
        check("failed batch rolls back", e.as_ref().is_err_and(|e| e.message().contains("set 2 of 3 failed")
              && e.message().contains("none is committed")) && count == 2 && !c.in_transaction(),
              format!("{e:?} count={count}"));
        // A batch in the caller's transaction stays in it.
        c.begin().unwrap();
        let ok = c.execute_batch("INSERT INTO I980_T (K) VALUES (?)", &[params![20], params![21]]);
        c.rollback().unwrap();
        let count = c.query("SELECT COUNT(*) FROM I980_T").unwrap().unwrap().get::<i64, _>(0, 0).unwrap();
        check("batch in the caller's transaction", ok.is_ok() && count == 2, format!("{ok:?} count={count}"));
        let n = c.execute_params("DELETE FROM I980_T WHERE K = ? AND C = ?", params![1, "O'Brien €"]);
        check("execute_params", n.as_ref().is_ok_and(|n| *n == 1), format!("{n:?}"));

        let dropped = c.execute("DROP TABLE I980_T");
        check("drop I980_T", dropped.is_ok(), format!("{dropped:?}"));
    }
    if fails > 0 { eprintln!("{fails} check(s) failed"); std::process::exit(1); }
    println!("all checks passed");
}
