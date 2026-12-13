//! The catalog extension (CATALOG-AND-LOAD.md sections 3 to 5): the new list
//! wrappers, the external table DDL and `export_ddl`, with recorded rows.
//! The live run is `examples/catalog_ext_e2e.rs`.

use super::*;
use crate::catalog::{self, CatalogRows};
use crate::sqlstate::Json;

const V112: [u32; 4] = [11, 2, 1, 10];
const V72: [u32; 4] = [7, 2, 1, 11];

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
#[cfg(unix)]
fn cat_conn(input: &[u8]) -> (std::os::unix::net::UnixStream, Connection) {
    let (s, mut c) = scripted(input);
    c.nps_version = Some(V112.to_vec());
    c.identifier_case = Some("UPPERCASE".into());
    (s, c)
}
fn columns_of(key: &str) -> Vec<String> {
    let row = catalog::query_row(catalog::doc().unwrap(), key, &V112).unwrap();
    match row.get("columns") {
        Some(Json::Arr(a)) => a.iter().map(|c| match c { Json::Str(s) => s.clone(), _ => panic!() }).collect(),
        _ => panic!(),
    }
}
/// An empty answer with the column count of the query `key`.
fn empty(key: &str) -> Vec<u8> { table(columns_of(key).len(), &[]) }
/// A row of the query `key`: every column NULL except the given ones.
fn row_of<'a>(key: &str, set: &[(&str, &'a str)]) -> Vec<Option<&'a str>> {
    columns_of(key).iter().map(|c| set.iter().find(|(n, _)| n == c).map(|(_, v)| *v)).collect()
}
fn rows_of(key: &str, rows: &[Vec<Option<&str>>]) -> CatalogRows {
    CatalogRows { columns: columns_of(key),
                  rows: rows.iter().map(|r| r.iter().map(|v| v.map(str::to_string)).collect()).collect() }
}

/// Each new wrapper sends the query of its key with its own view, the
/// patterns that the caller gave, and `min_objid` 200000 unless
/// `include_system` is true. An empty list is a valid answer.
#[cfg(unix)]
#[test]
fn list_wrappers_send_their_query() {
    let keys = ["table_sizes", "table_sizes", "sessions", "running_queries", "query_history", "users", "groups",
                "group_members", "functions", "aggregates", "objects", "plain_views"];
    let mut input = Vec::new();
    for k in keys { input.extend(empty(k)); }
    let (s, mut c) = cat_conn(&input);
    {
        let mut cat = c.catalog();
        assert!(cat.table_sizes(Some("DB"), Some("S"), Some("T%"), false).unwrap().is_empty());
        assert!(cat.table_sizes(None, None, None, true).unwrap().is_empty());
        assert!(cat.sessions(Some("U%"), Some("D%")).unwrap().is_empty());
        assert!(cat.running_queries().unwrap().is_empty());
        assert!(cat.query_history(Some("U%"), None).unwrap().is_empty());
        assert!(cat.users(Some("A%")).unwrap().is_empty());
        assert!(cat.groups(Some("G%")).unwrap().is_empty());
        assert!(cat.group_members(Some("G%"), Some("U%")).unwrap().is_empty());
        assert!(cat.functions(None, Some("S"), Some("F%"), false).unwrap().is_empty());
        assert!(cat.aggregates(None, Some("S"), Some("A%"), false).unwrap().is_empty());
        assert!(cat.objects(None, Some("S"), Some("O%"), Some("TABLE"), false).unwrap().is_empty());
        assert!(cat.plain_views(Some("DB"), Some("S"), Some("V%")).unwrap().is_empty());
    }
    let sent = sent_queries(s, c);
    assert_eq!(sent.len(), keys.len(), "{sent:?}");
    let views = ["\"DB\".._v_table_storage_stat", "_v_table_storage_stat", "_v_session", "_v_qrystat", "_v_qryhist",
                 "_v_user", "_v_group", "_v_groupusers", "_v_function", "_v_aggregate", "_v_objects", "\"DB\".._v_view"];
    for (q, v) in sent.iter().zip(views) { assert!(q.contains(&format!("FROM {v}")), "{v}: {q}"); }
    assert!(sent[0].contains("200000") && !sent[1].contains("200000"), "{} / {}", sent[0], sent[1]);
    assert!(sent[1].contains("objid >  0"), "{}", sent[1]);
    assert!(sent[0].contains("'T%'") && sent[0].contains("'S'"), "{}", sent[0]);
    assert!(sent[7].contains("'G%'") && sent[7].contains("'U%'"), "{}", sent[7]);
    assert!(sent[10].contains("'TABLE'") && sent[10].contains("'O%'"), "{}", sent[10]);
    assert!(sent[11].contains("'V%'"), "{}", sent[11]);
    // query_history: newest first.
    assert!(sent[4].contains("ORDER BY qh_tsubmit DESC"), "{}", sent[4]);
}

/// The rows keep the names of the file and SQL NULL; table_sizes keeps
/// NULL as "no storage".
#[cfg(unix)]
#[test]
fn list_rows_keep_names_and_null() {
    let r = row_of("table_sizes", &[("schema", "S"), ("tablename", "T"), ("used_bytes", "0")]);
    let (_s, mut c) = cat_conn(&table(columns_of("table_sizes").len(), &[r]));
    let got = c.catalog().table_sizes(None, None, None, false).unwrap();
    let row = got.row(0).unwrap();
    assert_eq!((row.get("tablename"), row.get("used_bytes"), row.get("allocated_bytes")), (Some("T"), Some("0"), None));
}

/// A lookup of one external table that finds no row is an error, and a
/// failed read is an error.
#[cfg(unix)]
#[test]
fn external_table_not_found_is_an_error() {
    let mut input = empty("external_table");
    input.extend(failed_answer("ERROR:  Permission denied on \"_V_EXTERNAL\""));
    let (_s, mut c) = cat_conn(&input);
    let e = c.catalog().external_table(None, "S", "NOPE").unwrap_err();
    assert!(e.message().contains("no such object"), "{}", e.message());
    let e = c.catalog().external_table(None, "S", "NOPE").unwrap_err();
    assert!(e.message().contains("Permission denied"), "{}", e.message());
}

fn ext_row<'a>(set: &[(&str, &'a str)]) -> Vec<Option<&'a str>> {
    let mut all: Vec<(&str, &str)> = vec![("database", "DB"), ("schema", "ADMIN"), ("tablename", "E"),
        ("dataobject", "/data/e.csv"), ("delim", "|"), ("nullvalue_given", "f"), ("requirequotes", "f"),
        ("datedelim", "-"), ("timedelim", ":"), ("datetimedelim", " "), ("meridiandelim", ""),
        ("format", "TEXT"), ("compress", "FALSE"), ("other_options", "NONE"), ("dataobject_quote", "NO"),
        ("maxerrors", "5"), ("includeheader", "t"), ("recorddelim_given", "f"), ("datestyle", "YMD")];
    for (n, v) in set { all.retain(|(a, _)| a != n); all.push((n, v)); }
    row_of("external_table", &all)
}
fn ext_sources(ext: Vec<Option<&str>>) -> Vec<(String, CatalogRows)> {
    let col = |name: &'static str, ty: &'static str| row_of("columns", &[("attname", name), ("format_type", ty), ("attnotnull", "f")]);
    vec![("external_table".to_string(), rows_of("external_table", &[ext])),
         ("columns".to_string(), rows_of("columns", &[col("ID", "INTEGER"), col("NAME", "CHARACTER VARYING(20)")]))]
}

/// The external table DDL from recorded rows: DATAOBJECT, options that are
/// set, and no clause for an option that is NULL.
#[test]
fn external_table_ddl_from_recorded_rows() {
    let doc = catalog::doc().unwrap();
    let obj = catalog::ddl_object(doc, "external_table", &V112).unwrap();
    let p = [("schema", "ADMIN"), ("relation", "E")];
    let got = catalog::render(doc, obj, "external_table", &p, &ext_sources(ext_row(&[]))).unwrap();
    assert_eq!(got.len(), 1, "{got:?}");
    let ddl = &got[0];
    assert!(ddl.starts_with("CREATE EXTERNAL TABLE \"ADMIN\".\"E\"\n(\n    \"ID\" INTEGER,\n    \"NAME\" CHARACTER VARYING(20)\n)\nUSING\n("), "{ddl}");
    for want in ["DATAOBJECT ('/data/e.csv')", "DELIMITER '|'", "MAXERRORS 5", "INCLUDEHEADER TRUE", "DATESTYLE 'YMD'",
                 "DATEDELIM '-'", "TIMEDELIM ':'", "MERIDIANDELIM ''", "FORMAT 'TEXT'", "COMPRESS 'FALSE'"] {
        assert!(ddl.contains(want), "{want} missing in {ddl}");
    }
    for not in ["NULLVALUE", "ESCAPECHAR", "RECORDDELIM", "REQUIREQUOTES", "SKIPROWS"] {
        assert!(!ddl.contains(not), "{not} must not be in {ddl}");
    }
    assert!(ddl.ends_with(')') || ddl.ends_with(");"), "{ddl}");
    // A table comment renders as for a table.
    let got = catalog::render(doc, obj, "external_table", &p, &ext_sources(ext_row(&[("description", "it's e")]))).unwrap();
    assert_eq!(got[1], "COMMENT ON TABLE \"ADMIN\".\"E\" IS 'it''s e';");
}

/// Every guard of the rule fires, and the refusal names the reason. Without
/// the guard the DDL would lose an option in silence.
#[test]
fn external_table_guards_refuse() {
    let doc = catalog::doc().unwrap();
    let obj = catalog::ddl_object(doc, "external_table", &V112).unwrap();
    let p = [("schema", "ADMIN"), ("relation", "E")];
    for (set, reason) in [
        (("format", "FIXED"), "fixed-length or compressed"),
        (("compress", "TRUE"), "fixed-length or compressed"),
        (("other_options", "SET"), "does not render"),
        (("dataobject_quote", "YES"), "single quote"),
    ] {
        let e = catalog::render(doc, obj, "external_table", &p, &ext_sources(ext_row(&[set]))).unwrap_err();
        assert!(e.message().contains(reason), "{set:?}: {}", e.message());
    }
}

/// The wrapper ddl_external_table runs the external_table rule.
#[cfg(unix)]
#[test]
fn ddl_external_table_through_the_connection() {
    let mut input = table(44, &[ext_row(&[])]);
    let col = |n: &'static str| row_of("columns", &[("attname", n), ("format_type", "INTEGER"), ("attnotnull", "f")]);
    input.extend(table(columns_of("columns").len(), &[col("ID")]));
    let (s, mut c) = cat_conn(&input);
    let got = c.catalog().ddl_external_table(Some("DB"), "ADMIN", "E").unwrap();
    assert!(got[0].starts_with("CREATE EXTERNAL TABLE \"ADMIN\".\"E\""), "{got:?}");
    let sent = sent_queries(s, c);
    assert!(sent[0].contains("\"DB\".._v_external e JOIN \"DB\".._v_extobject o"), "{}", sent[0]);
}

// ---- export_ddl ------------------------------------------------------------

fn export_rows_of(kinds: Option<&[&str]>, version: &[u32]) -> Result<Vec<String>> {
    let doc = catalog::doc()?;
    Ok(catalog::export_rows(doc, version, kinds)?.iter().map(|r| match r.get("object") {
        Some(Json::Str(s)) => s.clone(), _ => panic!() }).collect())
}

/// The order of the export is the order of the rows of the file.
#[test]
fn export_order_comes_from_the_file() {
    for v in [&V112[..], &V72[..]] {
        assert_eq!(export_rows_of(None, v).unwrap(),
                   ["sequence", "table", "external_table", "view", "procedure", "synonym"]);
    }
    // The kinds fold to lower case; the order stays the order of the file.
    assert_eq!(export_rows_of(Some(&["VIEW", "Table"]), &V112).unwrap(), ["table", "view"]);
}

/// The order is DATA: a row that changes rule_order or is_active changes
/// the export, and a kind with no active row is an error.
#[test]
fn export_order_follows_a_changed_row() {
    let doc = Json::parse(include_str!("../../catalog-queries.json")).unwrap();
    let Some(Json::Obj(top)) = Some(&doc) else { panic!() };
    let mut top = top.clone();
    let ddl = top.iter_mut().find(|(k, _)| k == "ddl").unwrap();
    let Json::Obj(ddl_obj) = &mut ddl.1 else { panic!() };
    let export = ddl_obj.iter_mut().find(|(k, _)| k == "export").unwrap();
    let Json::Obj(exp) = &mut export.1 else { panic!() };
    let order = exp.iter_mut().find(|(k, _)| k == "order").unwrap();
    let Json::Arr(rows) = &mut order.1 else { panic!() };
    for r in rows.iter_mut() {
        let Json::Obj(f) = r else { panic!() };
        let kind = match f.iter().find(|(k, _)| k == "object").map(|(_, v)| v) { Some(Json::Str(s)) => s.clone(), _ => panic!() };
        for (k, v) in f.iter_mut() {
            if kind == "table" && k == "rule_order" { *v = Json::Num(100.0); }
            if kind == "view" && k == "is_active" { *v = Json::Bool(false); }
        }
    }
    let doc = Json::Obj(top);
    let got: Vec<String> = catalog::export_rows(&doc, &V112, None).unwrap().iter()
        .map(|r| match r.get("object") { Some(Json::Str(s)) => s.clone(), _ => panic!() }).collect();
    assert_eq!(got, ["sequence", "external_table", "procedure", "synonym", "table"]);
    let e = catalog::export_rows(&doc, &V112, Some(&["table", "view"])).unwrap_err();
    assert!(e.message().contains("no active row for view"), "{}", e.message());
}

/// An empty filter and an unknown kind are caller errors.
#[test]
fn export_filter_errors() {
    let e = export_rows_of(Some(&[]), &V112).unwrap_err();
    assert!(e.message().contains("objects is empty"), "{}", e.message());
    let e = export_rows_of(Some(&["table", "function"]), &V112).unwrap_err();
    assert!(e.message().contains("no active row for function"), "{}", e.message());
    // Functions, aggregates, libraries and materialized views are not exported.
    for k in ["function", "aggregate", "library", "materialized view"] {
        assert!(export_rows_of(Some(&[k]), &V112).is_err(), "{k}");
    }
}

/// The schema goes to a LIKE parameter escaped, a database goes raw, and
/// a None database is left out.
#[test]
fn export_list_params() {
    let doc = catalog::doc().unwrap();
    let rows = catalog::export_rows(doc, &V112, Some(&["table"])).unwrap();
    let got = catalog::list_params(doc, &V112, rows[0], "MY_S%", Some("DB")).unwrap();
    assert!(got.contains(&("schema_pattern".into(), "MY\\_S\\%".into())), "{got:?}");
    assert!(got.contains(&("database".into(), "DB".into())), "{got:?}");
    assert!(got.contains(&("objtype_pattern".into(), "TABLE".into())), "{got:?}");
    let got = catalog::list_params(doc, &V112, rows[0], "S", None).unwrap();
    assert!(!got.iter().any(|(n, _)| n == "database"), "{got:?}");
}

fn view_list(rows: &[(&str, &str)]) -> Vec<u8> {
    table(columns_of("plain_views").len(),
          &rows.iter().map(|(v, id)| row_of("plain_views", &[("database", "DB"), ("schema", "S"), ("viewname", v), ("objid", id)]))
              .collect::<Vec<_>>())
}
fn schema_found(name: &str) -> Vec<u8> {
    table(4, &[row_of("schemas", &[("database", "DB"), ("schema", name)])])
}
fn view_source(name: &str, sql: &str) -> Vec<u8> {
    table(columns_of("view").len(), &[row_of("view", &[("database", "DB"), ("schema", "S"), ("viewname", name), ("objtype", "VIEW"), ("definition", sql)])])
}

/// The whole export: the schema check first, then each kind in file order.
/// Views sort by objid as a number (9 before 10), and each DDL follows.
#[cfg(unix)]
#[test]
fn export_ddl_runs_the_file_order() {
    let mut input = schema_found("S");
    input.extend(view_list(&[("V10", "10"), ("V9", "9")]));
    input.extend(view_source("V9", "SELECT 9;"));
    input.extend(view_source("V10", "SELECT 10;"));
    let (s, mut c) = cat_conn(&input);
    let got = c.catalog().export_ddl("S", Some("DB"), Some(&["VIEW"])).unwrap();
    assert_eq!(got, ["CREATE OR REPLACE VIEW \"S\".\"V9\" AS\nSELECT 9;", "CREATE OR REPLACE VIEW \"S\".\"V10\" AS\nSELECT 10;"]);
    let sent = sent_queries(s, c);
    assert!(sent[0].contains("_v_schema") && sent[0].contains("'S'"), "{}", sent[0]);
    assert!(sent[1].contains("_v_view"), "{}", sent[1]);
    assert!(sent[2].contains("'V9'") && sent[3].contains("'V10'"), "{sent:?}");
}

/// An export of a schema with none of the six kinds is an empty list; all
/// six kinds are listed in the order of the file.
#[cfg(unix)]
#[test]
fn export_ddl_empty_schema_lists_six_kinds() {
    let mut input = schema_found("S");
    for k in ["sequences", "tables", "tables", "plain_views", "procedures", "synonyms"] { input.extend(empty(k)); }
    let (s, mut c) = cat_conn(&input);
    assert!(c.catalog().export_ddl("S", None, None).unwrap().is_empty());
    let sent = sent_queries(s, c);
    assert_eq!(sent.len(), 7, "{sent:?}");
    for (q, v) in sent[1..].iter().zip(["_v_sequence", "_v_table", "_v_table", "_v_view", "_v_procedure", "_v_synonym"]) {
        assert!(q.contains(v), "{v}: {q}");
    }
    assert!(sent[2].contains("'TABLE'") && sent[3].contains("'EXTERNAL TABLE'"), "{sent:?}");
}

/// A schema that does not exist, or a name in the wrong case, is an error
/// and not an empty list; the LIKE match of the check must be exact.
#[cfg(unix)]
#[test]
fn export_ddl_schema_must_exist_exactly() {
    // NPS finds nothing, or LIKE finds a different name (the check is exact).
    let mut input = empty("schemas");
    input.extend(schema_found("S2"));
    let (s, mut c) = cat_conn(&input);
    for _ in 0..2 {
        let e = c.catalog().export_ddl("S", None, None).unwrap_err();
        assert!(e.message().contains("no such schema") && e.message().contains("\"S\""), "{}", e.message());
    }
    // Nothing but the check was sent: no object was listed.
    assert_eq!(sent_queries(s, c).len(), 2);
}

/// A caller error is refused before anything is sent.
#[cfg(unix)]
#[test]
fn export_ddl_argument_errors_send_nothing() {
    let (s, mut c) = cat_conn(&[]);
    assert!(c.catalog().export_ddl("", None, None).unwrap_err().message().contains("needs a schema name"));
    assert!(c.catalog().export_ddl("S", None, Some(&[])).unwrap_err().message().contains("objects is empty"));
    assert!(c.catalog().export_ddl("S", None, Some(&["function"])).is_err());
    assert!(sent_queries(s, c).is_empty());
}

/// A listed object that a guard refuses stops the export with an error that
/// names the object. Without the error the export would skip the table.
#[cfg(unix)]
#[test]
fn export_ddl_names_the_refused_object() {
    let mut input = schema_found("S");
    input.extend(table(7, &[vec![Some("DB"), Some("S"), Some("E"), Some("EXTERNAL TABLE"), Some("O"), None, Some("5")]]));
    input.extend(table(44, &[ext_row(&[("schema", "S"), ("format", "FIXED")])]));
    input.extend(table(columns_of("columns").len(), &[row_of("columns", &[("attname", "ID"), ("format_type", "INTEGER"), ("attnotnull", "f")])]));
    let (_s, mut c) = cat_conn(&input);
    let e = c.catalog().export_ddl("S", Some("DB"), Some(&["external_table"])).unwrap_err();
    assert!(e.message().contains("DDL export of external_table") && e.message().contains("\"E\"")
            && e.message().contains("fixed-length"), "{}", e.message());
}

/// A listed object that is gone before its DDL is an error that names it.
#[cfg(unix)]
#[test]
fn export_ddl_names_a_vanished_object() {
    let mut input = schema_found("S");
    input.extend(view_list(&[("V1", "1")]));
    input.extend(table(columns_of("view").len(), &[]));
    let (_s, mut c) = cat_conn(&input);
    let e = c.catalog().export_ddl("S", None, Some(&["view"])).unwrap_err();
    assert!(e.message().contains("DDL export of view") && e.message().contains("V1") && e.message().contains("no such object"),
            "{}", e.message());
}

// ---- names (CATALOG-AND-LOAD.md 5.1) and the NULL literal ---------------------

/// A connection that has NOT read identifier_case: the first plain name does.
#[cfg(unix)]
fn fresh_conn(input: &[u8]) -> (std::os::unix::net::UnixStream, Connection) {
    let (s, mut c) = scripted(input);
    c.nps_version = Some(V112.to_vec());
    (s, c)
}
fn case_answer(case: &str) -> Vec<u8> { table(1, &[vec![Some(case)]]) }

/// The rule: a plain name folds per character, a quoted name keeps its case.
#[test]
fn fold_name_rules() {
    assert_eq!(catalog::fold_name("UPPERCASE", "admin").unwrap(), "ADMIN");
    assert_eq!(catalog::fold_name("LOWERCASE", "AdMin").unwrap(), "admin");
    // A character with no single-character form stays: ICX_STRAßE, never STRASSE.
    assert_eq!(catalog::fold_name("UPPERCASE", "icx_straße").unwrap(), "ICX_STRAßE");
    assert_eq!(catalog::fold_name("LOWERCASE", "İX").unwrap(), "İx");
    // A quoted name keeps its case; "" is one quote; a single quote is fine.
    assert_eq!(catalog::fold_name("UPPERCASE", "\"admin\"").unwrap(), "admin");
    assert_eq!(catalog::fold_name("UPPERCASE", "\"a\"\"b\"").unwrap(), "a\"b");
    assert_eq!(catalog::fold_name("UPPERCASE", "\"O'Brien\"").unwrap(), "O'Brien");
    // A quoted name needs no identifier_case, even an unknown one.
    assert_eq!(catalog::fold_name("NONSENSE", "\"x\"").unwrap(), "x");
    for bad in ["\"abc", "\"a\"b\"", "\"", "\"a\"\""] {
        assert!(catalog::fold_name("UPPERCASE", bad).is_err(), "{bad:?}");
    }
    // An unknown identifier_case is an error for a plain name, never a guess.
    let e = catalog::fold_name("MIXEDCASE", "admin").unwrap_err();
    assert!(e.message().contains("no active identifier_folds row"), "{}", e.message());
}

/// A plain name reads identifier_case ONCE and folds; the quoted form of
/// the same name sends no identifier_case query and keeps its case.
#[cfg(unix)]
#[test]
fn named_functions_fold_a_plain_name() {
    let mut input = case_answer("UPPERCASE");
    input.extend(empty("tables"));
    input.extend(empty("tables"));
    input.extend(empty("tables"));
    let (s, mut c) = fresh_conn(&input);
    {
        let mut cat = c.catalog();
        cat.tables(Some("mydb"), Some("my_s%"), Some("icx_straße")).unwrap();
        cat.tables(None, Some("a"), None).unwrap();
        cat.tables(Some("\"mydb\""), Some("\"my_s%\""), None).unwrap();
    }
    let sent = sent_queries(s, c);
    assert_eq!(sent.len(), 4, "identifier_case once, then three lists: {sent:?}");
    assert!(sent[0].to_ascii_lowercase().contains("identifier_case"), "{}", sent[0]);
    assert!(sent[1].contains("\"MYDB\"..") && sent[1].contains("'MY_S%'") && sent[1].contains("'ICX_STRAßE'"), "{}", sent[1]);
    assert!(sent[2].contains("'A'"), "{}", sent[2]);
    assert!(sent[3].contains("\"mydb\"..") && sent[3].contains("'my_s%'"), "{}", sent[3]);
}

/// A fully quoted call sends no identifier_case query.
#[cfg(unix)]
#[test]
fn a_fully_quoted_call_reads_no_identifier_case() {
    let (s, mut c) = fresh_conn(&empty("tables"));
    c.catalog().tables(None, Some("\"s\""), Some("\"t\"")).unwrap();
    let sent = sent_queries(s, c);
    assert_eq!(sent.len(), 1, "{sent:?}");
    assert!(sent[0].contains("'s'") && sent[0].contains("'t'"), "{}", sent[0]);
}

/// An unknown identifier_case is an error before any list is sent.
#[cfg(unix)]
#[test]
fn unknown_identifier_case_is_an_error() {
    let (s, mut c) = fresh_conn(&case_answer("MIXEDCASE"));
    let e = c.catalog().tables(None, Some("s"), None).unwrap_err();
    assert!(e.message().contains("no active identifier_folds row"), "{}", e.message());
    assert_eq!(sent_queries(s, c).len(), 1, "only the identifier_case read");
}

/// The generic query() does not fold: it takes the name as stored.
#[cfg(unix)]
#[test]
fn the_generic_query_does_not_fold() {
    let (s, mut c) = fresh_conn(&empty("tables"));
    c.catalog().query("tables", &[("schema_pattern", "my_s")]).unwrap();
    let sent = sent_queries(s, c);
    assert_eq!(sent.len(), 1, "{sent:?}");
    assert!(sent[0].contains("'my_s'"), "{}", sent[0]);
}

/// Names that the export reads from the server's own lists are not folded
/// again: a stored lower-case view name keeps its case.
#[cfg(unix)]
#[test]
fn export_does_not_fold_listed_names() {
    let mut input = case_answer("UPPERCASE");
    input.extend(schema_found("S"));
    input.extend(view_list(&[("v9", "9")]));
    input.extend(view_source("v9", "SELECT 9;"));
    let (s, mut c) = fresh_conn(&input);
    let got = c.catalog().export_ddl("s", Some("db"), Some(&["VIEW"])).unwrap();
    assert_eq!(got, ["CREATE OR REPLACE VIEW \"S\".\"v9\" AS\nSELECT 9;"]);
    let sent = sent_queries(s, c);
    assert!(sent[1].contains("\"DB\"..") && sent[1].contains("'S'"), "{}", sent[1]);
    assert!(sent[3].contains("'v9'") && sent[3].contains("'S'"), "{}", sent[3]);
}

/// keys() of a table that does not exist is a not-found error, not four
/// empty lists; a table with no key gives empty lists.
#[cfg(unix)]
#[test]
fn keys_of_a_missing_table_is_an_error() {
    let (s, mut c) = cat_conn(&empty("table"));
    let e = c.catalog().keys(None, "S", "NOPE").unwrap_err();
    assert!(e.message().contains("no such object"), "{}", e.message());
    let sent = sent_queries(s, c);
    assert_eq!(sent.len(), 1, "only the table query ran: {sent:?}");
    let mut input = table(columns_of("table").len(), &[row_of("table", &[("tablename", "T")])]);
    for k in ["primary_key", "unique_keys", "foreign_keys", "referencing_keys"] { input.extend(empty(k)); }
    let (_s, mut c) = cat_conn(&input);
    let k = c.catalog().keys(None, "S", "T").unwrap();
    assert!(k.primary.is_empty() && k.unique.is_empty() && k.foreign.is_empty() && k.referencing.is_empty());
}

/// A NULL in an {f:literal} or {f:ident} placeholder is an error, never an
/// empty literal or a quoted empty name.
#[test]
fn a_null_literal_or_ident_is_an_error() {
    use crate::sqlstate::Json;
    let doc = Json::parse(r#"{"ddl":{"statement_terminator":";"}}"#).unwrap();
    let obj = Json::parse(r#"{"object_source":"o","clause_order":["c"],"clauses":{"c":{"template":"COMMENT IS {descr:literal} ON {nm:ident}"}}}"#).unwrap();
    for (descr, nm, want) in [(None, Some("N"), "DDL field \"descr\" is NULL and cannot be a literal"),
                              (Some("d"), None, "DDL field \"nm\" is NULL and cannot be an identifier")] {
        let src = vec![("o".to_string(), CatalogRows { columns: vec!["descr".into(), "nm".into()], rows: vec![vec![descr.map(str::to_string), nm.map(str::to_string)]] })];
        let e = catalog::render(&doc, &obj, "x", &[], &src).unwrap_err();
        assert!(e.message().contains(want), "{}", e.message());
    }
}
