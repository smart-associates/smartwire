//! Live check for #1013: the catalog API and the DDL reconstruction.
//! Creates the objects I1013_* in the test database, reads them through
//! the catalog, renders their DDL, drops each object, runs the DDL and
//! compares the catalog rows before and after. Drops everything at the
//! end. Small catalog queries only; no cancel and no timeout.
//!
//!   SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
//!   SMARTWIRE_TEST_DB=<test-db> cargo run --example catalog_1013_e2e
//!
//! SMARTWIRE_1013_OUT=<dir> writes the rendered DDL of each host to
//! <dir>/host<N>.ddl, and SMARTWIRE_1013_KEEP=1 keeps the objects, so that
//! another reader of catalog-queries.json can render the same objects.
use smartwire_rs::{CatalogRows, ConnectOpts, Connection, Keys};

const DROPS: [&str; 8] = ["DROP VIEW I1013_V", "DROP SYNONYM I1013_Y", "DROP SEQUENCE I1013_S",
    "DROP PROCEDURE I1013_PROC(INTEGER)", "DROP TABLE I1013_T", "DROP TABLE I1013_R", "DROP TABLE I1013_P",
    "DROP TABLE I1013_X"];

fn names(r: &CatalogRows, col: &str) -> Vec<String> {
    r.iter().filter_map(|x| x.get(col).map(str::to_string)).collect()
}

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
        for d in DROPS { let _ = c.execute(d); }
        let setup = [
            "CREATE TABLE I1013_P (ID INTEGER NOT NULL, CODE VARCHAR(10), CONSTRAINT I1013_P_PK PRIMARY KEY (ID)) DISTRIBUTE ON (ID)",
            "CREATE TABLE I1013_T (ID INTEGER NOT NULL, NAME VARCHAR(20) DEFAULT 'x''y', AMT NUMERIC(10,2) DEFAULT 0, \
             FLAG BOOLEAN, PID INTEGER, D DATE NOT NULL, \"Mixed Col\" NVARCHAR(5), \
             CONSTRAINT I1013_T_PK PRIMARY KEY (ID), CONSTRAINT I1013_T_UQ UNIQUE (NAME, D), \
             CONSTRAINT I1013_T_FK FOREIGN KEY (PID) REFERENCES I1013_P (ID)) DISTRIBUTE ON (ID, D) ORGANIZE ON (D, PID)",
            "COMMENT ON TABLE I1013_T IS 'it''s a test table'",
            "COMMENT ON COLUMN I1013_T.NAME IS 'the name'",
            "CREATE TABLE I1013_R (A BIGINT, B CHAR(3)) DISTRIBUTE ON RANDOM",
            "CREATE VIEW I1013_V AS SELECT ID, NAME FROM I1013_T WHERE ID > 0",
            "CREATE SEQUENCE I1013_S AS BIGINT START WITH 5 INCREMENT BY 2 MINVALUE 1 MAXVALUE 1000 NO CYCLE",
            "CREATE SYNONYM I1013_Y FOR I1013_T",
        ];
        let mut ok_setup = true;
        for s in setup {
            if let Err(e) = c.execute(s) { check("setup", false, format!("{s}: {e}")); ok_setup = false; }
        }
        let has_proc = match c.execute("CREATE PROCEDURE I1013_PROC(INTEGER) RETURNS INTEGER EXECUTE AS OWNER \
                                        LANGUAGE NZPLSQL AS BEGIN_PROC BEGIN RETURN $1 + 1; END; END_PROC") {
            Ok(_) => true,
            Err(e) => { println!("note {h} no procedure test: {e}"); false }
        };
        if !ok_setup { for d in DROPS { let _ = c.execute(d); } continue; }
        let mut ddl_out = String::new();
        let mut cat = c.catalog();

        // ---- the lists ----
        let v = cat.nps_version();
        check("nps_version", v.as_ref().is_ok_and(|v| v.len() >= 2), format!("{v:?}"));
        let r = cat.databases(None);
        check("databases", r.as_ref().is_ok_and(|r| names(r, "database").contains(&db.to_uppercase())),
              format!("{:?}", r.as_ref().map(|r| r.len())));
        let r = cat.databases(Some("NO\\_SUCH\\_DB%"));
        check("databases, no match is empty", r.as_ref().is_ok_and(|r| r.is_empty()), format!("{:?}", r.map(|r| r.len())));
        let r = cat.tables(None, None, Some("I1013\\_%"));
        let tabs = r.as_ref().map(|r| names(r, "tablename")).unwrap_or_default();
        check("tables", tabs == ["I1013_P", "I1013_R", "I1013_T"], format!("{tabs:?} {:?}", r.as_ref().err()));
        let schema = r.ok().and_then(|r| r.row(0).and_then(|x| x.get("schema").map(str::to_string))).unwrap_or_default();
        let r = cat.schemas(None, None);
        check("schemas", r.as_ref().is_ok_and(|r| names(r, "schema").contains(&schema)), format!("schema {schema:?} {:?}", r.err()));
        // '_' is a LIKE wildcard: the escaped pattern matches the name only.
        let r = cat.tables(Some(&db.to_uppercase()), Some(&schema), Some("I1013_T"));
        check("tables with a database", r.as_ref().is_ok_and(|r| names(r, "tablename") == ["I1013_T"]), format!("{:?}", r.err()));
        let r = cat.views(None, None, Some("I1013\\_%"));
        check("views", r.as_ref().is_ok_and(|r| names(r, "viewname") == ["I1013_V"]), format!("{:?}", r.err()));
        let r = cat.synonyms(None, None, Some("I1013\\_%"));
        check("synonyms", r.as_ref().is_ok_and(|r| names(r, "synonym_name") == ["I1013_Y"]), format!("{:?}", r.err()));
        let r = cat.sequences(None, None, Some("I1013\\_%"));
        check("sequences", r.as_ref().is_ok_and(|r| names(r, "seqname") == ["I1013_S"]), format!("{:?}", r.err()));
        let r = cat.procedures(None, None, Some("I1013\\_%"));
        let args = r.as_ref().ok().and_then(|r| r.row(0).and_then(|x| x.get("arguments").map(str::to_string)));
        check("procedures", r.as_ref().is_ok_and(|r| names(r, "procedure") == if has_proc { vec!["I1013_PROC"] } else { vec![] }),
              format!("{args:?} {:?}", r.err()));
        let r = cat.query_all_databases("tables", &[("table_pattern", "I1013\\_T")]);
        check("tables of all databases", r.as_ref().is_ok_and(|r| names(r, "tablename") == ["I1013_T"]),
              format!("{:?}", r.map(|r| r.len())));

        // ---- columns and keys ----
        let cols = cat.columns(None, &schema, "I1013_T");
        check("columns", cols.as_ref().is_ok_and(|r| names(r, "attname") == ["ID", "NAME", "AMT", "FLAG", "PID", "D", "Mixed Col"]),
              format!("{:?}", cols.as_ref().map(|r| names(r, "format_type"))));
        let keys = cat.keys(None, &schema, "I1013_T");
        check("keys", keys.as_ref().is_ok_and(|k| names(&k.primary, "attname") == ["ID"]
              && names(&k.unique, "attname") == ["NAME", "D"] && names(&k.foreign, "pkrelation") == ["I1013_P"]
              && k.referencing.is_empty()), format!("{:?}", keys.as_ref().err()));
        let pk = cat.keys(None, &schema, "I1013_P");
        check("referencing keys", pk.as_ref().is_ok_and(|k| names(&k.referencing, "relation") == ["I1013_T"]),
              format!("{:?}", pk.err()));
        let r = cat.keys(None, &schema, "I1013_R");
        check("a table with no key gives empty lists", r.as_ref().is_ok_and(|k| *k == Keys::default() || (k.primary.is_empty()
              && k.unique.is_empty() && k.foreign.is_empty() && k.referencing.is_empty())), format!("{:?}", r.err()));

        // ---- failures are errors, never empty answers ----
        let r = cat.columns(None, &schema, "I1013_NO_SUCH");
        check("columns of a missing table is an error", r.as_ref().is_err_and(|e| e.message().contains("no such object")), format!("{r:?}"));
        let r = cat.ddl_table(None, &schema, "I1013_NO_SUCH");
        check("ddl of a missing table is an error", r.is_err(), format!("{r:?}"));
        let r = cat.columns(None, &schema, "I1013_T' OR '1'='1");
        check("a hostile name is a value, not SQL", r.as_ref().is_err_and(|e| e.message().contains("no such object")), format!("{r:?}"));
        let r = cat.tables(Some("NO_SUCH_DB\"; DROP TABLE I1013_T; --"), None, None);
        check("a hostile database name is one identifier", r.is_err(), format!("{:?}", r.map(|r| r.len())));
        let r = cat.tables(None, None, Some("I1013\\_T"));
        check("the table is still there", r.as_ref().is_ok_and(|r| r.len() == 1), format!("{:?}", r.err()));
        let r = cat.query("tables", &[("no_such_param", "x")]);
        check("an unknown parameter is an error", r.is_err(), format!("{:?}", r.map(|r| r.len())));
        drop(cat);
        let _ = c.execute("CREATE EXTERNAL TABLE I1013_X (A INT) USING (DATAOBJECT('/tmp/i1013_x.dat') DELIMITER '|')");
        let r = c.catalog().ddl_table(None, &schema, "I1013_X");
        check("ddl of an external table is refused", r.as_ref().is_err_and(|e| e.message().contains("only a permanent table")),
              format!("{r:?}"));
        let _ = c.execute("DROP TABLE I1013_X");

        // ---- DDL: render, drop, run the DDL, compare the catalog rows ----
        let snapshot = |c: &mut Connection, schema: &str, t: &str| -> smartwire_rs::Result<String> {
            let mut cat = c.catalog();
            let cols = cat.columns(None, schema, t)?;
            let k = cat.keys(None, schema, t)?;
            let dist = cat.query("distribution_columns", &[("schema", schema), ("relation", t)])?;
            let org = cat.query("organize_columns", &[("schema", schema), ("relation", t)])?;
            let tab = cat.query("table", &[("schema", schema), ("relation", t)])?;
            // The object ids change with a new object: leave them out.
            let descr = tab.row(0).and_then(|r| r.get("description").map(str::to_string));
            // atttypid and attcolleng stay; the rows hold no object id.
            Ok(format!("{:?}|{:?}|{:?}|{:?}|{:?}|{:?}|{descr:?}", cols.rows, k.primary.rows, k.unique.rows,
                       k.foreign.rows, dist.rows, org.rows))
        };
        for t in ["I1013_T", "I1013_R", "I1013_P"] {
            let ddl = c.catalog().ddl_table(None, &schema, t);
            match &ddl {
                Ok(d) => { ddl_out.push_str(&format!("-- table {t}\n{}\n", d.join("\n"))); }
                Err(e) => { check(&format!("ddl table {t}"), false, e.to_string()); continue; }
            }
            if t == "I1013_P" { continue; }   // I1013_T refers to it: render only
            let before = snapshot(&mut c, &schema, t);
            let r = (|| -> smartwire_rs::Result<()> {
                c.execute(&format!("DROP TABLE {t}"))?;
                for s in ddl.as_ref().unwrap() { c.execute(s)?; }
                Ok(())
            })();
            let after = snapshot(&mut c, &schema, t);
            check(&format!("ddl table {t} round trip"), r.is_ok() && before.is_ok() && before == after,
                  format!("{} statements {:?} {}", ddl.as_ref().unwrap().len(), r.err(),
                          if before == after { String::new() } else { format!("\n before {before:?}\n after  {after:?}") }));
        }
        let ddl = c.catalog().ddl_table(None, &schema, "I1013_T").unwrap_or_default().join("\n");
        for want in ["\"NAME\" CHARACTER VARYING(20) DEFAULT 'x''y'", "DEFAULT 0", "\"D\" DATE NOT NULL", "\"Mixed Col\"",
                     "PRIMARY KEY (\"ID\")", "UNIQUE (\"NAME\", \"D\")", "FOREIGN KEY (\"PID\") REFERENCES",
                     "DISTRIBUTE ON (\"ID\", \"D\")", "ORGANIZE ON (\"D\", \"PID\")", "IS 'it''s a test table';",
                     "COMMENT ON COLUMN"] {
            check(&format!("table DDL has {want}"), ddl.contains(want), if ddl.contains(want) { String::new() } else { ddl.clone() });
        }
        let rddl = c.catalog().ddl_table(None, &schema, "I1013_R").unwrap_or_default().join("\n");
        check("random distribution", rddl.contains("DISTRIBUTE ON RANDOM"), rddl);

        // view (the view was dropped with its table on some versions: make it again)
        let _ = c.execute("CREATE OR REPLACE VIEW I1013_V AS SELECT ID, NAME FROM I1013_T WHERE ID > 0");
        let vrow = |c: &mut Connection| c.catalog().query("view", &[("schema", &schema), ("view", "I1013_V")])
            .map(|r| format!("{:?}", r.row(0).map(|x| x.get("definition").map(str::to_string))));
        let before = vrow(&mut c);
        match c.catalog().ddl_view(None, &schema, "I1013_V") {
            Err(e) => check("ddl view", false, e.to_string()),
            Ok(d) => {
                ddl_out.push_str(&format!("-- view\n{}\n", d.join("\n")));
                let r = c.execute("DROP VIEW I1013_V").and_then(|_| d.iter().try_for_each(|s| c.execute(s).map(|_| ())));
                let after = vrow(&mut c);
                check("ddl view round trip", r.is_ok() && before.is_ok() && before == after, format!("{d:?} {:?}", r.err()));
            }
        }
        // synonym
        let srow = |c: &mut Connection| c.catalog().query("synonym", &[("schema", &schema), ("synonym", "I1013_Y")]).map(|r| r.rows);
        let before = srow(&mut c);
        match c.catalog().ddl_synonym(None, &schema, "I1013_Y") {
            Err(e) => check("ddl synonym", false, e.to_string()),
            Ok(d) => {
                ddl_out.push_str(&format!("-- synonym\n{}\n", d.join("\n")));
                let r = c.execute("DROP SYNONYM I1013_Y").and_then(|_| d.iter().try_for_each(|s| c.execute(s).map(|_| ())));
                let after = srow(&mut c);
                check("ddl synonym round trip", r.is_ok() && before.is_ok() && before == after, format!("{d:?} {:?}", r.err()));
            }
        }
        // sequence
        let dbu = db.to_uppercase();
        let qrow = |c: &mut Connection| c.catalog().query("sequence_attributes",
            &[("database", &dbu), ("schema", &schema), ("sequence", "I1013_S")]).map(|r| r.rows);
        let before = qrow(&mut c);
        match c.catalog().ddl_sequence(&dbu, &schema, "I1013_S") {
            Err(e) => check("ddl sequence", false, e.to_string()),
            Ok(d) => {
                ddl_out.push_str(&format!("-- sequence\n{}\n", d.join("\n")));
                let r = c.execute("DROP SEQUENCE I1013_S").and_then(|_| d.iter().try_for_each(|s| c.execute(s).map(|_| ())));
                let after = qrow(&mut c);
                check("ddl sequence round trip", r.is_ok() && before.is_ok() && before == after,
                      format!("{d:?} {:?}{}", r.err(), if before == after { String::new() } else { format!("\n before {before:?}\n after  {after:?}") }));
            }
        }
        // procedure
        if let (true, Some(args)) = (has_proc, args) {
            let prow = |c: &mut Connection| c.catalog().query("procedure_definition",
                &[("schema", &schema), ("procedure", "I1013_PROC"), ("arguments", &args)])
                // NPS keeps the signature text as the CREATE wrote it: the DDL quotes
                // the name, so PROCEDURESIGNATURE gets the quotes. Compare the rest.
                .map(|r| r.iter().map(|x| r.columns.iter().zip(x.values()).filter(|(c, _)| *c != "proceduresignature")
                    .map(|(_, v)| v.clone()).collect::<Vec<_>>()).collect::<Vec<_>>());
            let before = prow(&mut c);
            match c.catalog().ddl_procedure(None, &schema, "I1013_PROC", &args) {
                Err(e) => check("ddl procedure", false, e.to_string()),
                Ok(d) => {
                    ddl_out.push_str(&format!("-- procedure\n{}\n", d.join("\n")));
                    let r = c.execute("DROP PROCEDURE I1013_PROC(INTEGER)")
                        .and_then(|_| d.iter().try_for_each(|s| c.execute(s).map(|_| ())));
                    let after = prow(&mut c);
                    check("ddl procedure round trip", r.is_ok() && before.is_ok() && before == after,
                          format!("{d:?} {:?}{}", r.err(), if before == after { String::new() } else { format!("\n before {before:?}\n after  {after:?}") }));
                    let v = c.query("SELECT I1013_PROC(41)").ok().flatten().and_then(|r| r.rows[0][0].clone());
                    check("the recreated procedure runs", v.as_deref() == Some("42"), format!("{v:?}"));
                }
            }
        }
        let out = env("SMARTWIRE_1013_OUT");
        if !out.is_empty() {
            let _ = std::fs::write(format!("{out}/{h}.ddl"), &ddl_out);
            let _ = std::fs::write(format!("{out}/{h}.schema"), &schema);
        }
        if env("SMARTWIRE_1013_KEEP") != "1" {
            for d in DROPS {
                if d.contains("I1013_X") || (!has_proc && d.contains("PROC")) { continue; }
                let r = c.execute(d);
                check(d, r.is_ok(), format!("{:?}", r.err()));
            }
        }
    }
    if fails > 0 { eprintln!("{fails} check(s) failed"); std::process::exit(1); }
    println!("all checks passed");
}
