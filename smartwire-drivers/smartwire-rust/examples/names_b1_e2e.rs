//! Live check for CATALOG-AND-LOAD.md section 5.1 (names), the #944
//! render hardening and section 6 (transaction, on_connect, status
//! message). Creates the objects ICX_RUST_B1_* in the schema of the test
//! user and drops every one of them at the end. Small catalog queries only.
//!
//!   SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
//!   SMARTWIRE_TEST_DB=<test-db> cargo run --example names_b1_e2e
use smartwire_rs::{ConnectOpts, Connection};

const DROPS: [&str; 6] = ["DROP VIEW ICX_RUST_B1_VOK", "DROP VIEW ICX_RUST_B1_VCMT", "DROP TABLE ICX_RUST_B1_TX",
                          "DROP TABLE icx_rust_b1_straße", "DROP TABLE ICX_RUST_B1_T", "DROP TABLE ICX_RUST_B1_DEF"];

fn main() {
    let env = |k: &str| std::env::var(k).unwrap_or_default();
    let hosts = env("SMARTWIRE_TEST_HOSTS");
    if hosts.is_empty() { eprintln!("set SMARTWIRE_TEST_HOSTS"); std::process::exit(2); }
    let db = env("SMARTWIRE_TEST_DB");
    let mut fails = 0;
    for (k, host) in hosts.split(',').enumerate() {
        let h = format!("host{}", k + 1);
        let mut check = |name: &str, ok: bool, detail: String| {
            if !ok { fails += 1; }
            println!("{} {h} {name}: {detail}", if ok { "ok  " } else { "FAIL" });
        };
        let opts = ConnectOpts::new(host, &db, &env("SMARTWIRE_TEST_USER"), &env("SMARTWIRE_TEST_PASSWORD"))
            .with_on_connect(|c| { c.query("SELECT 1")?; Ok(()) });
        let mut c = match Connection::connect(&opts) {
            Ok(c) => c,
            Err(e) => { check("connect with on_connect", false, e.to_string()); continue; }
        };
        check("connect with on_connect", true, "the function ran".into());
        let sc = match c.query("SELECT CURRENT_SCHEMA").ok().flatten().and_then(|r| r.rows[0][0].clone()) {
            Some(s) => s,
            None => { check("schema", false, "no current schema".into()); continue; }
        };
        let lower = sc.to_lowercase();
        for d in DROPS { let _ = c.execute(d); }
        let setup = [
            "CREATE TABLE ICX_RUST_B1_T (ID INTEGER NOT NULL) DISTRIBUTE ON (ID)",
            "CREATE TABLE icx_rust_b1_straße (ID INTEGER) DISTRIBUTE ON (ID)",
            "CREATE TABLE ICX_RUST_B1_TX (A INTEGER) DISTRIBUTE ON RANDOM",
            "CREATE TABLE ICX_RUST_B1_DEF (A VARCHAR(20) DEFAULT 'a;b--c') DISTRIBUTE ON RANDOM",
            "CREATE VIEW ICX_RUST_B1_VOK AS SELECT ID FROM ICX_RUST_B1_T /* a /* b */ ; */",
            "CREATE VIEW ICX_RUST_B1_VCMT AS SELECT ID FROM ICX_RUST_B1_T -- trailing",
        ];
        let mut ok_setup = true;
        for s in setup {
            if let Err(e) = c.execute(s) { check("setup", false, format!("{s}: {e}")); ok_setup = false; break; }
        }
        if !ok_setup { for d in DROPS { let _ = c.execute(d); } continue; }

        {
            let mut cat = c.catalog();
            let case = cat.identifier_case();
            check("identifier_case", case.as_deref().is_ok_and(|c| c == "UPPERCASE"), format!("{case:?}"));
            let r = cat.columns(None, &lower, "icx_rust_b1_t");
            check("plain lower-case names find the upper-case table", r.as_ref().is_ok_and(|r| r.len() == 1),
                  format!("{:?}", r.as_ref().map(|r| r.len())));
            let r = cat.columns(None, &lower, "\"icx_rust_b1_t\"");
            check("quoted lower-case name is not found", r.as_ref().is_err_and(|e| e.message().contains("no such object")),
                  format!("{:?}", r.as_ref().err().map(|e| e.message().to_string())));
            let r = cat.tables(None, Some(&lower), Some("icx_rust_b1_straße"));
            check("ß stays ß: the plain name finds ICX_RUST_B1_STRAßE",
                  r.as_ref().is_ok_and(|r| r.len() == 1 && r.row(0).and_then(|x| x.get("tablename")) == Some("ICX_RUST_B1_STRAßE")),
                  format!("{:?}", r.as_ref().map(|r| r.row(0).and_then(|x| x.get("tablename")).map(str::to_string))));
            let r = cat.columns(None, &lower, "icx_rust_b1_straße");
            check("columns of the ß table", r.as_ref().is_ok_and(|r| r.len() == 1), format!("{:?}", r.as_ref().map(|r| r.len())));
            let r = cat.export_ddl(&lower, None, Some(&["table"]));
            check("export_ddl plain lower-case schema",
                  r.as_ref().is_ok_and(|s| s.iter().any(|x| x.contains("ICX_RUST_B1_T\"")) && s.iter().any(|x| x.contains("ICX_RUST_B1_STRAßE"))),
                  format!("{:?} statements", r.as_ref().map(|s| s.len())));
            let r = cat.export_ddl(&format!("\"{lower}\""), None, Some(&["table"]));
            check("export_ddl quoted lower-case schema is not found",
                  r.as_ref().is_err_and(|e| e.message().contains("no such schema")), format!("{:?}", r.as_ref().err().map(|e| e.message().to_string())));
            let r = cat.keys(None, &lower, "icx_rust_b1_nope");
            check("keys of a missing table is an error", r.as_ref().is_err_and(|e| e.message().contains("no such object")),
                  format!("{:?}", r.as_ref().err().map(|e| e.message().to_string())));
            let r = cat.keys(None, &lower, "icx_rust_b1_t");
            check("keys of a table with no key: empty lists", r.as_ref().is_ok_and(|k| k.primary.is_empty() && k.foreign.is_empty()), format!("{:?}", r.as_ref().err().map(|e| e.message().to_string())));
            let r = cat.ddl_table(None, &lower, "icx_rust_b1_def");
            check("default with ';' and '--' inside a literal renders",
                  r.as_ref().is_ok_and(|s| s.iter().any(|x| x.contains("'a;b--c'"))), format!("{:?}", r.as_ref().map(|s| s.len())));
            // NPS stores a view definition with its comments removed, and it
            // refuses END_PROC inside a procedure body even inside a word, so
            // the server cannot hold a value that the #944 refusals stop. The
            // refusals are proven offline; here the real rows must still render.
            let r = cat.ddl_view(None, &lower, "icx_rust_b1_vok");
            check("view created with a nested comment that holds ';' renders",
                  r.as_ref().is_ok_and(|s| s.len() == 1 && !s[0].contains("/*")),
                  format!("{:?}", r.as_ref().map(|s| s.len()).map_err(|e| e.message().to_string())));
            let r = cat.ddl_view(None, &lower, "icx_rust_b1_vcmt");
            check("view created with a trailing -- comment renders",
                  r.as_ref().is_ok_and(|s| s.len() == 1 && !s[0].contains("trailing")),
                  format!("{:?}", r.as_ref().map(|s| s.len()).map_err(|e| e.message().to_string())));
        }

        // Section 6: status message, transaction commit and rollback.
        let n = c.execute("INSERT INTO ICX_RUST_B1_TX VALUES (1)");
        check("status_message", n.is_ok() && c.status_message() == Some("INSERT 0 1"), format!("{:?}", c.status_message()));
        let count = |c: &mut Connection| -> i64 {
            c.query("SELECT COUNT(*) FROM ICX_RUST_B1_TX").ok().flatten().and_then(|r| r.rows[0][0].clone()).and_then(|v| v.parse().ok()).unwrap_or(-1)
        };
        {
            let mut tx = c.transaction().unwrap();
            tx.execute("INSERT INTO ICX_RUST_B1_TX VALUES (2)").unwrap();
            let e = tx.execute("COMMIT").unwrap_err();
            check("COMMIT inside transaction() is refused", e.message().contains("refused inside transaction()"), e.message().to_string());
            tx.commit().unwrap();
        }
        check("transaction commit", count(&mut c) == 2, format!("{} rows", count(&mut c)));
        {
            let mut tx = c.transaction().unwrap();
            tx.execute("INSERT INTO ICX_RUST_B1_TX VALUES (3)").unwrap();
        }
        check("transaction drop rolls back", count(&mut c) == 2 && !c.in_transaction(), format!("{} rows", count(&mut c)));
        {
            let tx = c.transaction().unwrap();
            let mut tx = tx;
            tx.execute("INSERT INTO ICX_RUST_B1_TX VALUES (4)").unwrap();
            tx.rollback().unwrap();
        }
        check("transaction rollback", count(&mut c) == 2, format!("{} rows", count(&mut c)));

        for d in DROPS { if let Err(e) = c.execute(d) { println!("note {h} cleanup {d}: {e}"); } }
        let left = c.catalog().tables(None, Some(&lower), Some("icx_rust_b1_%")).map(|r| r.len());
        check("no test object left", left.as_ref().is_ok_and(|n| *n == 0), format!("{left:?}"));
    }
    if fails > 0 { println!("{fails} FAILED"); std::process::exit(1); }
    println!("all checks passed");
}
