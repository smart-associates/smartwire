//! (#816, #817) Live E2E: the streaming row iterator and the SQLSTATE of a
//! server error. Run:
//!   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=u SMARTWIRE_TEST_PASSWORD=p \
//!   SMARTWIRE_TEST_DB=<test-db> cargo run --release --example stream_816_e2e [small|whole|stream]
//! small (default): a 100-row table T816R_SMALL; early drop after 10 rows,
//!   a full read, an error in the rows, SQLSTATE 42P01 and 22012.
//! whole | stream: read the 1M-row table T816R_BIG with query() or with
//!   query_iter() and print the peak memory (VmHWM). Run each mode in its
//!   own process. Use ONE host (NPS 11.2): the load is too heavy for 7.2.
//!   T816R_BIG stays until a run with "drop".
//! slow (#822, NPS 11.2): 10,000 rows, a 2 s query timeout, and a 400 ms
//!   pause per 1,000 rows (4 s in all). Every row must arrive. It creates
//!   T822R_TEN and T822R_ROWS and drops them.
//! Every mode drops T816R_SMALL; "drop" also drops T816R_BIG.
use smartwire_rs::{ConnectOpts, Connection, Result};

fn hwm_kib() -> u64 {
    std::fs::read_to_string("/proc/self/status").ok()
        .and_then(|s| s.lines().find(|l| l.starts_with("VmHWM:"))
            .and_then(|l| l.split_whitespace().nth(1)?.parse().ok()))
        .unwrap_or(0)
}

fn main() {
    let env = |k: &str| std::env::var(k).unwrap_or_default();
    let (hosts, user, pwd) = (env("SMARTWIRE_TEST_HOSTS"), env("SMARTWIRE_TEST_USER"), env("SMARTWIRE_TEST_PASSWORD"));
    let db = Some(env("SMARTWIRE_TEST_DB")).filter(|d| !d.is_empty()).unwrap_or_default();
    if hosts.is_empty() || user.is_empty() || db.is_empty() {
        println!("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD (and SMARTWIRE_TEST_DB)");
        std::process::exit(2);
    }
    let mode = std::env::args().nth(1).unwrap_or_else(|| "small".into());
    let mut failed = 0;
    for (i, host) in hosts.split(',').enumerate() {
        let opts = ConnectOpts::new(host, &db, &user, &pwd);
        let mut ck = Checks { host: format!("host{}", i + 1), pass: 0, fail: 0 };
        let r = match mode.as_str() {
            "small" => small(&opts, &mut ck),
            "whole" | "stream" => big(&opts, &mut ck, mode == "stream"),
            "slow" => slow(&opts, &mut ck),
            "drop" => Ok(()),
            m => { println!("unknown mode {m}"); std::process::exit(2) }
        };
        if let Err(e) = r { ck.bad("run", &e.message()); }
        if let Ok(mut c) = Connection::connect(&opts) {
            let _ = c.execute("DROP TABLE T816R_SMALL IF EXISTS");
            if mode == "drop" { let _ = c.execute("DROP TABLE T816R_BIG IF EXISTS"); let _ = c.execute("DROP TABLE T816R_TEN IF EXISTS"); }
        }
        println!("[{}] passed {} failed {}", ck.host, ck.pass, ck.fail);
        if ck.fail > 0 { failed += 1; }
    }
    std::process::exit(if failed > 0 { 1 } else { 0 });
}

struct Checks { host: String, pass: u32, fail: u32 }
impl Checks {
    fn ok(&mut self, what: &str) { self.pass += 1; println!("[{}] PASS {what}", self.host); }
    fn bad(&mut self, what: &str, why: &str) { self.fail += 1; println!("[{}] FAIL {what}: {why}", self.host); }
    fn check(&mut self, what: &str, cond: bool, why: impl FnOnce() -> String) {
        if cond { self.ok(what) } else { let w = why(); self.bad(what, &w) }
    }
}

fn small(opts: &ConnectOpts, ck: &mut Checks) -> Result<()> {
    let mut c = Connection::connect(opts)?;
    c.execute("DROP TABLE T816R_SMALL IF EXISTS")?;
    c.execute("CREATE TABLE T816R_SMALL (A INT) DISTRIBUTE ON RANDOM")?;
    let vals: Vec<String> = (1..=100).map(|i| format!("INSERT INTO T816R_SMALL VALUES ({i})")).collect();
    c.query_all(&vals.join(";"))?;

    // Early drop after 10 rows: the rest is drained, the connection lives.
    {
        let it = c.query_iter("SELECT A FROM T816R_SMALL ORDER BY A")?;
        let ten: Vec<_> = it.take(10).collect::<Result<_>>()?;
        ck.check("early drop: 10 rows read", ten.len() == 10, || format!("{}", ten.len()));
    }
    let n = c.query("SELECT COUNT(*) FROM T816R_SMALL")?.and_then(|r| r.rows[0][0].clone());
    ck.check("connection in step after the early drop", n.as_deref() == Some("100"), || format!("{n:?}"));

    // A full read, in order, with the columns first.
    let it = c.query_iter("SELECT A FROM T816R_SMALL ORDER BY A")?;
    let col = it.columns().first().map(|c| c.name.clone());
    let all: Vec<String> = it.map(|r| r.map(|v| v[0].clone().unwrap_or_default())).collect::<Result<_>>()?;
    ck.check("full read: 100 rows in order", all.len() == 100 && all[0] == "1" && all[99] == "100",
             || format!("{} rows, column {col:?}", all.len()));

    // finish() after 10 rows.
    let mut it = c.query_iter("SELECT A FROM T816R_SMALL")?;
    for _ in 0..10 { it.next(); }
    ck.check("finish() after 10 rows", it.finish().is_ok(), || "error".into());

    // A server error in the answer reaches the caller with its SQLSTATE.
    let errs: Vec<_> = c.query_iter("SELECT 1/(A-50) FROM T816R_SMALL")?.filter_map(|r| r.err()).collect();
    ck.check("error in the rows: 22012", errs.len() == 1 && errs[0].sqlstate() == Some("22012"),
             || format!("{errs:?}"));
    let one = c.query("SELECT 1")?.and_then(|r| r.rows[0][0].clone());
    ck.check("connection in step after the error", one.as_deref() == Some("1"), || format!("{one:?}"));

    // (#817) SQLSTATE of a server error.
    match c.query("SELECT * FROM T816R_NO_SUCH_TABLE") {
        Err(e) => ck.check("missing table: 42P01, server text unchanged",
                           e.sqlstate() == Some("42P01") && e.to_string().starts_with("ERROR:"), || e.message().to_string()),
        Ok(r) => ck.bad("missing table", &format!("no error: {r:?}")),
    }
    match c.query_iter("SELECT * FROM T816R_NO_SUCH_TABLE") {
        Err(e) => ck.check("query_iter, missing table: 42P01", e.sqlstate() == Some("42P01"), || e.message().to_string()),
        Ok(_) => ck.bad("query_iter, missing table", "no error"),
    }
    c.execute("DROP TABLE T816R_SMALL")?;
    Ok(())
}

fn big(opts: &ConnectOpts, ck: &mut Checks, stream: bool) -> Result<()> {
    let mut c = Connection::connect(opts)?;
    let have = c.query("SELECT COUNT(*) FROM _v_table WHERE tablename = 'T816R_BIG'")?
        .and_then(|r| r.rows[0][0].clone());
    if have.as_deref() != Some("1") {
        c.execute("CREATE TABLE T816R_TEN (D INT) DISTRIBUTE ON RANDOM")?;
        let v: Vec<String> = (0..10).map(|i| format!("INSERT INTO T816R_TEN VALUES ({i})")).collect();
        c.query_all(&v.join(";"))?;
        c.execute("CREATE TABLE T816R_BIG AS SELECT a.D + 10*b.D + 100*c.D + 1000*d.D + 10000*e.D + 100000*f.D AS N \
                   FROM T816R_TEN a, T816R_TEN b, T816R_TEN c, T816R_TEN d, T816R_TEN e, T816R_TEN f DISTRIBUTE ON RANDOM")?;
    }
    let before = hwm_kib();
    let t = std::time::Instant::now();
    let rows = if stream {
        let mut n = 0u64;
        for r in c.query_iter("SELECT N FROM T816R_BIG")? { r?; n += 1; }
        n
    } else {
        c.query("SELECT N FROM T816R_BIG")?.map_or(0, |r| r.rows.len() as u64)
    };
    let after = hwm_kib();
    println!("[{}] mode={} rows={rows} VmHWM before={before} KiB after={after} KiB growth={} KiB time={:?}",
             ck.host, if stream { "query_iter" } else { "query" }, after.saturating_sub(before), t.elapsed());
    ck.check("1M rows read", rows == 1_000_000, || format!("{rows}"));
    Ok(())
}

fn slow(opts: &ConnectOpts, ck: &mut Checks) -> Result<()> {
    let mut c = Connection::connect(opts)?;
    c.execute("DROP TABLE T822R_ROWS IF EXISTS")?;
    c.execute("DROP TABLE T822R_TEN IF EXISTS")?;
    c.execute("CREATE TABLE T822R_TEN (D INT) DISTRIBUTE ON RANDOM")?;
    let v: Vec<String> = (0..10).map(|i| format!("INSERT INTO T822R_TEN VALUES ({i})")).collect();
    c.query_all(&v.join(";"))?;
    c.execute("CREATE TABLE T822R_ROWS AS SELECT a.D + 10*b.D + 100*c.D + 1000*d.D AS N \
               FROM T822R_TEN a, T822R_TEN b, T822R_TEN c, T822R_TEN d DISTRIBUTE ON RANDOM")?;
    c.set_query_timeout(Some(std::time::Duration::from_secs(2)));
    let t = std::time::Instant::now();
    let mut n = 0u64;
    let mut err = None;
    for r in c.query_iter("SELECT N FROM T822R_ROWS")? {
        match r { Ok(_) => n += 1, Err(e) => { err = Some(e); break; } }
        if n % 1000 == 0 { std::thread::sleep(std::time::Duration::from_millis(400)); }
    }
    println!("[{}] slow consumer: rows={n} time={:?} error={err:?}", ck.host, t.elapsed());
    ck.check("slow consumer under a 2 s timeout reads all 10,000 rows", n == 10_000 && err.is_none(), || format!("{n} {err:?}"));
    c.set_query_timeout(None);
    c.execute("DROP TABLE T822R_ROWS")?;
    c.execute("DROP TABLE T822R_TEN")?;
    Ok(())
}
