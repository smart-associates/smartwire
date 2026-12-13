//! Live check for CATALOG-AND-LOAD.md sections 3 to 5: the new catalog
//! lists, the external table DDL and `export_ddl`. Creates the objects
//! ICX_RUST_* in the test database, in the schema of the test user (a
//! table, an external table and a view), calls each new function once, renders the external table
//! DDL, runs it again after a drop, exports the schema, and drops every
//! object at the end. Small catalog queries only; no cancel, no timeout.
//!
//!   SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
//!   SMARTWIRE_TEST_DB=<test-db> cargo run --example catalog_ext_e2e
use smartwire_rs::{ConnectOpts, Connection};

// ICX_RUST_S stands for the schema of the test user. The password user has
// no right to create a schema, so the objects go in its own schema.
const DROPS: [&str; 3] = ["DROP VIEW ICX_RUST_S.ICX_RUST_V", "DROP TABLE ICX_RUST_S.ICX_RUST_E",
                          "DROP TABLE ICX_RUST_S.ICX_RUST_T"];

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
        let mut c = match Connection::connect(&ConnectOpts::new(host, &db, &env("SMARTWIRE_TEST_USER"),
                                                                &env("SMARTWIRE_TEST_PASSWORD"))) {
            Ok(c) => c,
            Err(e) => { check("connect", false, e.to_string()); continue; }
        };
        let sc = match c.query("SELECT CURRENT_SCHEMA").ok().flatten().and_then(|r| r.rows[0][0].clone()) {
            Some(s) => s,
            None => { check("schema", false, "no current schema".into()); continue; }
        };
        let q = |t: &str| t.replace("ICX_RUST_S", &sc);
        for d in DROPS { let _ = c.execute(&q(d)); }
        let setup = [
            "CREATE TABLE ICX_RUST_S.ICX_RUST_T (ID INTEGER NOT NULL, NAME VARCHAR(20)) DISTRIBUTE ON (ID)",
            "CREATE EXTERNAL TABLE ICX_RUST_S.ICX_RUST_E (ID INTEGER, NAME VARCHAR(20)) USING \
             (DATAOBJECT ('/tmp/icx_rust_e.csv') DELIMITER '|' MAXERRORS 5 INCLUDEHEADER TRUE NULLVALUE 'N/A')",
            "COMMENT ON TABLE ICX_RUST_S.ICX_RUST_E IS 'it''s external'",
            "CREATE VIEW ICX_RUST_S.ICX_RUST_V AS SELECT ID FROM ICX_RUST_S.ICX_RUST_T",
        ];
        let mut ok_setup = true;
        for s in setup {
            if let Err(e) = c.execute(&q(s)) { check("setup", false, format!("{s}: {e}")); ok_setup = false; break; }
        }
        if !ok_setup { for d in DROPS { let _ = c.execute(&q(d)); } continue; }
        let mut cat = c.catalog();

        let r = cat.table_sizes(None, Some(&sc), Some("ICX_RUST_%"), false);
        check("table_sizes", r.as_ref().is_ok_and(|r| r.len() == 2), format!("{:?} rows", r.as_ref().map(|r| r.len())));
        let r = cat.sessions(None, None);
        check("sessions", r.as_ref().is_ok_and(|r| r.len() >= 1), format!("{:?} rows", r.as_ref().map(|r| r.len())));
        let r = cat.running_queries();
        check("running_queries", r.is_ok(), format!("{:?} rows", r.as_ref().map(|r| r.len())));
        let r = cat.query_history(None, None);
        check("query_history", r.is_ok(), format!("{:?} rows", r.as_ref().map(|r| r.len())));
        let r = cat.users(None);
        check("users", r.as_ref().is_ok_and(|r| r.len() >= 1), format!("{:?} rows", r.as_ref().map(|r| r.len())));
        let r = cat.groups(None);
        check("groups", r.is_ok(), format!("{:?} rows", r.as_ref().map(|r| r.len())));
        let r = cat.group_members(None, None);
        check("group_members", r.is_ok(), format!("{:?} rows", r.as_ref().map(|r| r.len())));
        let r = cat.functions(None, Some(&sc), Some("ICX_RUST_%"), false);
        check("functions", r.as_ref().is_ok_and(|r| r.is_empty()), format!("{:?} rows", r.as_ref().map(|r| r.len())));
        let r = cat.aggregates(None, Some(&sc), Some("ICX_RUST_%"), false);
        check("aggregates", r.as_ref().is_ok_and(|r| r.is_empty()), format!("{:?} rows", r.as_ref().map(|r| r.len())));
        let r = cat.objects(None, Some(&sc), Some("ICX_RUST_%"), None, false);
        check("objects", r.as_ref().is_ok_and(|r| r.len() == 3), format!("{:?} rows", r.as_ref().map(|r| r.len())));
        let r = cat.plain_views(None, Some(&sc), Some("ICX_RUST_%"));
        check("plain_views", r.as_ref().is_ok_and(|r| r.len() == 1), format!("{:?} rows", r.as_ref().map(|r| r.len())));
        let r = cat.external_table(None, &sc, "ICX_RUST_E");
        check("external_table", r.as_ref().is_ok_and(|r| r.row(0).and_then(|x| x.get("dataobject")) == Some("/tmp/icx_rust_e.csv")),
              format!("{:?}", r.as_ref().map(|r| r.row(0).map(|x| (x.get("delim"), x.get("maxerrors"), x.get("includeheader"))))));
        let r = cat.external_table(None, &sc, "NOPE");
        check("external_table missing", r.as_ref().is_err_and(|e| e.message().contains("no such object")), format!("{:?}", r.as_ref().err().map(|e| e.message().to_string())));

        // ---- the external table DDL: render, drop, run, compare ----
        let before = cat.external_table(None, &sc, "ICX_RUST_E").unwrap();
        let cols_before = cat.columns(None, &sc, "ICX_RUST_E").unwrap();
        let ddl = cat.ddl_external_table(None, &sc, "ICX_RUST_E");
        match ddl {
            Ok(ddl) => {
                check("ddl_external_table", ddl.len() == 2 && ddl[0].contains("DELIMITER '|'") && ddl[0].contains("NULLVALUE 'N/A'")
                      && ddl[1].contains("COMMENT ON TABLE"), format!("{} statements", ddl.len()));
                println!("{}", ddl[0]);
                let mut ok = c.execute(&q("DROP TABLE ICX_RUST_S.ICX_RUST_E")).is_ok();
                for s in &ddl { ok &= c.execute(s.trim_end_matches(';')).map_err(|e| println!("run: {e}")).is_ok(); }
                let mut cat = c.catalog();
                let after = cat.external_table(None, &sc, "ICX_RUST_E").unwrap();
                let cols_after = cat.columns(None, &sc, "ICX_RUST_E").unwrap();
                check("ddl round trip", ok && before.rows == after.rows && cols_before.rows == cols_after.rows,
                      "external_table and columns rows equal before and after".into());
            }
            Err(e) => check("ddl_external_table", false, e.to_string()),
        }
        let mut cat = c.catalog();

        // ---- the export ----
        let all = cat.export_ddl(&sc, None, None);
        match &all {
            Ok(st) => {
                let pos = |p: &str| st.iter().position(|s| s.starts_with(p));
                check("export_ddl", pos("CREATE TABLE").is_some() && pos("CREATE EXTERNAL TABLE") > pos("CREATE TABLE")
                      && pos("CREATE OR REPLACE VIEW") > pos("CREATE EXTERNAL TABLE"), format!("{} statements, table < external table < view", st.len()));
            }
            Err(e) => check("export_ddl", false, e.to_string()),
        }
        let some = cat.export_ddl(&sc, Some(&db), Some(&["View", "TABLE"]));
        check("export_ddl filtered", some.as_ref().is_ok_and(|s| s.iter().any(|x| x.contains("ICX_RUST_V")) && s.iter().any(|x| x.contains("ICX_RUST_T"))
              && !s.iter().any(|x| x.contains("CREATE EXTERNAL"))), format!("{:?} statements", some.as_ref().map(|s| s.len())));
        // A plain lower-case schema folds to the stored name; the quoted form does not.
        let e = cat.export_ddl(&sc.to_lowercase(), None, Some(&["table"]));
        check("export_ddl plain lower case folds", e.is_ok(), format!("{:?}", e.as_ref().err().map(|e| e.message().to_string())));
        let e = cat.export_ddl(&format!("\"{}\"", sc.to_lowercase()), None, None);
        check("export_ddl quoted wrong case", e.as_ref().is_err_and(|e| e.message().contains("no such schema")), format!("{:?}", e.as_ref().err().map(|e| e.message().to_string())));
        let e = cat.export_ddl(&sc, None, Some(&[]));
        check("export_ddl empty filter", e.is_err(), format!("{:?}", e.as_ref().err().map(|e| e.message().to_string())));

        for d in DROPS { if let Err(e) = c.execute(&q(d)) { println!("note {h} cleanup {d}: {e}"); } }
    }
    if fails > 0 { println!("{fails} FAILED"); std::process::exit(1); }
    println!("all checks passed");
}
