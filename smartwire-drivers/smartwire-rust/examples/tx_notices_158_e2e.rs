//! (#158) Live E2E: empty SQL, transactions after an error, notices and
//! multi-statement SQL. Run:
//!   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=u SMARTWIRE_TEST_PASSWORD=p \
//!   SMARTWIRE_TEST_DB=<test-db> cargo run --example tx_notices_158_e2e
//! It creates SWR_158_T and drops it at the end.
use smartwire_rs::{ConnectOpts, Connection, Error, Result};

const T: &str = "SWR_158_T";

fn main() {
    let env = |k: &str| std::env::var(k).unwrap_or_default();
    let (hosts, user, pwd) = (env("SMARTWIRE_TEST_HOSTS"), env("SMARTWIRE_TEST_USER"), env("SMARTWIRE_TEST_PASSWORD"));
    let db = Some(env("SMARTWIRE_TEST_DB")).filter(|d| !d.is_empty()).unwrap_or_default();
    if hosts.is_empty() || user.is_empty() || db.is_empty() {
        println!("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD (and SMARTWIRE_TEST_DB)");
        std::process::exit(2);
    }
    let mut failed_hosts = 0;
    for host in hosts.split(',') {
        let opts = ConnectOpts::new(host, &db, &user, &pwd);
        let mut ck = Checks { host: host.into(), pass: 0, fail: 0 };
        if let Err(e) = run(&opts, &mut ck) { ck.bad("run", &e.message()); }
        // cleanup, always
        if let Ok(mut c) = Connection::connect(&opts) {
            let _ = c.execute(&format!("DROP TABLE {T} IF EXISTS"));
            match c.query(&format!("SELECT objname FROM _v_object_data WHERE objname LIKE 'SWR_%'")) {
                Ok(Some(r)) if r.rows.is_empty() => ck.ok("cleanup: no SWR_ objects remain"),
                Ok(r) => ck.bad("cleanup", &format!("objects remain: {r:?}")),
                Err(e) => ck.bad("cleanup", &e.message()),
            }
        }
        println!("[{host}] passed {} failed {}", ck.pass, ck.fail);
        if ck.fail > 0 { failed_hosts += 1; }
    }
    std::process::exit(if failed_hosts > 0 { 1 } else { 0 });
}

struct Checks { host: String, pass: u32, fail: u32 }
impl Checks {
    fn ok(&mut self, what: &str) { self.pass += 1; println!("[{}] PASS {what}", self.host); }
    fn bad(&mut self, what: &str, why: &str) { self.fail += 1; println!("[{}] FAIL {what}: {why}", self.host); }
    fn check(&mut self, what: &str, cond: bool, why: impl FnOnce() -> String) {
        if cond { self.ok(what) } else { let w = why(); self.bad(what, &w) }
    }
    fn state(&mut self, what: &str, r: Result<impl std::fmt::Debug>, want: &str) {
        match r {
            Err(e) if e.sqlstate() == Some(want) => self.ok(what),
            other => self.bad(what, &format!("want SQLSTATE {want}, got {other:?}")),
        }
    }
}

fn one(c: &mut Connection, sql: &str) -> Result<String> {
    let rows = c.query(sql)?.ok_or_else(|| Error::new(format!("{sql}: no rows")))?;
    rows.rows.first().and_then(|r| r[0].clone()).ok_or_else(|| Error::new(format!("{sql}: empty result")))
}

fn count(other: &mut Connection) -> Result<String> { one(other, &format!("SELECT COUNT(*) FROM {T}")) }

fn run(opts: &ConnectOpts, ck: &mut Checks) -> Result<()> {
    let mut c = Connection::connect(opts)?;
    let mut other = Connection::connect(opts)?;   // a second session sees only committed rows
    c.execute(&format!("DROP TABLE {T} IF EXISTS"))?;
    c.execute(&format!("CREATE TABLE {T} (i INT) DISTRIBUTE ON RANDOM"))?;

    // ---- A: empty, blank and comment-only SQL ----
    for sql in ["", "   "] {
        let r = c.query(sql);
        ck.check(&format!("A {sql:?} refused"), r.as_ref().is_err_and(|e| e.message().contains("empty")), || format!("{r:?}"));
    }
    let r = c.query("\0");
    ck.check("A NUL SQL refused", r.as_ref().is_err_and(|e| e.message().contains("NUL")), || format!("{r:?}"));
    for sql in ["-- c", "/* c */"] {
        let r = c.query(sql);
        ck.check(&format!("A {sql:?} gives no result"), matches!(r, Ok(None)), || format!("{r:?}"));
    }
    let (a, b) = (one(&mut c, "SELECT 42"), one(&mut c, "SELECT 43"));
    ck.check("A SELECT 42 then 43 stay in step", matches!((&a, &b), (Ok(x), Ok(y)) if x == "42" && y == "43"),
             || format!("{a:?} {b:?}"));

    // ---- B: transaction API after an error ----
    c.begin()?;
    c.execute(&format!("INSERT INTO {T} VALUES (1)"))?;
    let r = c.query("SELECT 1/0");
    ck.check("B SELECT 1/0 fails", r.is_err(), || format!("{r:?}"));
    ck.check("B transaction_failed()", c.transaction_failed(), || "false".into());
    ck.state("B SELECT 5 after the error", c.query("SELECT 5"), "25P02");
    ck.state("B INSERT after the error", c.execute(&format!("INSERT INTO {T} VALUES (2)")), "25P02");
    ck.state("B commit() of a failed tx", c.commit(), "40000");
    ck.check("B tx closed after commit()", !c.in_transaction() && !c.transaction_failed(), || "still open".into());
    let n = count(&mut other);
    ck.check("B nothing committed (API)", matches!(&n, Ok(v) if v == "0"), || format!("{n:?}"));

    // ---- B: the same in SQL text ----
    c.execute("BEGIN")?;
    c.execute(&format!("INSERT INTO {T} VALUES (1)"))?;
    let r = c.query("SELECT 1/0");
    ck.check("B text: SELECT 1/0 fails", r.is_err(), || format!("{r:?}"));
    ck.state("B text: SELECT 5 after the error", c.query("SELECT 5"), "25P02");
    ck.state("B text: COMMIT of a failed tx", c.execute("COMMIT WORK"), "40000");
    let n = count(&mut other);
    ck.check("B text: nothing committed", matches!(&n, Ok(v) if v == "0"), || format!("{n:?}"));
    let v = one(&mut c, "SELECT 6");
    ck.check("B connection usable after the rollback", matches!(&v, Ok(x) if x == "6"), || format!("{v:?}"));

    // ---- B: three real transactions in a row on one connection ----
    for i in 1..=3 {
        c.begin()?;
        c.execute(&format!("INSERT INTO {T} VALUES ({i})"))?;
        let mid = count(&mut other);
        ck.check(&format!("B tx {i}: other session does not see the row before commit"),
                 matches!(&mid, Ok(v) if *v == (i - 1).to_string()), || format!("{mid:?}"));
        c.commit()?;
        let n = count(&mut other);
        ck.check(&format!("B tx {i}: committed"), matches!(&n, Ok(v) if *v == i.to_string()), || format!("{n:?}"));
    }
    c.begin()?;
    c.execute(&format!("INSERT INTO {T} VALUES (9)"))?;
    c.rollback()?;
    let n = count(&mut other);
    ck.check("B rollback() undoes", matches!(&n, Ok(v) if v == "3"), || format!("{n:?}"));

    // ---- B: guard ----
    {
        let mut tx = c.transaction()?;
        tx.execute(&format!("INSERT INTO {T} VALUES (8)"))?;
    }
    let n = count(&mut other);
    ck.check("B dropped guard rolls back", matches!(&n, Ok(v) if v == "3") && !c.in_transaction(), || format!("{n:?}"));
    let mut tx = c.transaction()?;
    tx.execute(&format!("INSERT INTO {T} VALUES (4)"))?;
    tx.commit()?;
    let n = count(&mut other);
    ck.check("B guard commit", matches!(&n, Ok(v) if v == "4"), || format!("{n:?}"));

    // ---- B + C: nested BEGIN gives a notice, the tx stays open ----
    c.execute("BEGIN")?;
    c.execute("BEGIN")?;
    let nested = c.notices().iter().any(|n| n.contains("already a transaction in progress"));
    ck.check("C nested BEGIN notice", nested, || format!("{:?}", c.notices()));
    ck.state("B nested begin() refused", c.begin(), "25001");
    c.execute("ROLLBACK")?;
    ck.check("B SQL ROLLBACK closes", !c.in_transaction(), || "still open".into());
    ck.state("B commit() without a tx", c.commit(), "25000");

    // ---- C: notices ----
    let r = c.query("EXPLAIN SELECT 1");
    ck.check("C EXPLAIN gives its plan as notices", r.is_ok() && !c.notices().is_empty(),
             || format!("{r:?} {:?}", c.notices()));
    let r = c.query("SHOW DATESTYLE");
    ck.check("C SHOW gives its answer as a notice",
             r.is_ok() && c.notices().iter().any(|n| n.contains("Output style is ISO")),
             || format!("{r:?} {:?}", c.notices()));

    // ---- D: multi-statement ----
    let r = c.query_all("SELECT 1; SELECT 2");
    ck.check("D query_all gives both sets", matches!(&r, Ok(v) if v.len() == 2
        && v[0].rows.as_ref().unwrap().rows[0][0].as_deref() == Some("1")
        && v[1].rows.as_ref().unwrap().rows[0][0].as_deref() == Some("2")), || format!("{r:?}"));
    let r = c.query("SELECT 1; SELECT 2");
    ck.check("D query refuses two sets", r.as_ref().is_err_and(|e| e.message().contains("query_all")), || format!("{r:?}"));
    let r = c.query_all(&format!("INSERT INTO {T} VALUES (5); SELECT i FROM {T} ORDER BY i; SELECT COUNT(*) FROM {T}"));
    ck.check("D DML + two real-table scans", matches!(&r, Ok(v) if v.len() == 3 && v[0].update_count == 1
        && v[1].rows.as_ref().unwrap().rows.len() == 5
        && v[2].rows.as_ref().unwrap().rows[0][0].as_deref() == Some("5")), || format!("{r:?}"));
    let r = c.query_all("SELECT 1; SELECT 1/0; SELECT 3");
    let part = c.take_partial_results();
    ck.check("D error in statement 2 keeps statement 1", r.is_err() && part.len() == 1, || format!("{r:?} {part:?}"));
    let v = one(&mut c, "SELECT 7");
    ck.check("D connection in step after the error", matches!(&v, Ok(x) if x == "7"), || format!("{v:?}"));
    let v = one(&mut c, &format!("SELECT COUNT(*) FROM {T}"));
    ck.check("D single statement on a real table", matches!(&v, Ok(x) if x == "5"), || format!("{v:?}"));

    // ---- review items (#158) ----
    // 1: a client-side refusal must not fail the server transaction
    c.begin()?;
    c.execute(&format!("INSERT INTO {T} VALUES (6)"))?;
    let r = c.query("   ");
    ck.check("R1 blank SQL in a tx is refused", r.is_err() && !c.transaction_failed(), || format!("{r:?}"));
    let r = c.commit();
    let n = count(&mut other);
    ck.check("R1 the tx still commits", r.is_ok() && matches!(&n, Ok(v) if v == "6"), || format!("{r:?} {n:?}"));

    // 2: query() refusing two sets says the statements ran, results kept
    let r = c.query(&format!("INSERT INTO {T} VALUES (7); SELECT 1; SELECT 2"));
    let part = c.take_partial_results();
    let n = count(&mut other);
    ck.check("R2 query() of two sets: error says executed, results kept, INSERT committed",
             r.as_ref().is_err_and(|e| e.message().contains("executed")) && part.len() == 3
                 && part[0].update_count == 1 && matches!(&n, Ok(v) if v == "7"),
             || format!("{r:?} {} {n:?}", part.len()));

    // 5: measured: outside a tx each statement commits on its own, and the
    // server stops at the error
    let r = c.query_all(&format!("INSERT INTO {T} VALUES (8); SELECT 1/0; INSERT INTO {T} VALUES (9)"));
    let part = c.take_partial_results();
    let n = count(&mut other);
    ck.check("R5 outside a tx: the INSERT before the error stays, the one after never runs",
             r.is_err() && part.len() == 1 && matches!(&n, Ok(v) if v == "8"), || format!("{r:?} {part:?} {n:?}"));
    // inside a tx the same SQL loses everything at the rollback
    c.begin()?;
    let r = c.query_all(&format!("INSERT INTO {T} VALUES (10); SELECT 1/0"));
    let failed = c.transaction_failed();
    c.rollback()?;
    let n = count(&mut other);
    ck.check("R5 inside a tx: the error fails the tx and the rollback drops the INSERT",
             r.is_err() && failed && matches!(&n, Ok(v) if v == "8"), || format!("{r:?} {failed} {n:?}"));

    // 8: CALL of a RETURNS REFTABLE procedure gives one result set
    c.execute(&format!("CREATE OR REPLACE PROCEDURE SWR_158_P() RETURNS REFTABLE({T}) LANGUAGE NZPLSQL AS \
        BEGIN_PROC BEGIN EXECUTE IMMEDIATE 'INSERT INTO ' || REFTABLENAME || ' VALUES (7)'; \
        EXECUTE IMMEDIATE 'INSERT INTO ' || REFTABLENAME || ' VALUES (8)'; RETURN REFTABLE; END; END_PROC;"))?;
    let r = c.query("CALL SWR_158_P()");
    ck.check("R8 CALL of a REFTABLE procedure through query()",
             matches!(&r, Ok(Some(rows)) if rows.rows.len() == 2), || format!("{r:?}"));
    c.execute("DROP PROCEDURE SWR_158_P()")?;

    // gap: a refused external-table path inside a tx keeps the tx healthy
    let dir = std::env::temp_dir().join(format!("swr_158_dir_{}", std::process::id()));
    std::fs::create_dir_all(&dir).map_err(|e| Error::new(e.to_string()))?;
    let mut o2 = opts.clone();
    o2.local_data_dir = Some(dir.to_string_lossy().into_owned());
    let mut d = Connection::connect(&o2)?;
    let before = count(&mut other)?;
    d.begin()?;
    d.execute(&format!("INSERT INTO {T} VALUES (11)"))?;
    let r = d.execute(&format!("CREATE EXTERNAL TABLE '/tmp/swr_158_outside.dat' \
        USING (REMOTESOURCE 'odbc' DELIMITER '|') AS SELECT i FROM {T}"));
    let healthy = !d.transaction_failed();
    let rc = d.commit();
    let n = count(&mut other)?;
    ck.check("gap: refused unload in a tx, the tx stays healthy and commits",
             r.as_ref().is_err_and(|e| e.message().contains("refused")) && healthy && rc.is_ok()
                 && n.parse::<i64>().ok() == before.parse::<i64>().ok().map(|b| b + 1),
             || format!("{r:?} healthy={healthy} {rc:?} {before}->{n}"));
    let _ = std::fs::remove_dir_all(&dir);
    let _ = std::fs::remove_file("/tmp/swr_158_outside.dat");
    c.execute(&format!("DELETE FROM {T} WHERE i > 5"))?;

    // ---- regression: external-table unload and reload still work ----
    let f = std::env::temp_dir().join(format!("swr_158_{}.dat", std::process::id()));
    let f = f.to_string_lossy();
    let _ = std::fs::remove_file(&*f);
    let r = c.execute(&format!("CREATE EXTERNAL TABLE '{f}' USING (REMOTESOURCE 'odbc' DELIMITER '|') \
                                AS SELECT i FROM {T}"));
    let lines = std::fs::read_to_string(&*f).map(|t| t.lines().count()).unwrap_or(0);
    ck.check("exttab unload", r.is_ok() && lines == 5, || format!("{r:?}, {lines} lines"));
    let r = c.execute(&format!("INSERT INTO {T} SELECT * FROM EXTERNAL '{f}' (i INT) \
                                USING (REMOTESOURCE 'odbc' DELIMITER '|')"));
    ck.check("exttab reload", matches!(r, Ok(5)), || format!("{r:?}"));
    let _ = std::fs::remove_file(&*f);

    c.execute(&format!("DROP TABLE {T}"))?;
    Ok(())
}
