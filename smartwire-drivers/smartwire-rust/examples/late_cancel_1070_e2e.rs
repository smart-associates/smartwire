//! Live check for #1070 (contract 9.10.1): no cancel after the complete
//! answer, and the late error of a cancel that crossed the answer.
//!
//! WARNING: run this on NPS 11.2 only. It sends cancel requests. Run no
//! cancel test on NPS 7.2.
//!
//!   SMARTWIRE_TEST_HOSTS="<nps 11.2 host>" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
//!   SMARTWIRE_TEST_DB=<test-db> cargo run --example late_cancel_1070_e2e
//!
//! It creates the table I1070_T and the procedure I1070_SPIN(INTEGER) (a
//! loop with no table data) and drops them at the end.
use std::time::Duration;

use smartwire_rs::{ConnectOpts, Connection};

const PROC: &str = "CREATE OR REPLACE PROCEDURE I1070_SPIN(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS BEGIN_PROC
DECLARE n ALIAS FOR $1; i INTEGER; s INTEGER;
BEGIN
  i := 0; s := 0;
  WHILE i < n LOOP i := i + 1; s := s + (i % 7); END LOOP;
  RETURN s;
END;
END_PROC;";

fn main() {
    let env = |k: &str| std::env::var(k).unwrap_or_default();
    let hosts = env("SMARTWIRE_TEST_HOSTS");
    if hosts.is_empty() { eprintln!("set SMARTWIRE_TEST_HOSTS (NPS 11.2 only)"); std::process::exit(2); }
    let mut fails = 0;
    for (k, host) in hosts.split(',').enumerate() {
        let h = format!("host{}", k + 1);
        let mut check = |name: &str, ok: bool, detail: String| {
            if !ok { fails += 1; }
            println!("{} {h} {name}: {detail}", if ok { "ok  " } else { "FAIL" });
        };
        let opts = ConnectOpts::new(host, &env("SMARTWIRE_TEST_DB"), &env("SMARTWIRE_TEST_USER"), &env("SMARTWIRE_TEST_PASSWORD"));
        let mut c = match Connection::connect(&opts) {
            Ok(c) => c,
            Err(e) => { check("connect", false, e.to_string()); continue; }
        };
        let version = c.catalog().nps_version().unwrap_or_default();
        if version.first().copied().unwrap_or(0) < 11 {
            check("this check must not run on NPS 7.2", false, format!("{version:?}"));
            continue;
        }
        let _ = c.execute("DROP TABLE I1070_T");
        let setup = c.execute("CREATE TABLE I1070_T (A INTEGER)").and_then(|_| c.execute(PROC))
            .and_then(|_| c.execute("INSERT INTO I1070_T VALUES (1)"));
        if let Err(e) = setup { check("setup", false, e.to_string()); continue; }
        let one = |c: &mut Connection, sql: &str| c.query(sql).map(|r| r.and_then(|r| r.rows.first().and_then(|x| x[0].clone())));

        // 1. A cancel while the complete answer waits in the socket: held,
        //    void at the end of the answer. The transaction lives on.
        let r = (|| -> smartwire_rs::Result<String> {
            c.begin()?;
            c.execute("INSERT INTO I1070_T VALUES (2)")?;
            let mut it = c.query_iter("SELECT A FROM I1070_T ORDER BY A")?;
            let handle = it.cancel_handle().expect("a cancel key");
            std::thread::sleep(Duration::from_millis(300));     // the whole answer has arrived
            let held = handle.cancel()?;
            let rows: Vec<_> = it.by_ref().collect();
            drop(it);
            let ok_rows = rows.len() == 2 && rows.iter().all(|r| r.is_ok());
            std::thread::sleep(Duration::from_millis(700));     // a wrong cancel would abort the transaction now
            c.execute("INSERT INTO I1070_T VALUES (3)")?;
            let n = c.query("SELECT COUNT(*) FROM I1070_T")?.and_then(|r| r.rows[0][0].clone());
            c.commit()?;
            Ok(format!("cancel()={held} rows_ok={ok_rows} count_in_tx={n:?}"))
        })();
        check("a cancel after the complete answer sends nothing; the transaction commits",
              r.as_ref().is_ok_and(|s| s == "cancel()=true rows_ok=true count_in_tx=Some(\"3\")"), format!("{r:?}"));
        let n = one(&mut c, "SELECT COUNT(*) FROM I1070_T");
        check("the committed rows are there", matches!(&n, Ok(Some(v)) if v == "3"), format!("{n:?}"));

        // 2. A cancel of a statement that really runs, in a transaction:
        //    57014, the connection stays, the next answers are aligned.
        let r = (|| -> smartwire_rs::Result<String> {
            c.begin()?;
            c.execute("INSERT INTO I1070_T VALUES (4)")?;
            let handle = c.cancel_handle().expect("a cancel key");
            let t = std::thread::spawn(move || { std::thread::sleep(Duration::from_millis(500)); handle.cancel() });
            let e = c.query("SELECT I1070_SPIN(2000000000)").err();
            let sent = t.join().unwrap()?;
            let state = format!("sent={sent} sqlstate={:?} failed={} closed={}", e.as_ref().and_then(|e| e.sqlstate()),
                                c.transaction_failed(), c.is_closed());
            c.rollback()?;
            Ok(state)
        })();
        check("a cancel of a running statement in a transaction",
              r.as_ref().is_ok_and(|s| s == "sent=true sqlstate=Some(\"57014\") failed=true closed=false"), format!("{r:?}"));
        let v = one(&mut c, "SELECT 42");
        check("the next statement reads its own answer", matches!(&v, Ok(Some(v)) if v == "42"), format!("{v:?}"));

        // 3. The crossing case: a timeout of 1 ns on a fast statement in a
        //    transaction. The cancel goes out at once (the reader waits on
        //    the server) and can reach the server after the complete answer.
        //    Each round must end in one of two right states, and the answers
        //    must stay aligned: never a success in an aborted transaction,
        //    never the answer of another statement.
        let (mut hit, mut crossed, mut clean, mut bad) = (0, 0, 0, Vec::new());
        for round in 0..25 {
            let r = (|| -> smartwire_rs::Result<()> {
                c.set_query_timeout(None);
                c.begin()?;
                c.execute("INSERT INTO I1070_T VALUES (5)")?;
                c.set_query_timeout(Some(Duration::from_nanos(1)));
                let r = c.query(&format!("SELECT {round} + 1000"));
                c.set_query_timeout(None);
                match r {
                    Ok(rows) => {
                        let v = rows.and_then(|r| r.rows[0][0].clone());
                        if v.as_deref() != Some(&format!("{}", round + 1000)) { bad.push(format!("round {round}: value {v:?}")); }
                        // The transaction must still work, or the next statement must say why not.
                        match c.query("SELECT COUNT(*) FROM I1070_T WHERE A = 5") {
                            Ok(_) => clean += 1,
                            Err(e) if e.sqlstate() == Some("57014") => crossed += 1,
                            Err(e) => bad.push(format!("round {round}: {e}")),
                        }
                    }
                    Err(e) if e.sqlstate() == Some("57014") => {
                        if e.message().contains("after the complete answer") { crossed += 1; } else { hit += 1; }
                        if !c.transaction_failed() && c.in_transaction() {
                            // The cancel failed the statement and the server kept the transaction.
                        }
                    }
                    Err(e) => bad.push(format!("round {round}: {e}")),
                }
                if c.is_closed() { bad.push(format!("round {round}: the connection closed")); }
                c.rollback()?;
                let v = c.query(&format!("SELECT {round} + 5000"))?.and_then(|r| r.rows[0][0].clone());
                if v.as_deref() != Some(&format!("{}", round + 5000)) { bad.push(format!("round {round}: after rollback {v:?}")); }
                Ok(())
            })();
            if let Err(e) = r { bad.push(format!("round {round}: {e}")); if c.is_closed() { break; } }
        }
        check("25 rounds of a 1 ns timeout in a transaction stay aligned", bad.is_empty(),
              format!("cancel hit the statement {hit}, crossed the answer {crossed}, no effect {clean}; {bad:?}"));
        let n = one(&mut c, "SELECT COUNT(*) FROM I1070_T");
        check("no row of a rolled back round is there", matches!(&n, Ok(Some(v)) if v == "3"), format!("{n:?}"));

        // 4. COMMIT after a crossed cancel is never "committed".
        let r = (|| -> smartwire_rs::Result<String> {
            let mut out = Vec::new();
            for round in 0..10 {
                c.set_query_timeout(None);
                c.begin()?;
                c.execute("INSERT INTO I1070_T VALUES (6)")?;
                c.set_query_timeout(Some(Duration::from_nanos(1)));
                let q = c.query("SELECT 1");
                c.set_query_timeout(None);
                let committed = c.commit();
                if c.in_transaction() { c.rollback()?; }
                let n = c.query("SELECT COUNT(*) FROM I1070_T WHERE A = 6")?.and_then(|r| r.rows[0][0].clone())
                    .and_then(|v| v.parse::<i64>().ok()).unwrap_or(-1);
                // commit() Ok must mean one more row; an error must mean no new row.
                out.push((round, q.is_ok(), committed.as_ref().err().and_then(|e| e.sqlstate().map(str::to_string)), n));
                c.execute("DELETE FROM I1070_T WHERE A = 6")?;
            }
            let wrong: Vec<_> = out.iter().filter(|(_, _, e, n)| (e.is_none() && *n != 1) || (e.is_some() && *n != 0)).collect();
            Ok(format!("wrong={wrong:?} outcomes={:?}", out.iter().map(|(_, _, e, n)| (e.clone(), *n)).collect::<Vec<_>>()))
        })();
        check("COMMIT says committed only when the rows are there", r.as_ref().is_ok_and(|s| s.starts_with("wrong=[]")), format!("{r:?}"));

        c.set_query_timeout(None);
        for d in ["DROP TABLE I1070_T", "DROP PROCEDURE I1070_SPIN(INTEGER)"] {
            let r = c.execute(d);
            check(d, r.is_ok(), format!("{:?}", r.err()));
        }
    }
    if fails > 0 { eprintln!("{fails} check(s) failed"); std::process::exit(1); }
    println!("all checks passed");
}
