package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.Wire;

import java.sql.ResultSet;
import java.sql.SQLException;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Offline checks for CATALOG-AND-LOAD.md sections 3 to 5: the catalog
 * lists of SmartWireCatalog, the DDL of an external table, and exportDdl.
 * The expected DDL texts and export orders are the output of the reference
 * reader packaging/catalog_queries.py for the same recorded catalog rows
 * (packaging/tests/test_catalog_queries_943.py). The live proof is
 * testing/catalog_queries/catalog_ext_live.py through this driver.
 */
public class CatalogExtTest {
    static int checks;
    static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError("FAIL " + what);
        checks++;
    }
    static final int[] V112 = {11, 2, 1, 10}, V72 = {7, 2, 1, 11};

    static Map<String, String> row(String... kv) {
        Map<String, String> m = new LinkedHashMap<>();
        for (int i = 0; i < kv.length; i += 2) m.put(kv[i], kv[i + 1]);
        return m;
    }
    static Map<String, Object> params(String... kv) {
        Map<String, Object> m = new LinkedHashMap<>();
        for (int i = 0; i < kv.length; i += 2) m.put(kv[i], kv[i + 1]);
        return m;
    }
    interface Call { void run() throws Exception; }
    static void refused(String what, String state, String part, Call c) throws Exception {
        try { c.run(); check(false, what + ": an error was expected"); }
        catch (SQLException e) {
            check(state.equals(e.getSQLState()), what + ": SQLSTATE " + state + ", got " + e.getSQLState() + " " + e.getMessage());
            check(String.valueOf(e.getMessage()).contains(part), what + ": the message has '" + part + "': " + e.getMessage());
        }
    }

    public static void main(String[] a) throws Exception {
        externalTableDdl();
        exportOrder();
        exportRefusals();
        namedLists();
        listErrors();
        throughThePool();
        System.out.println("[OK] CatalogExtTest: " + checks + " checks passed");
    }

    // ---- section 4: the DDL of an external table ------------------------------------------

    /** EXT_ROW of the reference test, as text (the driver reads every catalog value as text). */
    static Map<String, String> extRow() {
        return row("database", "DB1", "schema", "ADMIN", "tablename", "E1", "description", "an external table",
            "dataobject", "/tmp/e1.dat", "delim", ";", "escape", "\\", "nullvalue", "N/A", "nullvalue_given", "t",
            "quotedvalue", "DOUBLE", "requirequotes", "t", "maxerrors", "7", "maxrows", "1000", "skiprows", "1",
            "fillrecord", "t", "truncstring", "t", "crinstring", "t", "ctrlchars", "t", "lfinstring", "t",
            "ignorezero", "t", "datestyle", "DMY", "datedelim", "/", "timestyle", "12HOUR", "timedelim", ".",
            "datetimedelim", "T", "meridiandelim", "_", "decimaldelim", ",", "boolstyle", "Y_N", "encoding", "INTERNAL",
            "y2base", "1950", "logdir", "/tmp", "remotesource", "ODBC", "socketbufsize", "65536", "includezeroseconds", "t",
            "timeextrazeros", "t", "disablenfc", "t", "includeheader", "t", "adjustdistzeroint", null,
            "recorddelim", null, "recorddelim_given", "f", "format", "TEXT", "compress", "FALSE",
            "other_options", "NONE", "dataobject_quote", "NO");
    }

    /** EXT_EMPTY of the reference test: '' is a real value, a NULL BOOLEAN renders nothing. */
    static Map<String, String> extEmpty() {
        Map<String, String> m = new LinkedHashMap<>();
        for (String k : extRow().keySet()) m.put(k, null);
        m.putAll(row("database", "DB1", "schema", "ADMIN", "tablename", "E2", "dataobject", "/tmp/e2.dat",
            "delim", "\t", "nullvalue", "", "nullvalue_given", "t", "quotedvalue", "SINGLE", "maxerrors", "0", "datestyle", "YMD",
            "datedelim", "", "timestyle", "24HOUR", "timedelim", "", "datetimedelim", "", "meridiandelim", "", "boolstyle", "1_0",
            "encoding", "UTF8", "logdir", "/tmp", "socketbufsize", "8388608", "recorddelim", "", "recorddelim_given", "t", "format", "TEXT",
            "compress", "FALSE", "other_options", "NONE", "dataobject_quote", "NO"));
        return m;
    }

    static List<Map<String, String>> extCols() {
        return new ArrayList<>(List.of(
            row("attnum", "1", "attname", "ID", "format_type", "INTEGER", "attnotnull", "t", "coldefault", null, "description", null),
            row("attnum", "2", "attname", "NAME", "format_type", "CHARACTER VARYING(20)", "attnotnull", "f", "coldefault", null,
                "description", "the name's text")));
    }

    static CatalogQueries.Fetch extFetch(Map<String, String> objRow) {
        return (q, sql) -> {
            String k = q.get("key").toString();
            if (k.equals("external_table")) return new ArrayList<>(List.of(objRow));
            if (k.equals("columns")) return extCols();
            throw new AssertionError("FAIL an unexpected query " + k);
        };
    }

    static void externalTableDdl() throws Exception {
        Map<String, Object> doc = CatalogQueries.shipped();
        List<String> got = CatalogQueries.renderDdl(doc, "external_table", V112, params("schema", "ADMIN", "relation", "E1"), extFetch(extRow()));
        check(got.equals(List.of(
            "CREATE EXTERNAL TABLE \"ADMIN\".\"E1\"\n(\n    \"ID\" INTEGER NOT NULL,\n    \"NAME\" CHARACTER VARYING(20)\n)\n"
            + "USING\n(\n    DATAOBJECT ('/tmp/e1.dat')\n    DELIMITER ';'\n    ESCAPECHAR '\\'\n    NULLVALUE 'N/A'\n"
            + "    QUOTEDVALUE 'DOUBLE'\n    REQUIREQUOTES TRUE\n    MAXERRORS 7\n    MAXROWS 1000\n    SKIPROWS 1\n"
            + "    FILLRECORD TRUE\n    TRUNCSTRING TRUE\n    CRINSTRING TRUE\n    CTRLCHARS TRUE\n    LFINSTRING TRUE\n"
            + "    IGNOREZERO TRUE\n    DATESTYLE 'DMY'\n    DATEDELIM '/'\n    TIMESTYLE '12HOUR'\n    TIMEDELIM '.'\n"
            + "    DATETIMEDELIM 'T'\n    MERIDIANDELIM '_'\n    DECIMALDELIM ','\n    BOOLSTYLE 'Y_N'\n"
            + "    ENCODING 'INTERNAL'\n    Y2BASE 1950\n    LOGDIR '/tmp'\n    REMOTESOURCE 'ODBC'\n"
            + "    SOCKETBUFSIZE 65536\n    INCLUDEZEROSECONDS TRUE\n    TIMEEXTRAZEROS TRUE\n    DISABLENFC TRUE\n"
            + "    INCLUDEHEADER TRUE\n    FORMAT 'TEXT'\n    COMPRESS 'FALSE'\n);",
            "COMMENT ON TABLE \"ADMIN\".\"E1\" IS 'an external table';",
            "COMMENT ON COLUMN \"ADMIN\".\"E1\".\"NAME\" IS 'the name''s text';")), "reference DDL of an external table with many options: " + got);
        got = CatalogQueries.renderDdl(doc, "external_table", V72, params("schema", "ADMIN", "relation", "E2"), extFetch(extEmpty()));
        check(got.equals(List.of(
            "CREATE EXTERNAL TABLE \"ADMIN\".\"E2\"\n(\n    \"ID\" INTEGER NOT NULL,\n    \"NAME\" CHARACTER VARYING(20)\n)\n"
            + "USING\n(\n    DATAOBJECT ('/tmp/e2.dat')\n    DELIMITER '\t'\n    NULLVALUE ''\n    QUOTEDVALUE 'SINGLE'\n"
            + "    MAXERRORS 0\n    DATESTYLE 'YMD'\n    DATEDELIM ''\n    TIMESTYLE '24HOUR'\n    TIMEDELIM ''\n"
            + "    DATETIMEDELIM ''\n    MERIDIANDELIM ''\n    BOOLSTYLE '1_0'\n    ENCODING 'UTF8'\n    LOGDIR '/tmp'\n"
            + "    SOCKETBUFSIZE 8388608\n    RECORDDELIM ''\n    FORMAT 'TEXT'\n    COMPRESS 'FALSE'\n);",
            "COMMENT ON COLUMN \"ADMIN\".\"E2\".\"NAME\" IS 'the name''s text';")), "reference DDL of an external table with empty values: " + got);
        Map<String, String> noRd = extEmpty();
        noRd.put("recorddelim", null); noRd.put("recorddelim_given", "f");
        got = CatalogQueries.renderDdl(doc, "external_table", V72, params("schema", "ADMIN", "relation", "E2"), extFetch(noRd));
        check(!got.get(0).contains("RECORDDELIM"), "the default record delimiter is not rendered");
        // Each guard of the rule fires, and gives no DDL.
        String[][] guards = {{"format", "FIXED"}, {"format", "INTERNAL"}, {"compress", "TRUE"}, {"other_options", "SET"}, {"dataobject_quote", "YES"}};
        for (String[] g : guards) {
            Map<String, String> bad = extRow();
            bad.put(g[0], g[1]);
            refused("the guard " + g[0] + " = " + g[1], "0A000", g[0] + " is '" + g[1] + "'",
                () -> CatalogQueries.renderDdl(doc, "external_table", V112, params("schema", "ADMIN", "relation", "E1"), extFetch(bad)));
        }
        refused("no such external table", "42704", "no such object",
            () -> CatalogQueries.renderDdl(doc, "external_table", V112, params("schema", "ADMIN", "relation", "NONE"), (q, sql) -> new ArrayList<>()));
    }

    // ---- section 5: the DDL export ---------------------------------------------------------

    /** The list rows and the DDL rows of the schema MY_S (the reference _export_catalog), with distinct names. */
    static final class ExportCatalog implements CatalogQueries.Fetch {
        final List<String> lists = new ArrayList<>();   // "key: sql" of each list query
        final Map<String, List<Map<String, String>>> listRows = new LinkedHashMap<>();
        final Map<String, List<Map<String, String>>> ddlRows = new LinkedHashMap<>();
        final List<Map<String, String>> schemas = new ArrayList<>(List.of(row("database", "DB1", "schema", "MY_S", "owner", "U", "schemaid", "4")));
        String refuseExternal;   // a format that the external table row gets, or null

        ExportCatalog() {
            listRows.put("sequences", rows(row("database", "DB1", "schema", "MY_S", "seqname", "SEQ_Q", "owner", "U", "objid", "5")));
            // Name order and creation order differ: CHILD_T (objid 9) refers to PARENT_T (objid 7).
            listRows.put("TABLE", rows(tab("CHILD_T", "9"), tab("PARENT_T", "7")));
            listRows.put("EXTERNAL TABLE", rows(row("database", "DB1", "schema", "MY_S", "tablename", "EXT_E1", "objtype", "EXTERNAL TABLE",
                "owner", "U", "description", null, "objid", "8")));
            // objid 11 and 12 sort as numbers; as text "11" < "9" would also hold, so add VIEW_C with objid 100.
            listRows.put("plain_views", rows(view("VIEW_A", "12"), view("VIEW_C", "100"), view("VIEW_B", "11")));
            listRows.put("procedures", rows(row("database", "DB1", "schema", "MY_S", "procedure", "PROC_P", "arguments", "(INTEGER)", "objid", "13")));
            listRows.put("synonyms", rows(row("database", "DB1", "schema", "MY_S", "synonym_name", "SYN_S", "refdatabase", "DB1",
                "refschema", "MY_S", "refobjname", "PARENT_T", "objid", "14")));
            Map<String, String> col = row("attnum", "1", "attname", "ID", "format_type", "INTEGER", "attnotnull", "t", "coldefault", null, "description", null);
            ddlRows.put("sequence_attributes SEQ_Q", rows(row("sequence_name", "SEQ_Q", "data_type", "INTEGER", "start_with", "1",
                "increment_by", "1", "min_value", "1", "max_value", "9", "is_cycled", "f")));
            for (String t : new String[]{"CHILD_T", "PARENT_T"}) {
                ddlRows.put("table " + t, rows(row("database", "DB1", "schema", "MY_S", "tablename", t, "objtype", "TABLE", "description", null, "objid", "1")));
                ddlRows.put("columns " + t, rows(col));
            }
            ddlRows.put("columns EXT_E1", extCols());
            Map<String, String> ext = extRow();
            ext.put("schema", "MY_S"); ext.put("tablename", "EXT_E1");
            ddlRows.put("external_table EXT_E1", rows(ext));
            ddlRows.put("view VIEW_A", rows(row("schema", "MY_S", "viewname", "VIEW_A", "objtype", "VIEW", "description", null, "definition", "SELECT ID FROM MY_S.VIEW_B;")));
            ddlRows.put("view VIEW_B", rows(row("schema", "MY_S", "viewname", "VIEW_B", "objtype", "VIEW", "description", null, "definition", "SELECT ID FROM MY_S.PARENT_T;")));
            ddlRows.put("view VIEW_C", rows(row("schema", "MY_S", "viewname", "VIEW_C", "objtype", "VIEW", "description", null, "definition", "SELECT ID FROM MY_S.VIEW_A;")));
            ddlRows.put("procedure_definition PROC_P", rows(row("schema", "MY_S", "procedure", "PROC_P", "arguments", "(INTEGER)", "returns", "INTEGER",
                "varargs", "f", "executedasowner", "f", "description", null, "proceduresource", "\nBEGIN\n  RETURN 1;\nEND;\n")));
            ddlRows.put("synonym SYN_S", rows(row("schema", "MY_S", "synonym_name", "SYN_S", "refdatabase", "DB1", "refschema", "MY_S", "refobjname", "PARENT_T")));
        }
        static Map<String, String> tab(String n, String objid) {
            return row("database", "DB1", "schema", "MY_S", "tablename", n, "objtype", "TABLE", "owner", "U", "description", null, "objid", objid);
        }
        static Map<String, String> view(String n, String objid) {
            return row("database", "DB1", "schema", "MY_S", "viewname", n, "objtype", "VIEW", "owner", "U", "description", null, "objid", objid);
        }
        @SafeVarargs static List<Map<String, String>> rows(Map<String, String>... r) { return new ArrayList<>(Arrays.asList(r)); }

        @Override public List<Map<String, String>> rows(Map<String, Object> q, String sql) {
            String key = q.get("key").toString();
            if (key.equals("schemas")) { lists.add(key + ": " + sql); return schemas; }
            if (key.equals("tables")) {
                lists.add(key + ": " + sql);
                return listRows.get(sql.contains("objtype LIKE 'EXTERNAL TABLE'") ? "EXTERNAL TABLE" : "TABLE");
            }
            if (listRows.containsKey(key)) { lists.add(key + ": " + sql); return listRows.get(key); }
            for (Map.Entry<String, List<Map<String, String>>> e : ddlRows.entrySet()) {
                String[] kn = e.getKey().split(" ");
                if (kn[0].equals(key) && (sql.contains("'" + kn[1] + "'") || sql.contains("\"" + kn[1] + "\""))) {
                    if (key.equals("external_table") && refuseExternal != null) {
                        Map<String, String> r = new LinkedHashMap<>(e.getValue().get(0));
                        r.put("format", refuseExternal);
                        return rows(r);
                    }
                    return e.getValue();
                }
            }
            return new ArrayList<>();   // no keys, RANDOM distribution
        }
    }

    /** The first line of each statement, up to " IS " and without a final " AS" (the reference _heads). */
    static List<String> heads(List<String> stmts) {
        List<String> out = new ArrayList<>();
        for (String s : stmts) {
            String f = s.split("\n")[0].split(" IS ")[0];
            out.add(f.endsWith(" AS") ? f.substring(0, f.length() - 3) : f);
        }
        return out;
    }

    static final List<String> ALL_HEADS = List.of(
        "CREATE SEQUENCE \"MY_S\".\"SEQ_Q\" AS INTEGER START WITH 1 INCREMENT BY 1 MINVALUE 1 MAXVALUE 9 NO CYCLE;",
        "CREATE TABLE \"MY_S\".\"PARENT_T\"", "CREATE TABLE \"MY_S\".\"CHILD_T\"",
        "CREATE EXTERNAL TABLE \"MY_S\".\"EXT_E1\"", "COMMENT ON TABLE \"MY_S\".\"EXT_E1\"", "COMMENT ON COLUMN \"MY_S\".\"EXT_E1\".\"NAME\"",
        "CREATE OR REPLACE VIEW \"MY_S\".\"VIEW_B\"", "CREATE OR REPLACE VIEW \"MY_S\".\"VIEW_A\"", "CREATE OR REPLACE VIEW \"MY_S\".\"VIEW_C\"",
        "CREATE OR REPLACE PROCEDURE \"MY_S\".\"PROC_P\"(INTEGER)", "CREATE SYNONYM \"MY_S\".\"SYN_S\" FOR \"DB1\".\"MY_S\".\"PARENT_T\";");

    static void exportOrder() throws Exception {
        Map<String, Object> doc = CatalogQueries.shipped();
        ExportCatalog cat = new ExportCatalog();
        List<String> got = CatalogQueries.exportDdl(doc, V112, "MY_S", null, null, cat);
        check(heads(got).equals(ALL_HEADS), "the export order of the file, with tables and views in objid order: " + heads(got));
        check(got.get(0).endsWith(";") && got.size() == ALL_HEADS.size(), "each statement ends with ';'");
        // The schema check runs first, with the exact (escaped) name; every list
        // query gets the schema escaped (MY_S must not match MYXS), and no database.
        check(cat.lists.get(0).startsWith("schemas: ") && cat.lists.get(0).contains("schema LIKE 'MY\\_S'"), "the schema check comes first: " + cat.lists);
        for (String l : cat.lists) {
            check(l.contains("LIKE 'MY\\_S'"), "the schema is an escaped LIKE pattern: " + l);
            check(!l.contains("\"DB1\".."), "no database: the current database: " + l);
        }
        List<String> tables = new ArrayList<>();
        for (String l : cat.lists) if (l.startsWith("tables: ")) tables.add(l.contains("'EXTERNAL TABLE'") ? "EXTERNAL TABLE" : l.contains("objtype LIKE 'TABLE'") ? "TABLE" : "?");
        check(tables.equals(List.of("TABLE", "EXTERNAL TABLE")), "the list_values of the rows: " + tables);
        // With a database, every list query reads that database.
        cat = new ExportCatalog();
        CatalogQueries.exportDdl(doc, V112, "MY_S", "DB1", null, cat);
        for (String l : cat.lists) check(l.contains("FROM \"DB1\".."), "the database goes to every list query: " + l);
        // The objects filter: any case, in the order of the file, not of the filter.
        got = CatalogQueries.exportDdl(doc, V72, "MY_S", null, List.of("VIEW"), new ExportCatalog());
        check(heads(got).equals(ALL_HEADS.subList(6, 9)), "objects = [VIEW]: the views only: " + heads(got));
        got = CatalogQueries.exportDdl(doc, V112, "MY_S", null, List.of("synonym", "Sequence"), new ExportCatalog());
        check(heads(got).equals(List.of(ALL_HEADS.get(0), ALL_HEADS.get(10))), "objects in another order keep the file order: " + heads(got));
        // The order is data: a row change changes the export with no code change.
        Map<String, Object> copy = deepCopy(doc);
        for (Object o : exportOrder(copy)) {
            @SuppressWarnings("unchecked") Map<String, Object> r = (Map<String, Object>) o;
            if ("synonym".equals(r.get("object"))) r.put("is_active", Boolean.FALSE);
            if ("view".equals(r.get("object"))) r.put("rule_order", new java.math.BigDecimal(1));
        }
        got = CatalogQueries.exportDdl(copy, V112, "MY_S", null, null, new ExportCatalog());
        check(heads(got).get(0).equals("CREATE OR REPLACE VIEW \"MY_S\".\"VIEW_B\"") && !String.join("\n", got).contains("SYNONYM"),
            "an inactive row and a new rule_order change the export: " + heads(got));
        // A row whose version range does not hold the server version is not used.
        copy = deepCopy(doc);
        for (Object o : exportOrder(copy)) {
            @SuppressWarnings("unchecked") Map<String, Object> r = (Map<String, Object>) o;
            if ("external_table".equals(r.get("object"))) r.put("min_nps", "11");
        }
        got = CatalogQueries.exportDdl(copy, V72, "MY_S", null, null, new ExportCatalog());
        check(!String.join("\n", got).contains("EXTERNAL TABLE"), "a row with min_nps 11 is not used on NPS 7.2");
        got = CatalogQueries.exportDdl(copy, V112, "MY_S", null, null, new ExportCatalog());
        check(String.join("\n", got).contains("CREATE EXTERNAL TABLE"), "the same row is used on NPS 11.2");
        Map<String, Object> versionCopy = copy;
        refused("a filter kind with no row for the version", "0A000", "no active row for external_table on NPS 7.2",
            () -> CatalogQueries.exportDdl(versionCopy, V72, "MY_S", null, List.of("external_table"), new ExportCatalog()));
        // A schema with no object gives an empty list (the schema exists).
        ExportCatalog empty = new ExportCatalog();
        for (List<Map<String, String>> l : empty.listRows.values()) l.clear();
        check(CatalogQueries.exportDdl(doc, V112, "MY_S", null, null, empty).isEmpty(), "an existing schema with no object: an empty list");
    }

    @SuppressWarnings("unchecked")
    static List<Object> exportOrder(Map<String, Object> doc) {
        return (List<Object>) ((Map<String, Object>) ((Map<String, Object>) doc.get("ddl")).get("export")).get("order");
    }

    @SuppressWarnings("unchecked")
    static <T> T deepCopy(T o) {
        if (o instanceof Map) {
            Map<String, Object> m = new LinkedHashMap<>();
            for (Map.Entry<String, Object> e : ((Map<String, Object>) o).entrySet()) m.put(e.getKey(), deepCopy(e.getValue()));
            return (T) m;
        }
        if (o instanceof List) {
            List<Object> l = new ArrayList<>();
            for (Object x : (List<Object>) o) l.add(deepCopy(x));
            return (T) l;
        }
        return o;
    }

    static void exportRefusals() throws Exception {
        Map<String, Object> doc = CatalogQueries.shipped();
        // A refused object stops the export and names the object; nothing is returned.
        ExportCatalog cat = new ExportCatalog();
        cat.refuseExternal = "FIXED";
        refused("a refused external table", "0A000", "DDL export of external_table \"DB1\".\"MY_S\".\"EXT_E1\": ",
            () -> CatalogQueries.exportDdl(doc, V112, "MY_S", null, null, cat));
        refused("a refused external table: the reason", "0A000", "format is 'FIXED'", () -> CatalogQueries.exportDdl(doc, V112, "MY_S", null, null, cat));
        // An object that is gone between the list and its DDL is an error too.
        ExportCatalog gone = new ExportCatalog();
        gone.ddlRows.remove("view VIEW_A");
        refused("a view that is gone", "42704", "DDL export of view \"DB1\".\"MY_S\".\"VIEW_A\"", () -> CatalogQueries.exportDdl(doc, V112, "MY_S", null, null, gone));
        // The schema must exist: no row is an error, never an empty export.
        ExportCatalog noSchema = new ExportCatalog();
        noSchema.schemas.clear();
        refused("no such schema", "42704", "no schema \"MY_S\"", () -> CatalogQueries.exportDdl(doc, V112, "MY_S", null, null, noSchema));
        check(noSchema.lists.size() == 1, "after a failed schema check no list query runs: " + noSchema.lists);
        // A row of another schema (a LIKE match) does not count: the name must be equal.
        ExportCatalog other = new ExportCatalog();
        other.schemas.set(0, row("database", "DB1", "schema", "my_s", "owner", "U", "schemaid", "4"));
        refused("a schema of another case", "42704", "no schema", () -> CatalogQueries.exportDdl(doc, V112, "MY_S", null, null, other));
        refused("no schema name", "HY024", "needs a schema", () -> CatalogQueries.exportDdl(doc, V112, "", null, null, new ExportCatalog()));
        refused("a null schema name", "HY024", "needs a schema", () -> CatalogQueries.exportDdl(doc, V112, null, null, null, new ExportCatalog()));
        refused("an empty database name", "HY024", "database name is empty", () -> CatalogQueries.exportDdl(doc, V112, "MY_S", "", null, new ExportCatalog()));
        refused("an empty objects filter", "HY024", "list is empty", () -> CatalogQueries.exportDdl(doc, V112, "MY_S", null, List.of(), new ExportCatalog()));
        refused("an unknown kind", "0A000", "no active row for index", () -> CatalogQueries.exportDdl(doc, V112, "MY_S", null, List.of("view", "index"), new ExportCatalog()));
        refused("a function is not exported", "0A000", "no active row for function", () -> CatalogQueries.exportDdl(doc, V112, "MY_S", null, List.of("function"), new ExportCatalog()));
        Map<String, Object> noExport = deepCopy(doc);
        ((Map<?, ?>) noExport.get("ddl")).remove("export");
        Map<String, Object> noCheck = deepCopy(doc);
        ((Map<?, ?>) ((Map<?, ?>) noCheck.get("ddl")).get("export")).remove("schema_check");
        refused("a file with no schema_check", "XX000", "no ddl.export schema_check", () -> CatalogQueries.exportDdl(noCheck, V112, "MY_S", null, null, new ExportCatalog()));
        // The schema check is data: its match_field decides which column must equal the name.
        Map<String, Object> otherField = deepCopy(doc);
        @SuppressWarnings("unchecked") Map<String, Object> sc = (Map<String, Object>) ((Map<?, ?>) ((Map<?, ?>) otherField.get("ddl")).get("export")).get("schema_check");
        sc.put("match_field", "owner");
        refused("match_field owner: the owner U is not MY_S", "42704", "no schema", () -> CatalogQueries.exportDdl(otherField, V112, "MY_S", null, null, new ExportCatalog()));
        refused("a file with no ddl.export", "XX000", "no ddl.export", () -> CatalogQueries.exportDdl(noExport, V112, "MY_S", null, null, new ExportCatalog()));
        check(CatalogQueries.escapeLike(doc, "A_B%C\\D").equals("A\\_B\\%C\\\\D"), "escapeLike puts the escape before '_', '%' and the escape");
    }

    // ---- section 3: the named lists through a connection ----------------------------------------

    interface ListCall { ResultSet run(SmartWireCatalog c) throws SQLException; }

    /** One list call on a scripted wire: the version query, then one row with the columns of the file. */
    static String listCall(String key, ListCall call, String what) throws Exception { return listCall(key, call, what, true); }

    /** folds: the call has a plain name, so it reads the identifier case first (CATALOG-AND-LOAD.md 5.1). */
    static String listCall(String key, ListCall call, String what, boolean folds) throws Exception {
        @SuppressWarnings("unchecked")
        List<Object> cols = (List<Object>) CatalogQueries.query(CatalogQueries.shipped(), key, V112).get("columns");
        String[] names = new String[cols.size()];
        int[] oids = new int[cols.size()];
        String[] vals = new String[cols.size()];
        for (int i = 0; i < names.length; i++) {
            names[i] = cols.get(i).toString().toUpperCase(java.util.Locale.ROOT);   // NPS gives upper-case names
            oids[i] = names[i].equals("OBJID") ? Wire.OID_INT8 : Wire.OID_VARCHAR;
            vals[i] = names[i].equals("OBJID") ? "300001" : "v" + i;
        }
        FakeWire f = new FakeWire();
        f.P().T("VERSION").D("Release 11.2.1.10 [Build 300]").C("SELECT").Z();
        if (folds) f.P().T("IDENTIFIER_CASE").D("UPPERCASE").C("SELECT").Z();
        f.P().T(names, oids).D(vals).C("SELECT").Z();
        SmartWireConnection c = f.connection();
        try (ResultSet rs = call.run(c.unwrap(SmartWireCatalog.class))) {
            check(rs.getMetaData().getColumnCount() == names.length, key + ": the columns of the file");
            check(rs.getMetaData().getColumnLabel(1).equals(cols.get(0).toString()), key + ": the column names are the lower-case names of the file: "
                + rs.getMetaData().getColumnLabel(1));
            check(rs.next() && "v0".equals(rs.getString(1)), key + ": the row");
            if (Arrays.asList(names).contains("OBJID"))
                check(Long.valueOf(300001L).equals(rs.getObject("objid")), key + ": objid keeps the type of the server (BIGINT)");
            check(!rs.next(), key + ": one row");
        }
        check(!c.inTransaction(), key + ": a catalog list opens no transaction");
        String sql = f.queries().get(folds ? 2 : 1);
        check(sql.contains(what), key + ": the SQL has '" + what + "': " + sql);
        return sql;
    }

    static void namedLists() throws Exception {
        String s;
        s = listCall("table_sizes", c -> c.getTableSizes(null, "S%", "T_1", false), "FROM _v_table_storage_stat");
        check(s.contains("schema LIKE 'S%'") && s.contains("tablename LIKE 'T_1'") && s.contains("objid >  200000"), "table_sizes: the patterns and the default min_objid: " + s);
        s = listCall("table_sizes", c -> c.getTableSizes("DB1", null, null, true), "FROM \"DB1\".._v_table_storage_stat");
        check(s.contains("schema LIKE '%'") && s.contains("objid >  0"), "table_sizes: null patterns match every name; includeSystem gives min_objid 0: " + s);
        s = listCall("sessions", c -> c.getSessions("AD%", null), "_v_session");
        check(s.contains("LIKE 'AD%'"), "sessions: the user pattern: " + s);
        listCall("running_queries", SmartWireCatalog::getRunningQueries, "_v_qrystat", false);
        s = listCall("query_history", c -> c.getQueryHistory(null, "SW%"), "_v_qryhist");
        check(s.contains("LIKE 'SW%'") && s.contains("ORDER BY qh_tsubmit DESC"), "query_history: the database pattern, newest first: " + s);
        s = listCall("users", c -> c.getUsers("it's"), "_v_user");
        check(s.contains("username LIKE 'IT''S'"), "users: a plain pattern folds (5.1), and a quote in it is doubled: " + s);
        s = listCall("groups", c -> c.getGroups("PUB%"), "_v_group");
        check(s.contains("LIKE 'PUB%'"), "groups: the pattern: " + s);
        s = listCall("group_members", c -> c.getGroupMembers("G%", "U%"), "_v_groupusers");
        check(s.contains("LIKE 'G%'") && s.contains("LIKE 'U%'"), "group_members: both patterns: " + s);
        s = listCall("functions", c -> c.getFunctions(null, null, "F%", false), "_v_function");
        check(s.contains("LIKE 'F%'") && s.contains("objid >  200000"), "functions: the pattern, user functions only: " + s);
        s = listCall("aggregates", c -> c.getAggregates(null, null, null, true), "_v_aggregate", false);
        check(s.contains("objid >  0"), "aggregates: includeSystem: " + s);
        s = listCall("objects", c -> c.getObjects(null, "S", "O%", "EXTERNAL TABLE", false), "_v_objects");
        check(s.contains("LIKE 'O%'") && s.contains("LIKE 'EXTERNAL TABLE'"), "objects: the object and objtype patterns: " + s);
        s = listCall("plain_views", c -> c.getPlainViews(null, "ADMIN", "V%"), "_v_view");
        check(s.contains("LIKE 'V%'") && s.contains("'VIEW'"), "plain_views: the pattern, and plain views only: " + s);
        s = listCall("external_table", c -> c.getExternalTable(null, "ADMIN", "E1"), "_v_external");
        check(s.contains("'ADMIN'") && s.contains("'E1'"), "external_table: the exact names: " + s);
        // The generic entry point: a key of the file and its named parameters.
        s = listCall("users", c -> c.catalogQuery("users", params("user_pattern", "X%")), "_v_user", false);
        check(s.contains("LIKE 'X%'"), "catalogQuery: the named parameter: " + s);
    }

    static void listErrors() throws Exception {
        String[] ucols = {"USERNAME", "OWNER", "CREATEDATE", "VALIDUNTIL", "ROWLIMIT", "ACCT_LOCKED", "SESSIONTIMEOUT", "QUERYTIMEOUT",
            "DEF_PRIORITY", "MAX_PRIORITY", "USERESOURCEGRPNAME", "USEAUTH", "OBJID"};
        {   // An empty list is a valid answer ('empty'), not an error.
            FakeWire f = new FakeWire();
            f.P().T("VERSION").D("Release 7.2.1.11-P2 [Build 7]").C("SELECT").Z();
            f.P().T("IDENTIFIER_CASE").D("UPPERCASE").C("SELECT").Z();
            f.P().T(ucols).C("SELECT").Z();
            try (ResultSet rs = f.connection().getUsers("NOBODY")) { check(!rs.next(), "users: no row is an empty result set"); }
        }
        {   // No external table: 42704 (empty_means not_found), never an empty set.
            FakeWire f = new FakeWire();
            f.P().T("VERSION").D("Release 11.2.1.10 [Build 300]").C("SELECT").Z();
            String[] ecols = new String[44];
            for (int i = 0; i < ecols.length; i++) ecols[i] = "C" + i;
            @SuppressWarnings("unchecked") List<Object> fc = (List<Object>) CatalogQueries.query(CatalogQueries.shipped(), "external_table", V112).get("columns");
            for (int i = 0; i < ecols.length; i++) ecols[i] = fc.get(i).toString().toUpperCase(java.util.Locale.ROOT);
            f.P().T("IDENTIFIER_CASE").D("UPPERCASE").C("SELECT").Z();
            f.P().T(ecols).C("SELECT").Z();
            SmartWireCatalog c = f.connection();
            refused("no such external table", "42704", "no such object", () -> c.getExternalTable(null, "ADMIN", "NONE"));
        }
        {   // The server gives other column names: an error, never a value under a wrong name.
            FakeWire f = new FakeWire();
            f.P().T("VERSION").D("Release 11.2.1.10 [Build 300]").C("SELECT").Z();
            String[] wrong = ucols.clone();
            wrong[1] = "CREATOR";
            f.P().T(wrong).D("A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L", "1").C("SELECT").Z();
            SmartWireCatalog c = f.connection();
            refused("another column name", "XX000", "the server gave the columns", () -> c.getUsers(null));
        }
        {   // A refused read reaches the caller.
            FakeWire f = new FakeWire();
            f.P().T("VERSION").D("Release 11.2.1.10 [Build 300]").C("SELECT").Z();
            f.E("Permission denied on \"_V_QRYHIST\".").Z();
            SmartWireCatalog c = f.connection();
            refused("a refused catalog read", "42501", "Permission denied", () -> c.getQueryHistory(null, null));
        }
        {
            FakeWire f = new FakeWire();
            f.P().T("VERSION").D("Release 11.2.1.10 [Build 300]").C("SELECT").Z();
            f.P().T("IDENTIFIER_CASE").D("UPPERCASE").C("SELECT").Z();   // read by the plain name "ADMIN" below
            SmartWireCatalog c = f.connection();
            refused("an unknown key", "0A000", "no active row", () -> c.catalogQuery("no_such_key", null));
            refused("an unknown parameter", "HY024", "has no parameter 'nope'", () -> c.catalogQuery("users", params("nope", "x")));
            refused("an empty key", "HY024", "key is empty", () -> c.catalogQuery(" ", null));
            refused("an external table with no name", "HY024", "needs the parameter 'relation'", () -> c.getExternalTable(null, "ADMIN", null));
        }
        {   // exportDdl through the connection: the schema check reads the server first.
            FakeWire f = new FakeWire();
            f.P().T("VERSION").D("Release 11.2.1.10 [Build 300]").C("SELECT").Z();
            f.P().T("IDENTIFIER_CASE").D("UPPERCASE").C("SELECT").Z();
            f.P().T("DATABASE", "SCHEMA", "OWNER", "SCHEMAID").C("SELECT").Z();
            SmartWireConnection c = f.connection();
            refused("exportDdl of a schema that does not exist", "42704", "no schema \"NOPE\"", () -> c.exportDdl("NOPE", null, null));
            check(f.queries().get(2).contains("FROM _v_schema") && f.queries().get(2).contains("schemaid >  0"), "the schema check: " + f.queries().get(2));
            check(!c.inTransaction(), "exportDdl opens no transaction");
        }
    }

    /** A pooled handle gives the new methods too, and they run on the physical connection. */
    static void throughThePool() throws Exception {
        String[] gcols = {"GROUPNAME", "USERNAME"};
        FakeWire f = new FakeWire();
        f.P().T("VERSION").D("Release 11.2.1.10 [Build 300]").C("SELECT").Z();
        f.P().T(gcols, new int[]{Wire.OID_VARCHAR, Wire.OID_VARCHAR}).D("PUBLIC", "U1").C("SELECT").Z();
        SmartWirePooledConnection pc = new SmartWirePooledConnection(f.connection());
        java.sql.Connection h = pc.getConnection();
        SmartWireCatalog cat = h.unwrap(SmartWireCatalog.class);
        try (ResultSet rs = cat.getGroupMembers(null, null)) {
            check(rs.next() && "U1".equals(rs.getString("username")), "getGroupMembers through the pooled handle");
        }
        h.close();
        refused("a closed handle", "08003", "handle is closed", () -> cat.getUsers(null));
    }
}
