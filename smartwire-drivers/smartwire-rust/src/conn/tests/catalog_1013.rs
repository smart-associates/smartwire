//! (#1013) The catalog reader and the DDL renderer, with recorded catalog
//! rows. The live run is `examples/catalog_1013_e2e.rs`.

use super::*;
use crate::catalog::{self, CatalogRows};
use crate::sqlstate::Json;

const V112: [u32; 4] = [11, 2, 1, 10];

/// A text-row answer with `cols` VARCHAR columns; `None` is SQL NULL.
fn table(cols: usize, rows: &[Vec<Option<&str>>]) -> Vec<u8> {
    let mut t = (cols as i16).to_be_bytes().to_vec();
    for i in 0..cols {
        t.extend_from_slice(format!("C{i}\0").as_bytes());
        t.extend_from_slice(&1043i32.to_be_bytes());
        t.extend_from_slice(&(-1i16).to_be_bytes());
        t.extend_from_slice(&(-1i32).to_be_bytes());
        t.push(0);
    }
    let mut f = frame(b'T', &t);
    for r in rows {
        assert_eq!(r.len(), cols);
        let mut bm = vec![0u8; cols.div_ceil(8)];
        let mut vals = Vec::new();
        for (i, v) in r.iter().enumerate() {
            if let Some(v) = v {
                bm[i / 8] |= 1 << (7 - (i % 8));
                vals.extend_from_slice(&((v.len() + 4) as i32).to_be_bytes());
                vals.extend_from_slice(v.as_bytes());
            }
        }
        bm.extend(vals);
        f.extend(frame(b'D', &bm));
    }
    f.extend(tag("SELECT"));
    f.extend(ready());
    f
}
/// A connection whose server version is already known.
#[cfg(unix)]
fn cat_conn(input: &[u8]) -> (std::os::unix::net::UnixStream, Connection) {
    let (s, mut c) = scripted(input);
    c.nps_version = Some(V112.to_vec());
    c.identifier_case = Some("UPPERCASE".into());
    (s, c)
}
fn rows(columns: &[&str], rows: &[Vec<Option<&str>>]) -> CatalogRows {
    CatalogRows { columns: columns.iter().map(|c| c.to_string()).collect(),
                  rows: rows.iter().map(|r| r.iter().map(|v| v.map(str::to_string)).collect()).collect() }
}
fn query_columns(key: &str) -> Vec<String> {
    let row = catalog::query_row(catalog::doc().unwrap(), key, &V112).unwrap();
    match row.get("columns") { Some(Json::Arr(a)) => a.iter().map(|c| match c { Json::Str(s) => s.clone(), _ => panic!() }).collect(), _ => panic!() }
}

/// The embedded copy is the shared file, byte for byte.
#[test]
fn catalog_copy_equals_the_source() {
    let src = concat!(env!("CARGO_MANIFEST_DIR"), "/../catalog-queries.json");
    if !std::path::Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/../../.git")).exists() {
        eprintln!("SKIPPED catalog_copy_equals_the_source: not in the smartwire repository, so {src} cannot be compared");
        return;
    }
    let other = std::fs::read(src).expect("the shared catalog must be readable from the repo");
    assert!(other == include_bytes!("../../catalog-queries.json"), "src/catalog-queries.json differs from {src}");
}

/// Every query row of the file builds: no placeholder is left, each
/// `:name` became `?`, and the count of values is the count of `?`.
#[test]
fn every_query_row_builds() {
    let doc = catalog::doc().unwrap();
    let Some(Json::Arr(queries)) = doc.get("queries") else { panic!("no queries") };
    assert!(queries.len() >= 20);
    for q in queries {
        let Some(Json::Arr(defs)) = q.get("params") else { panic!() };
        let names: Vec<String> = defs.iter().map(|p| match p.get("name") { Some(Json::Str(s)) => s.clone(), _ => panic!() }).collect();
        let kinds: Vec<&str> = defs.iter().map(|p| match p.get("kind") { Some(Json::Str(s)) => s.as_str(), _ => panic!() }).collect();
        let params: Vec<(&str, &str)> = names.iter().zip(&kinds)
            .map(|(n, k)| (n.as_str(), if *k == "int" { "7" } else { "X" })).collect();
        let (sql, vals) = catalog::build(q, &params).unwrap_or_else(|e| panic!("{q:?}: {e}"));
        assert!(!sql.contains('{') && !sql.contains('}'), "{sql}");
        let bound = kinds.iter().filter(|k| **k != "identifier").count();
        assert_eq!(vals.len(), bound, "{sql}");
        assert_eq!(sql.matches('?').count(), bound, "{sql}");
        // Only the defaults: a row with a required parameter refuses.
        let required = defs.iter().any(|p| matches!(p.get("required"), Some(Json::Bool(true))));
        assert_eq!(catalog::build(q, &[]).is_err(), required, "{sql}");
    }
}

fn custom(sql: &str, params: &str) -> Json {
    Json::parse(&format!(r#"{{"key":"k","view":"_v_x","sql":"{sql}","params":{params},"columns":["a"]}}"#)).unwrap()
}
const PARAMS: &str = r#"[{"name":"database","kind":"identifier","required":false,"default":null},
    {"name":"schema","kind":"value","required":true,"default":null},
    {"name":"pat","kind":"like","required":false,"default":"%"},
    {"name":"min","kind":"int","required":false,"default":200000}]"#;

/// Values are bound, never put in the text. An identifier is quoted with
/// `"` doubled. Text in literals, quoted names and `::` casts stays.
#[test]
fn build_binds_values_and_quotes_identifiers() {
    let row = custom("SELECT ':schema', \\\":pat\\\", '0'::INT FROM {FROM} JOIN {FROM:_v_y} WHERE s = :schema AND n LIKE :pat AND o > :min", PARAMS);
    let (sql, vals) = catalog::build(&row, &[("schema", "A' OR '1'='1")]).unwrap();
    assert_eq!(sql, "SELECT ':schema', \":pat\", '0'::INT FROM _v_x JOIN _v_y WHERE s = ? AND n LIKE ? AND o > ?");
    assert_eq!(vals, vec![Value::Text("A' OR '1'='1".into()), Value::Text("%".into()), Value::Int(200000)]);
    // The value never reaches the SQL text as SQL: the bound literal doubles the quote.
    assert!(render_params(&sql, &vals).unwrap().contains("s = 'A'' OR ''1''=''1'"));
    let (sql, _) = catalog::build(&row, &[("schema", "S"), ("database", "D\"; DROP TABLE t; --"), ("min", "5")]).unwrap();
    assert!(sql.contains("FROM \"D\"\"; DROP TABLE t; --\".._v_x JOIN \"D\"\"; DROP TABLE t; --\".._v_y"), "{sql}");
    // A value that holds a placeholder is not scanned again.
    let (sql, vals) = catalog::build(&row, &[("schema", ":pat {FROM}"), ("database", "{IDENT:schema}:min")]).unwrap();
    assert!(sql.contains("\"{IDENT:schema}:min\".._v_x") && vals[0] == Value::Text(":pat {FROM}".into()), "{sql}");
}

/// A wrong parameter is an error before any SQL exists.
#[test]
fn build_refuses_bad_parameters() {
    let row = custom("SELECT a FROM {FROM} WHERE s = :schema AND n LIKE :pat AND o > :min", PARAMS);
    for (params, want) in [
        (vec![], "needs the parameter \"schema\""),
        (vec![("schema", "S"), ("nope", "x")], "has no parameter \"nope\""),
        (vec![("schema", "S"), ("schema", "T")], "given twice"),
        (vec![("schema", "S"), ("database", "")], "identifier \"database\" is empty"),
        (vec![("schema", "S"), ("database", "a\0b")], "NUL"),
        (vec![("schema", "S"), ("min", "1; DROP")], "must be a whole number"),
    ] {
        let e = catalog::build(&row, &params).expect_err(want);
        assert!(e.message().contains(want), "{want}: {}", e.message());
    }
    let row = custom("SELECT a FROM {FROM} WHERE s = :other", PARAMS);
    assert!(catalog::build(&row, &[("schema", "S")]).unwrap_err().message().contains("uses :other"));
    let row = custom("SELECT a FROM {IDENT:schema}", PARAMS);
    assert!(catalog::build(&row, &[("schema", "S")]).unwrap_err().message().contains("needs the identifier"));
}

/// A NUL byte in a bound value is refused by the bound-parameter path.
#[cfg(unix)]
#[test]
fn nul_in_a_value_is_refused_before_the_send() {
    let (_s, mut c) = cat_conn(&[]);
    let e = c.catalog().columns(None, "S", "T\0X").unwrap_err();
    assert!(e.message().to_ascii_lowercase().contains("nul"), "{}", e.message());
}

/// The row for a key: rule_order, is_active and the version range. A
/// bound compares on as many numbers as it has.
#[test]
fn pick_follows_order_activity_and_version() {
    let doc = Json::parse(r#"{"queries":[
        {"key":"k","rule_order":30,"is_active":true,"min_nps":null,"max_nps":null,"sql":"C"},
        {"key":"k","rule_order":10,"is_active":false,"min_nps":null,"max_nps":null,"sql":"OFF"},
        {"key":"k","rule_order":20,"is_active":true,"min_nps":"11.2","max_nps":null,"sql":"B"},
        {"key":"k","rule_order":15,"is_active":true,"min_nps":"7.2","max_nps":"7.2","sql":"A"},
        {"key":"old","rule_order":10,"is_active":true,"min_nps":null,"max_nps":"7.2","sql":"O"}]}"#).unwrap();
    let sql = |key: &str, v: &[u32]| catalog::query_row(&doc, key, v).map(|r| match r.get("sql") { Some(Json::Str(s)) => s.clone(), _ => panic!() });
    assert_eq!(sql("k", &[7, 2, 1, 11]).unwrap(), "A");
    assert_eq!(sql("k", &[11, 2, 1, 10]).unwrap(), "B");
    assert_eq!(sql("k", &[11, 1]).unwrap(), "C");
    assert_eq!(sql("k", &[7, 3]).unwrap(), "C");
    assert!(sql("old", &[11, 2]).unwrap_err().message().contains("no active row"));
    assert!(sql("nope", &[11, 2]).is_err());
    assert_eq!(catalog::parse_version("Release 7.2.1.11-P2 [Build 7]").unwrap(), [7, 2, 1, 11]);
    assert_eq!(catalog::parse_version("11.2.1.10").unwrap(), [11, 2, 1, 10]);
    assert!(catalog::parse_version("no version").is_err());
}

/// The version comes from the server once, then from the connection.
#[cfg(unix)]
#[test]
fn version_is_read_once() {
    let mut input = table(1, &[vec![Some("Release 11.2.1.10 [Build 300]")]]);
    input.extend(table(5, &[]));
    input.extend(table(5, &[]));
    let (s, mut c) = scripted(&input);
    c.identifier_case = Some("UPPERCASE".into());
    assert_eq!(c.catalog().nps_version().unwrap(), V112);
    assert!(c.catalog().databases(None).unwrap().is_empty());
    assert!(c.catalog().databases(Some("X%")).unwrap().is_empty());
    let sent = sent_queries(s, c);
    assert_eq!(sent.len(), 3, "{sent:?}");
    assert!(sent[2].contains("LIKE 'X%'"), "{sent:?}");
}

/// A failed read is an error, never an empty list: a server error, a
/// lookup with no row, an answer with the wrong columns, no result set.
#[cfg(unix)]
#[test]
fn a_failed_read_is_an_error() {
    let mut input = failed_answer("ERROR:  Permission denied on \"_V_TABLE\"");
    input.extend(table(12, &[]));                 // columns: not_found
    input.extend(table(3, &[vec![Some("a"), Some("b"), Some("c")]]));   // tables has 7 columns
    input.extend(answer(&["SET VARIABLE"]));      // no result set
    input.extend(table(7, &[]));                  // tables: empty is valid
    let (_s, mut c) = cat_conn(&input);
    let e = c.catalog().tables(None, None, None).unwrap_err();
    assert!(e.message().contains("catalog query \"tables\" failed") && e.message().contains("Permission denied"), "{}", e.message());
    let e = c.catalog().columns(None, "S", "T").unwrap_err();
    assert!(e.message().contains("no such object"), "{}", e.message());
    let e = c.catalog().tables(None, None, None).unwrap_err();
    assert!(e.message().contains("gave 3 columns"), "{}", e.message());
    let e = c.catalog().tables(None, None, None).unwrap_err();
    assert!(e.message().contains("no result set"), "{}", e.message());
    assert!(c.catalog().tables(None, None, None).unwrap().is_empty());
}

/// The rows keep SQL NULL, and the names are those of the file.
#[cfg(unix)]
#[test]
fn rows_have_the_names_of_the_file() {
    let (s, mut c) = cat_conn(&table(7, &[vec![Some("DB"), Some("S"), Some("T"), Some("TABLE"), Some("O"), None, Some("201")]]));
    let r = c.catalog().tables(Some("DB"), Some("S"), Some("T\\_%")).unwrap();
    assert_eq!(r.columns, query_columns("tables"));
    let row = r.row(0).unwrap();
    assert_eq!((row.get("tablename"), row.get("description"), row.get("nope")), (Some("T"), None, None));
    assert!(row.has("description") && !row.has("nope"));
    let sent = sent_queries(s, c);
    assert!(sent[0].contains("FROM \"DB\".._v_table WHERE schema LIKE 'S' AND tablename LIKE 'T\\_%'"), "{sent:?}");
    assert_eq!(catalog::escape_like("A_B%C\\"), "A\\_B\\%C\\\\");
}

/// The cross-database view; when NPS refuses it, each database in turn.
/// A failure in one database is an error, never a part of the rows.
#[cfg(unix)]
#[test]
fn all_databases_falls_back_to_each_database() {
    let t = |db: &'static str| table(7, &[vec![Some(db), Some("S"), Some("T"), Some("TABLE"), Some("O"), None, Some("201")]]);
    let dbs = table(5, &[vec![Some("A"), None, None, None, None], vec![Some("B"), None, None, None, None]]);
    let mut input = t("X");
    input.extend(failed_answer("ERROR:  Permission denied on \"_V_TABLE_XDB\"."));
    input.extend(dbs.clone());
    input.extend(t("A"));
    input.extend(t("B"));
    input.extend(failed_answer("ERROR:  Permission denied on \"_V_TABLE_XDB\"."));
    input.extend(dbs);
    input.extend(t("A"));
    input.extend(failed_answer("ERROR:  no access to database B"));
    let (s, mut c) = cat_conn(&input);
    assert_eq!(c.catalog().query_all_databases("tables", &[]).unwrap().len(), 1);
    let r = c.catalog().query_all_databases("tables", &[]).unwrap();
    assert_eq!(r.iter().map(|x| x.get("database").unwrap().to_string()).collect::<Vec<_>>(), ["A", "B"]);
    let e = c.catalog().query_all_databases("tables", &[]).unwrap_err();
    assert!(e.message().contains("no access") && e.message().contains("database \"B\""), "{}", e.message());
    assert!(c.catalog().query_all_databases("columns", &[("schema", "S"), ("relation", "T")]).unwrap_err()
        .message().contains("no cross-database view"));
    assert!(c.catalog().query_all_databases("tables", &[("database", "A")]).is_err());
    let sent = sent_queries(s, c);
    assert!(sent[0].contains("FROM _v_table_xdb") && sent[3].contains("FROM \"A\".._v_table "), "{sent:?}");
}

fn table_sources<'a>(objtype: &'a str, dist: &[Vec<Option<&'a str>>]) -> Vec<(String, CatalogRows)> {
    let col = |n: i32, name: &'static str, ty: &'static str, notnull: &'static str, def: Option<&'static str>, descr: Option<&'static str>| {
        let _ = n;
        vec![Some("DB"), Some("ADMIN"), Some("T"), Some("TABLE"), Some("1"), Some(name), Some(ty), Some(notnull), def, descr, Some("23"), Some("4")]
    };
    let key = |con: &'static str, att: &'static str| vec![Some("DB"), Some("ADMIN"), Some("T"), Some(con), Some("1"), Some(att), Some("f"), Some("f")];
    let fk = vec![Some("DB"), Some("ADMIN"), Some("T"), Some("T_FK"), Some("1"), Some("PID"), Some("DB"), Some("ADMIN"), Some("P"),
                  Some("ID"), Some("1"), Some("NO ACTION"), Some("NO ACTION"), Some("SIMPLE"), Some("f"), Some("f"), Some("P_PK")];
    let cols = |k: &str| query_columns(k);
    let mk = |k: &str, r: &[Vec<Option<&str>>]| CatalogRows { columns: cols(k), rows: r.iter().map(|r| r.iter().map(|v| v.map(str::to_string)).collect()).collect() };
    vec![
        ("table".into(), mk("table", &[vec![Some("DB"), Some("ADMIN"), Some("T"), Some(objtype), Some("O"), Some("it's a table"), Some("201")]])),
        ("columns".into(), mk("columns", &[
            col(1, "ID", "INTEGER", "true", None, None),
            col(2, "NAME", "CHARACTER VARYING(20)", "false", Some("'x''y'::\"NVARCHAR\""), Some("the name")),
            col(3, "AMT", "NUMERIC(10,2)", "f", Some("0"), None),
            col(4, "Mixed \"Col\"", "DATE", "t", None, None)])),
        ("primary_key".into(), mk("primary_key", &[key("T_PK", "ID")])),
        ("unique_keys".into(), mk("unique_keys", &[key("T_UQ", "NAME"), key("T_UQ", "AMT"), key("T_UQ2", "AMT")])),
        ("foreign_keys".into(), mk("foreign_keys", &[fk])),
        ("distribution_columns".into(), mk("distribution_columns", dist)),
        ("organize_columns".into(), mk("organize_columns", &[])),
    ]
}

/// The table DDL from recorded rows: every clause of the rule, in the
/// text form that the live round trip proved.
#[test]
fn table_ddl_from_recorded_rows() {
    let doc = catalog::doc().unwrap();
    let obj = catalog::ddl_object(doc, "table", &V112).unwrap();
    let params = [("schema", "ADMIN"), ("relation", "T")];
    let dist = [vec![Some("DB"), Some("ADMIN"), Some("T"), Some("1"), Some("ID")],
                vec![Some("DB"), Some("ADMIN"), Some("T"), Some("2"), Some("AMT")]];
    let got = catalog::render(doc, obj, "table", &params, &table_sources("TABLE", &dist)).unwrap();
    assert_eq!(got, vec![
        "CREATE TABLE \"ADMIN\".\"T\"\n(\n    \"ID\" INTEGER NOT NULL,\n    \"NAME\" CHARACTER VARYING(20) DEFAULT 'x''y'::\"NVARCHAR\",\n    \
         \"AMT\" NUMERIC(10,2) DEFAULT 0,\n    \"Mixed \"\"Col\"\"\" DATE NOT NULL,\n    \
         CONSTRAINT \"T_PK\" PRIMARY KEY (\"ID\"),\n    CONSTRAINT \"T_UQ\" UNIQUE (\"NAME\", \"AMT\"),\n    \
         CONSTRAINT \"T_UQ2\" UNIQUE (\"AMT\"),\n    \
         CONSTRAINT \"T_FK\" FOREIGN KEY (\"PID\") REFERENCES \"ADMIN\".\"P\" (\"ID\") ON UPDATE NO ACTION ON DELETE NO ACTION\n)\n\
         DISTRIBUTE ON (\"ID\", \"AMT\");".to_string(),
        "COMMENT ON TABLE \"ADMIN\".\"T\" IS 'it''s a table';".to_string(),
        "COMMENT ON COLUMN \"ADMIN\".\"T\".\"NAME\" IS 'the name';".to_string(),
    ]);
    // No distribution column: RANDOM.
    let got = catalog::render(doc, obj, "table", &params, &table_sources("TABLE", &[])).unwrap();
    assert!(got[0].ends_with(")\nDISTRIBUTE ON RANDOM;"), "{}", got[0]);
}

/// The guards of the rule: an external table is refused with the reason,
/// and two object rows never give the DDL of one of them.
#[test]
fn ddl_guards_refuse() {
    let doc = catalog::doc().unwrap();
    let obj = catalog::ddl_object(doc, "table", &V112).unwrap();
    let params = [("schema", "ADMIN"), ("relation", "T")];
    let e = catalog::render(doc, obj, "table", &params, &table_sources("EXTERNAL TABLE", &[])).unwrap_err();
    assert!(e.message().contains("only a permanent table"), "{}", e.message());
    let mut two = table_sources("TABLE", &[]);
    let first = two[0].1.rows[0].clone();
    two[0].1.rows.push(first);
    let e = catalog::render(doc, obj, "table", &params, &two).unwrap_err();
    assert!(e.message().contains("2 object rows, not 1"), "{}", e.message());
    // A sequence with a data type that the query does not know.
    let seq = catalog::ddl_object(doc, "sequence", &V112).unwrap();
    let srow = |ty: Option<&'static str>| vec![("sequence".to_string(), rows(&query_columns("sequence_attributes").iter().map(String::as_str).collect::<Vec<_>>(),
        &[vec![Some("S"), ty, Some("20"), Some("1"), Some("2"), Some("1"), Some("1000"), Some("f"), Some("f"), Some("1"), Some("5")]]))];
    let p = [("database", "DB"), ("schema", "ADMIN"), ("sequence", "S")];
    assert!(catalog::render(doc, seq, "sequence", &p, &srow(None)).unwrap_err().message().contains("DATATYPE"));
    assert_eq!(catalog::render(doc, seq, "sequence", &p, &srow(Some("BIGINT"))).unwrap(),
               ["CREATE SEQUENCE \"ADMIN\".\"S\" AS BIGINT START WITH 5 INCREMENT BY 2 MINVALUE 1 MAXVALUE 1000 NO CYCLE;"]);
}

/// A NULL name never becomes a quoted word in DDL.
#[test]
fn null_identifier_in_ddl_is_an_error() {
    let doc = catalog::doc().unwrap();
    let syn = catalog::ddl_object(doc, "synonym", &V112).unwrap();
    let cols = query_columns("synonym");
    let cols: Vec<&str> = cols.iter().map(String::as_str).collect();
    let p = [("schema", "ADMIN"), ("synonym", "Y")];
    let ok = vec![("synonym".to_string(), rows(&cols, &[vec![Some("DB"), Some("ADMIN"), Some("Y"), Some("DB"), Some("ADMIN"), Some("T"), Some("O"), None]]))];
    assert_eq!(catalog::render(doc, syn, "synonym", &p, &ok).unwrap(), ["CREATE SYNONYM \"ADMIN\".\"Y\" FOR \"DB\".\"ADMIN\".\"T\";"]);
    let bad = vec![("synonym".to_string(), rows(&cols, &[vec![Some("DB"), Some("ADMIN"), Some("Y"), None, Some("ADMIN"), Some("T"), Some("O"), None]]))];
    assert!(catalog::render(doc, syn, "synonym", &p, &bad).unwrap_err().message().contains("is NULL"));
}

/// 'if' is a BOOLEAN test and 'if_set' a presence test: DEFAULT 0 is set.
#[test]
fn truth_and_presence() {
    for v in [Some("t"), Some("true"), Some("1"), Some("YES"), Some("x")] { assert!(catalog::is_true(v), "{v:?}"); }
    for v in [None, Some(""), Some("f"), Some("FALSE"), Some("0"), Some(" no ")] { assert!(!catalog::is_true(v), "{v:?}"); }
    assert!(catalog::is_set(Some("0")) && catalog::is_set(Some("f")) && !catalog::is_set(Some("")) && !catalog::is_set(None));
}

/// ddl() through the connection: the view rule, a missing object, an
/// unknown kind and an unknown parameter.
#[cfg(unix)]
#[test]
fn ddl_through_the_connection() {
    let mut input = table(7, &[vec![Some("DB"), Some("ADMIN"), Some("V"), Some("O"), Some("a 'view'"), Some("SELECT 1;"), Some("VIEW")]]);
    input.extend(table(7, &[]));
    // _v_view also lists a materialized view for an ADMIN user: the guard of the view rule must refuse it.
    input.extend(table(7, &[vec![Some("DB"), Some("ADMIN"), Some("M"), Some("O"), None, Some("SELECT 1;"), Some("MATERIALIZED VIEW")]]));
    let (s, mut c) = cat_conn(&input);
    assert_eq!(c.catalog().ddl_view(None, "ADMIN", "V").unwrap(),
               ["CREATE OR REPLACE VIEW \"ADMIN\".\"V\" AS\nSELECT 1;", "COMMENT ON VIEW \"ADMIN\".\"V\" IS 'a ''view''';"]);
    let e = c.catalog().ddl_view(None, "ADMIN", "NOPE").unwrap_err();
    assert!(e.message().contains("no view") && e.message().contains("no such object"), "{}", e.message());
    let e = c.catalog().ddl_view(None, "ADMIN", "M").unwrap_err();
    assert!(e.message().contains("not rendered as CREATE VIEW"), "{}", e.message());
    assert!(c.catalog().ddl("index", &[]).unwrap_err().message().contains("no active row"));
    assert!(c.catalog().ddl("view", &[("schema", "A"), ("view", "V"), ("x", "y")]).unwrap_err().message().contains("has no parameter"));
    assert_eq!(sent_queries(s, c).len(), 3, "a refused call sends nothing");
}

/// A raw catalog value (a column default here) is text of the owner of the
/// object. A value that could end its place in the statement is refused:
/// the DDL of one object must never carry a second statement.
#[test]
fn a_value_that_ends_its_place_in_the_ddl_is_refused() {
    let doc = catalog::doc().unwrap();
    let obj = catalog::ddl_object(doc, "table", &V112).unwrap();
    let params = [("schema", "ADMIN"), ("relation", "T")];
    for bad in ["0); DROP TABLE \"ADMIN\".\"X\"; --", "0;", "'x", "\"x", "0 -- note", "0 /* open", "0 /* a /* b */ ; ", "0 /* a /* b */ */ ; 1", "\0", "0 /* a /* b */"] {
        let mut src = table_sources("TABLE", &[]);
        src[1].1.rows[1][8] = Some(bad.to_string());
        let e = catalog::render(doc, obj, "table", &params, &src).unwrap_err();
        assert!(e.message().contains(catalog::UNSAFE_DDL), "{bad:?}: {}", e.message());
    }
    // The same characters inside a literal, a name or a closed comment stay.
    for good in ["'a;b--c'", "\"a;b\"", "0 /* ; */", "0 -- c\n", "0 /* a /* b ; */ ; */"] {
        let mut src = table_sources("TABLE", &[]);
        src[1].1.rows[1][8] = Some(good.to_string());
        let got = catalog::render(doc, obj, "table", &params, &src).unwrap();
        assert!(got[0].contains(good), "{good:?}");
    }
}

/// The rules of the two checks, one case for each.
#[test]
fn fragment_and_body_checks() {
    assert!(catalog::check_fragment("SELECT 1;  \n", true).is_ok(), "one ';' at the end of a statement value");
    assert!(catalog::check_fragment("SELECT 1;", false).is_err());
    assert!(catalog::check_fragment("SELECT 1; SELECT 2", true).is_err());
    assert!(catalog::check_fragment("a\0b", true).is_err());
    assert!(catalog::check_fragment("'it''s' || \"q\"\"n\"", false).is_ok());
    assert!(catalog::check_body("BEGIN RETURN 1; END;").is_ok(), "a body is not SQL: ';' is allowed");
    assert!(catalog::check_body("BEGIN END; end_proc; DROP TABLE X;").is_err());
    assert!(catalog::check_body("x\0").is_err());
}

/// A procedure body with the close mark is refused; a body with ';' and
/// quotes is rendered as it is.
#[test]
fn procedure_body_cannot_close_itself() {
    let doc = catalog::doc().unwrap();
    let obj = catalog::ddl_object(doc, "procedure", &V112).unwrap();
    let src_name = match obj.get("object_source") { Some(Json::Str(s)) => s.clone(), _ => panic!("no object_source") };
    let cols = query_columns("procedure_definition");
    let p = [("schema", "ADMIN"), ("procedure", "P"), ("arguments", "()")];
    let mk = |body: &str| {
        let row: Vec<Option<String>> = cols.iter().map(|c| Some(match c.as_str() {
            "proceduresource" => body.to_string(),
            "executedasowner" => "t".to_string(),
            "varargs" => "f".to_string(),
            "arguments" => "()".to_string(),
            "returns" => "INTEGER".to_string(),
            _ => "P".to_string(),
        })).collect();
        vec![(src_name.clone(), CatalogRows { columns: cols.clone(), rows: vec![row] })]
    };
    let got = catalog::render(doc, obj, "procedure", &p, &mk("\nBEGIN\n  RETURN 'a;b';\nEND;\n")).unwrap();
    assert!(got[0].contains("BEGIN_PROC\nBEGIN\n  RETURN 'a;b';\nEND;\nEND_PROC"), "{}", got[0]);
    let e = catalog::render(doc, obj, "procedure", &p, &mk("\nBEGIN END;\nEND_PROC;\nDROP TABLE X;\n")).unwrap_err();
    assert!(e.message().contains(catalog::UNSAFE_DDL), "{}", e.message());
}
