//! Live check for CATALOG-AND-LOAD.md section 7.4 (the bulk load):
//! load_rows of every kind into a new table and into an existing table
//! with VARCHAR and NVARCHAR columns; a CSV file with a header; one bad row
//! fails the load with max_errors 0 and is counted with max_errors 1; the
//! rollback cases; NULL, the empty string, a backslash, the delimiter, CR,
//! LF and the text of the NULL marker load back exactly; a plain lower-case
//! name with a sharp s loads into the upper-case table. Each load file is
//! a few rows only (NPS 7.2). Creates the objects ICX_RUST_B2_* and drops
//! every one of them at the end, then checks that none is left.
//!
//!   SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
//!   SMARTWIRE_TEST_DB=<test-db> cargo run --example bulk_load_b2_e2e
use smartwire_rs::{Connection, ConnectOpts, CsvFormat, Date, LoadOptions, Numeric, Time, Timestamp, Value};

const TABLES: [&str; 9] = ["ICX_RUST_B2_NEW", "ICX_RUST_B2_TXT", "ICX_RUST_B2_CSV", "ICX_RUST_B2_E", "ICX_RUST_B2_RB",
                           "ICX_RUST_B2_RB2", "ICX_RUST_B2_STRAßE", "ICX_RUST_B2_JSON", "ICX_RUST_B2_MAP"];

fn drop_all(c: &mut Connection) {
    for t in TABLES { let _ = c.execute(&format!("DROP TABLE \"{t}\"")); }
}

fn texts(c: &mut Connection, sql: &str) -> Result<Vec<Vec<Option<String>>>, String> {
    c.query(sql).map_err(|e| e.to_string())?.map(|r| r.rows).ok_or_else(|| "no result set".to_string())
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
        let opts = ConnectOpts::new(host, &db, &env("SMARTWIRE_TEST_USER"), &env("SMARTWIRE_TEST_PASSWORD"));
        let mut c = match Connection::connect(&opts) {
            Ok(c) => c,
            Err(e) => { check("connect", false, e.to_string()); continue; }
        };
        let version = c.catalog().nps_version().unwrap_or_default();
        drop_all(&mut c);
        let lo = LoadOptions::new;

        // 1. Every kind into a new table: 3 rows, one of them all NULL.
        let d = |y, m, dd| Date::new(y, m, dd).unwrap();
        let rows = vec![
            vec![Value::Int(1), Value::Float(1.5), Value::Numeric("12.345".parse::<Numeric>().unwrap()), Value::Bool(true),
                 Value::Date(d(2024, 1, 2)), Value::Timestamp(Timestamp::new(d(2024, 1, 2), Time::new(3, 4, 5, 6).unwrap())),
                 Value::Time(Time::new(3, 4, 5, 0).unwrap()), Value::Text("a|b\\N\n€".into()),
                 Value::Bytes(b"\x01|\\\n\xff".to_vec())],
            vec![Value::Int(-9_000_000_000), Value::Float(1e-7), Value::Numeric("-0.5".parse::<Numeric>().unwrap()),
                 Value::Bool(false), Value::Date(d(1, 1, 1)),
                 Value::Timestamp(Timestamp::new(d(1999, 12, 31), Time::new(23, 59, 59, 0).unwrap())),
                 Value::Time(Time::new(0, 0, 0, 0).unwrap()), Value::Text("你".into()), Value::Bytes(Vec::new())],
            vec![Value::Null; 9],
        ];
        let cols = ["I", "F", "D", "B", "DT", "TS", "TM", "T", "BY"];
        let r = c.load_rows("icx_rust_b2_new", &rows, &lo().columns(cols));
        check("load_rows every kind into a new table",
              r.as_ref().is_ok_and(|r| r.created && (r.sent, r.inserted, r.rejected) == (3, 3, 0)), format!("{r:?}"));
        let got = texts(&mut c, "SELECT I, F, D, B, DT, TS, TM, T FROM ICX_RUST_B2_NEW ORDER BY I NULLS LAST");
        let want: Vec<Vec<Option<String>>> = vec![
            ["-9000000000", "1e-07", "-0.500", "false", "0001-01-01", "1999-12-31 23:59:59", "00:00:00", "你"].map(|s| Some(s.to_string())).to_vec(),
            ["1", "1.5", "12.345", "true", "2024-01-02", "2024-01-02 03:04:05.000006", "03:04:05", "a|b\\N\n€"].map(|s| Some(s.to_string())).to_vec(),
            vec![None; 8],
        ];
        check("every kind reads back", got.as_ref().is_ok_and(|g| *g == want), format!("{got:?}"));
        let bytes = c.query("SELECT BY FROM ICX_RUST_B2_NEW ORDER BY I NULLS LAST").ok().flatten()
            .map(|r| (0..3).map(|i| r.get_bytes(i, 0).ok().flatten()).collect::<Vec<_>>());
        check("VARBINARY reads back", bytes == Some(vec![Some(Vec::new()), Some(b"\x01|\\\n\xff".to_vec()), None]),
              format!("{bytes:?}"));
        let ddl = texts(&mut c, "SELECT ATTNAME || ' ' || FORMAT_TYPE FROM _V_RELATION_COLUMN WHERE NAME = 'ICX_RUST_B2_NEW' ORDER BY ATTNUM");
        check("new table types come from type_rules", ddl.as_ref().is_ok_and(|g| g.iter().map(|r| r[0].clone().unwrap_or_default()).collect::<Vec<_>>()
              == ["I BIGINT", "F DOUBLE PRECISION", "D NUMERIC(5,3)", "B BOOLEAN", "DT DATE", "TS TIMESTAMP", "TM TIME",
                  "T NATIONAL CHARACTER VARYING(7)", "BY BINARY VARYING(5)"]), format!("{ddl:?}"));

        // 2. An existing table with VARCHAR and NVARCHAR: every special text.
        let specials: [Option<&str>; 12] = [None, Some(""), Some("\\"), Some("|"), Some("\r"), Some("\n"), Some("\\N"),
                                            Some("NULL"), Some(" a "), Some("x\r\ny"), Some("€Š"), Some("a\\|b")];
        let ok = c.execute("CREATE TABLE ICX_RUST_B2_TXT (ID INTEGER, V VARCHAR(20), NV NVARCHAR(20)) DISTRIBUTE ON RANDOM");
        let v = |s: Option<&str>| s.map_or(Value::Null, |s| Value::Text(s.into()));
        let rows: Vec<Vec<Value>> = specials.iter().enumerate().map(|(i, s)| vec![Value::Int(i as i64), v(*s), v(*s)]).collect();
        let r = ok.map_err(|e| e.to_string()).and_then(|_| c.load_rows("ICX_RUST_B2_TXT", &rows, &lo()).map_err(|e| e.to_string()));
        check("load_rows into an existing VARCHAR/NVARCHAR table",
              r.as_ref().is_ok_and(|r| !r.created && r.inserted == 12), format!("{r:?}"));
        let got = texts(&mut c, "SELECT V, NV FROM ICX_RUST_B2_TXT ORDER BY ID");
        let want: Vec<Vec<Option<String>>> = specials.iter().map(|s| vec![s.map(str::to_string), s.map(str::to_string)]).collect();
        check("NULL, '', \\, |, CR, LF, \\N, NULL text, euro sign load back exactly", got.as_ref().is_ok_and(|g| *g == want),
              format!("{got:?}"));

        // 3. load_maps: the keys name the columns.
        let maps = [vec![("id", Value::Int(1)), ("name", Value::Text("m".into()))]];
        let r = c.load_maps("icx_rust_b2_map", &maps, &lo());
        check("load_maps into a new table", r.as_ref().is_ok_and(|r| r.created && r.inserted == 1), format!("{r:?}"));

        // 4. A CSV file with a header.
        let dir = std::env::temp_dir().join(format!("icx-rust-b2-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        let csv = dir.join("in.csv");
        let _ = std::fs::write(&csv, "\u{feff}ID,CODE,AMOUNT,NOTE\r\n1,00123,1.50,\"a, \"\"q\"\"\nline\"\r\n2,77,-12.5,\r\n3,78,0.25,\"\"\r\n");
        let r = c.load_csv("icx_rust_b2_csv", &csv, &CsvFormat::default(), &lo());
        check("load_csv with a header", r.as_ref().is_ok_and(|r| r.created && r.inserted == 3), format!("{r:?}"));
        let got = texts(&mut c, "SELECT ID, CODE, AMOUNT, NOTE FROM ICX_RUST_B2_CSV ORDER BY ID");
        let s = |x: &str| Some(x.to_string());
        let want = vec![vec![s("1"), s("00123"), s("1.50"), s("a, \"q\"\nline")], vec![s("2"), s("77"), s("-12.50"), None],
                        vec![s("3"), s("78"), s("0.25"), s("")]];
        check("CSV values, NULL and '' read back", got.as_ref().is_ok_and(|g| *g == want), format!("{got:?}"));

        // 5. A bad row: max_errors 0 fails, max_errors 1 counts it.
        let _ = c.execute("CREATE TABLE ICX_RUST_B2_E (I INTEGER, T VARCHAR(1)) DISTRIBUTE ON RANDOM");
        let bad = [vec![Value::Int(1), Value::Text("a".into())], vec![Value::Int(2), Value::Text("toolong".into())],
                   vec![Value::Int(3), Value::Text("c".into())]];
        let r = c.load_rows("ICX_RUST_B2_E", &bad, &lo());
        check("max_errors 0: one bad row fails the load",
              r.as_ref().is_err_and(|e| e.bad_rows().first().is_some_and(|b| b.row == 2 && b.column == "T")),
              format!("{:?}", r.as_ref().map_err(|e| (e.to_string(), e.bad_rows().to_vec()))));
        let n = texts(&mut c, "SELECT COUNT(*) FROM ICX_RUST_B2_E");
        check("nothing is inserted", n == Ok(vec![vec![Some("0".into())]]), format!("{n:?}"));
        let r = c.load_rows("ICX_RUST_B2_E", &bad, &lo().max_errors(1));
        check("max_errors 1: the bad row is counted and named",
              r.as_ref().is_ok_and(|r| (r.sent, r.inserted, r.rejected) == (3, 2, 1) && r.bad_rows.len() == 1),
              format!("{r:?}"));

        // 5b. (GH #122) The same with local_data_dir: the work directory is
        // a subdirectory of it. The server log is written there (on Windows
        // relative to the open directory), so the bad row comes back with no
        // WARNING, and nothing is left in local_data_dir.
        let ldd = std::env::temp_dir().join(format!("sw-b2-ldd-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&ldd);
        let mut lo_opts = opts.clone();
        lo_opts.local_data_dir = Some(ldd.to_string_lossy().into_owned());
        match Connection::connect(&lo_opts) {
            Ok(mut lc) => {
                let r = lc.load_rows("ICX_RUST_B2_E", &bad, &lo().max_errors(1));
                // The "rows rejected" WARNING is by design; a log WARNING is the defect.
                let warned: Vec<String> = lc.notices().iter()
                    .filter(|n| n.contains("log file") || n.contains("server log")).cloned().collect();
                check("local_data_dir: the bad row is read back, no log WARNING",
                      r.as_ref().is_ok_and(|r| r.rejected == 1 && r.bad_rows.first().is_some_and(|b| b.row == 2 && b.column == "T"))
                          && warned.is_empty(),
                      format!("{:?} {warned:?}", r.map(|r| r.bad_rows)));
                let left: Vec<_> = std::fs::read_dir(&ldd).map(|d| d.flatten().map(|e| e.file_name()).collect()).unwrap_or_default();
                check("local_data_dir: nothing is left", left.is_empty(), format!("{left:?}"));
            }
            Err(e) => check("local_data_dir: connect", false, e.to_string()),
        }
        let _ = std::fs::remove_dir_all(&ldd);

        // 6. Rollback: a failed load into a new table leaves no table; a load
        // in the caller's transaction is gone after rollback().
        let r = c.load_rows("ICX_RUST_B2_RB", &[vec![Value::Int(1), Value::Text("toolong".into())]],
                            &lo().columns([("I", "INTEGER"), ("T", "VARCHAR(1)")]));
        let exists = texts(&mut c, "SELECT COUNT(*) FROM _V_TABLE WHERE TABLENAME = 'ICX_RUST_B2_RB'");
        check("autocommit: a failed load leaves no new table",
              r.is_err() && exists == Ok(vec![vec![Some("0".into())]]), format!("{exists:?}"));
        let r = c.begin().map_err(|e| e.to_string())
            .and_then(|_| c.load_rows("ICX_RUST_B2_RB2", &[vec![Value::Int(1)]], &lo().columns(["I"])).map_err(|e| e.to_string()));
        let in_tx = c.in_transaction();
        let _ = c.rollback();
        let exists = texts(&mut c, "SELECT COUNT(*) FROM _V_TABLE WHERE TABLENAME = 'ICX_RUST_B2_RB2'");
        check("caller transaction: no commit, rollback() removes the table",
              r.is_ok() && in_tx && exists == Ok(vec![vec![Some("0".into())]]), format!("{r:?} {exists:?}"));

        // 7. A plain lower-case name with a sharp s loads into the upper-case table.
        let _ = c.execute("CREATE TABLE icx_rust_b2_straße (ID INTEGER) DISTRIBUTE ON RANDOM");
        let r = c.load_rows("icx_rust_b2_straße", &[vec![Value::Int(7)]], &lo().columns(["id"]));
        check("icx_rust_b2_straße loads ICX_RUST_B2_STRAßE",
              r.as_ref().is_ok_and(|r| !r.created && r.inserted == 1 && r.table.ends_with(".\"ICX_RUST_B2_STRAßE\"")), format!("{r:?}"));

        // 7b. A plain name with a '.' is refused before any statement; the
        // schema goes into LoadOptions::schema.
        let r = c.load_rows("icx_rust_b2.dot", &[vec![Value::Int(1)]], &lo().columns(["ID"]));
        let exists = texts(&mut c, "SELECT COUNT(*) FROM _V_TABLE WHERE TABLENAME LIKE 'ICX\\_RUST\\_B2.DOT%' ESCAPE '\\'");
        check("a plain name with a '.' is refused, no table",
              r.as_ref().is_err_and(|e| e.sqlstate() == Some("42602")) && exists == Ok(vec![vec![Some("0".into())]]),
              format!("{:?} {exists:?}", r.map_err(|e| e.to_string())));

        // 8. JSON as UTF-8 (NPS 11.2 only: NPS 7.2 has no JSON type).
        if version.first().is_some_and(|v| *v >= 11) {
            let _ = c.execute("CREATE TABLE ICX_RUST_B2_JSON (ID INTEGER, J JSON) DISTRIBUTE ON RANDOM");
            let r = c.load_rows("ICX_RUST_B2_JSON", &[vec![Value::Int(1), Value::Text("{\"a\":\"é€你\"}".into())]], &lo());
            let got = texts(&mut c, "SELECT J FROM ICX_RUST_B2_JSON");
            check("JSON value as UTF-8", r.is_ok() && got == Ok(vec![vec![Some("{\"a\":\"é€你\"}".into())]]), format!("{r:?} {got:?}"));
        }

        let _ = std::fs::remove_dir_all(&dir);
        drop_all(&mut c);
        let left = texts(&mut c, "SELECT TABLENAME FROM _V_TABLE WHERE TABLENAME LIKE 'ICX\\_RUST\\_B2%' ESCAPE '\\'");
        check("no ICX_RUST_B2 object is left", left.as_ref().is_ok_and(|l| l.is_empty()), format!("{left:?}"));
        check("no temporary load directory is left", !std::fs::read_dir(std::env::temp_dir()).map(|d| d.flatten()
              .any(|e| e.file_name().to_string_lossy().starts_with(&format!("smartwire-load-{}-", std::process::id()))))
              .unwrap_or(true), String::new());
    }
    if fails > 0 { println!("{fails} FAILED"); std::process::exit(1); }
    println!("all checks passed");
}
