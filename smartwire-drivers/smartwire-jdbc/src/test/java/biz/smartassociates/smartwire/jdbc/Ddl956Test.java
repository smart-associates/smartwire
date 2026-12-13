package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.sql.SQLException;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Offline checks for #956 part 4: the reader of the shipped
 * catalog-queries.json and the DDL reconstruction
 * (SmartWireCatalog.getDdl). The expected DDL texts and the expected SQL
 * are the output of the reference reader packaging/catalog_queries.py for
 * the same recorded catalog rows, so the Java reader follows it exactly.
 * The live proof is Ddl956E2E.
 */
public class Ddl956Test {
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
    @SafeVarargs static List<Map<String, String>> list(Map<String, String>... rows) { return new ArrayList<>(Arrays.asList(rows)); }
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
        shippedFile();
        referenceDdl();
        build();
        refusals();
        throughTheConnection();
        System.out.println("[OK] Ddl956Test: " + checks + " checks passed");
    }

    static void shippedFile() throws Exception {
        Map<String, Object> doc = CatalogQueries.shipped();
        check(CatalogQueries.ddlKinds(doc, V112).equals(List.of("table", "view", "procedure", "synonym", "sequence", "external_table")),
            "the DDL kinds of the shipped file: " + CatalogQueries.ddlKinds(doc, V112));
        check(CatalogQueries.ddlKinds(doc, V72).contains("table"), "NPS 7.2 has the table rule");
        check(Arrays.equals(CatalogQueries.parseVersion("Release 7.2.1.11-P2 [Build 7]"), new int[]{7, 2, 1, 11}), "the version of NPS 7.2");
        check(Arrays.equals(CatalogQueries.parseVersion("Release 11.2.1.10 [Build 300]"), V112), "the version of NPS 11.2");
        refused("a text with no version", "XX000", "no NPS version", () -> CatalogQueries.parseVersion("no digits"));
        // A row is data: a version outside every range has no row, and that is an error.
        refused("a version below every range", "0A000", "no active row", () -> CatalogQueries.query(doc, "tables", new int[]{6, 0}));
        refused("an unknown query key", "0A000", "no active row", () -> CatalogQueries.query(doc, "no_such_key", V112));
        // The rule is data: a row that is switched off is not chosen (first active row in rule_order).
        Map<String, Object> copy = new LinkedHashMap<>(doc);
        List<Object> queries = new ArrayList<>();
        Map<String, Object> off = new LinkedHashMap<>(CatalogQueries.query(doc, "nps_version", V112));
        off.put("is_active", Boolean.FALSE);
        Map<String, Object> added = new LinkedHashMap<>(off);
        added.put("is_active", Boolean.TRUE); added.put("rule_order", new java.math.BigDecimal(20)); added.put("sql", "SELECT 'added row'");
        queries.add(off); queries.add(added);
        copy.put("queries", queries);
        check("SELECT 'added row'".equals(CatalogQueries.query(copy, "nps_version", V112).get("sql")), "an added active row replaces a row that is switched off");
    }

    static void referenceDdl() throws Exception {
        Map<String, Object> doc = CatalogQueries.shipped();
        {
            Map<String, List<Map<String, String>>> data = new LinkedHashMap<>();
            data.put("table", list(row("database", "DB", "schema", "S", "tablename", "I956_T", "objtype", "TABLE", "owner", "ADMIN", "description", "it's a table", "objid", "300001")));
            data.put("columns", list(row("database", "DB", "schema", "S", "relation", "I956_T", "relation_type", "TABLE", "attnum", "1", "attname", "ID", "format_type", "INTEGER", "attnotnull", "t", "coldefault", null, "description", null, "atttypid", "23", "attcolleng", "4"), row("database", "DB", "schema", "S", "relation", "I956_T", "relation_type", "TABLE", "attnum", "2", "attname", "Mixed \"Name\"", "format_type", "CHARACTER VARYING(20)", "attnotnull", "f", "coldefault", "'x'", "description", "the 'name'", "atttypid", "1043", "attcolleng", "20"), row("database", "DB", "schema", "S", "relation", "I956_T", "relation_type", "TABLE", "attnum", "3", "attname", "N", "format_type", "NUMERIC(10,2)", "attnotnull", "f", "coldefault", "0", "description", "", "atttypid", "1700", "attcolleng", "8")));
            data.put("primary_key", list(row("database", "DB", "schema", "S", "relation", "I956_T", "constraintname", "T_PK", "conseq", "1", "attname", "ID", "deferrable", "NOT DEFERRABLE", "deferred", "INITIALLY IMMEDIATE")));
            data.put("unique_keys", list(row("database", "DB", "schema", "S", "relation", "I956_T", "constraintname", "T_U1", "conseq", "1", "attname", "ID", "deferrable", "NOT DEFERRABLE", "deferred", "INITIALLY IMMEDIATE"), row("database", "DB", "schema", "S", "relation", "I956_T", "constraintname", "T_U1", "conseq", "2", "attname", "N", "deferrable", "NOT DEFERRABLE", "deferred", "INITIALLY IMMEDIATE"), row("database", "DB", "schema", "S", "relation", "I956_T", "constraintname", "T_U2", "conseq", "1", "attname", "N", "deferrable", "NOT DEFERRABLE", "deferred", "INITIALLY IMMEDIATE")));
            data.put("foreign_keys", list(row("database", "DB", "schema", "S", "relation", "I956_T", "constraintname", "T_FK", "conseq", "1", "attname", "ID", "deferrable", "NOT DEFERRABLE", "deferred", "INITIALLY IMMEDIATE", "pkdatabase", "DB", "pkschema", "S", "pkrelation", "I956_P", "pkattname", "PID", "pkconseq", "1", "updt_type", "NO ACTION", "del_type", "CASCADE", "match_type", "UNSPECIFIED", "refconstrname", "P_PK"), row("database", "DB", "schema", "S", "relation", "I956_T", "constraintname", "T_FK", "conseq", "2", "attname", "N", "deferrable", "NOT DEFERRABLE", "deferred", "INITIALLY IMMEDIATE", "pkdatabase", "DB", "pkschema", "S", "pkrelation", "I956_P", "pkattname", "PN", "pkconseq", "2", "updt_type", "NO ACTION", "del_type", "CASCADE", "match_type", "UNSPECIFIED", "refconstrname", "P_PK")));
            data.put("distribution_columns", list(row("database", "DB", "schema", "S", "tablename", "I956_T", "distseqno", "1", "attname", "ID")));
            data.put("organize_columns", list(row("database", "DB", "schema", "S", "tablename", "I956_T", "orgseqno", "1", "attname", "N"), row("database", "DB", "schema", "S", "tablename", "I956_T", "orgseqno", "2", "attname", "ID")));
            List<String> got = CatalogQueries.renderDdl(doc, "table", V112, params("schema", "S", "relation", "I956_T"), (q, sql) -> data.get(q.get("key").toString()));
            check(got.equals(List.of("CREATE TABLE \"S\".\"I956_T\"\n(\n    \"ID\" INTEGER NOT NULL,\n    \"Mixed \"\"Name\"\"\" CHARACTER VARYING(20) DEFAULT 'x',\n    \"N\" NUMERIC(10,2) DEFAULT 0,\n    CONSTRAINT \"T_PK\" PRIMARY KEY (\"ID\"),\n    CONSTRAINT \"T_U1\" UNIQUE (\"ID\", \"N\"),\n    CONSTRAINT \"T_U2\" UNIQUE (\"N\"),\n    CONSTRAINT \"T_FK\" FOREIGN KEY (\"ID\", \"N\") REFERENCES \"S\".\"I956_P\" (\"PID\", \"PN\") ON UPDATE NO ACTION ON DELETE CASCADE\n)\nDISTRIBUTE ON (\"ID\")\nORGANIZE ON (\"N\", \"ID\");",
                "COMMENT ON TABLE \"S\".\"I956_T\" IS 'it''s a table';",
                "COMMENT ON COLUMN \"S\".\"I956_T\".\"Mixed \"\"Name\"\"\" IS 'the ''name''';")), "reference DDL of case table: " + got);
        }
        {
            Map<String, List<Map<String, String>>> data = new LinkedHashMap<>();
            data.put("table", list(row("database", "DB", "schema", "S", "tablename", "I956_R", "objtype", "TABLE", "owner", "ADMIN", "description", null, "objid", "300001")));
            data.put("columns", list(row("database", "DB", "schema", "S", "relation", "I956_T", "relation_type", "TABLE", "attnum", "1", "attname", "ID", "format_type", "INTEGER", "attnotnull", "t", "coldefault", null, "description", null, "atttypid", "23", "attcolleng", "4")));
            data.put("primary_key", list());
            data.put("unique_keys", list());
            data.put("foreign_keys", list());
            data.put("distribution_columns", list());
            data.put("organize_columns", list());
            List<String> got = CatalogQueries.renderDdl(doc, "table", V112, params("schema", "S", "relation", "I956_R"), (q, sql) -> data.get(q.get("key").toString()));
            check(got.equals(List.of("CREATE TABLE \"S\".\"I956_R\"\n(\n    \"ID\" INTEGER NOT NULL\n)\nDISTRIBUTE ON RANDOM;")), "reference DDL of case table_random: " + got);
        }
        {
            Map<String, List<Map<String, String>>> data = new LinkedHashMap<>();
            data.put("view", list(row("database", "DB", "schema", "S", "viewname", "I956_V", "owner", "ADMIN", "description", "a view", "definition", "SELECT ID FROM S.I956_T;", "objtype", "VIEW")));
            List<String> got = CatalogQueries.renderDdl(doc, "view", V112, params("schema", "S", "view", "I956_V"), (q, sql) -> data.get(q.get("key").toString()));
            check(got.equals(List.of("CREATE OR REPLACE VIEW \"S\".\"I956_V\" AS\nSELECT ID FROM S.I956_T;",
                "COMMENT ON VIEW \"S\".\"I956_V\" IS 'a view';")), "reference DDL of case view: " + got);
        }
        {
            Map<String, List<Map<String, String>>> data = new LinkedHashMap<>();
            data.put("procedure_definition", list(row("database", "DB", "schema", "S", "procedure", "I956_P", "proceduresignature", "I956_P(INTEGER)", "arguments", "(INTEGER)", "returns", "INTEGER", "varargs", "f", "executedasowner", "t", "owner", "ADMIN", "description", null, "proceduresource", "\nBEGIN\n  RETURN $1;\nEND;\n")));
            List<String> got = CatalogQueries.renderDdl(doc, "procedure", V112, params("schema", "S", "procedure", "I956_P", "arguments", "(INTEGER)"), (q, sql) -> data.get(q.get("key").toString()));
            check(got.equals(List.of("CREATE OR REPLACE PROCEDURE \"S\".\"I956_P\"(INTEGER)\nRETURNS INTEGER\nEXECUTE AS OWNER\nLANGUAGE NZPLSQL AS\nBEGIN_PROC\nBEGIN\n  RETURN $1;\nEND;\nEND_PROC;")), "reference DDL of case procedure: " + got);
        }
        {
            Map<String, List<Map<String, String>>> data = new LinkedHashMap<>();
            data.put("synonym", list(row("database", "DB", "schema", "S", "synonym_name", "I956_S", "refdatabase", "DB", "refschema", "S", "refobjname", "I956_T", "owner", "ADMIN", "description", null)));
            List<String> got = CatalogQueries.renderDdl(doc, "synonym", V112, params("schema", "S", "synonym", "I956_S"), (q, sql) -> data.get(q.get("key").toString()));
            check(got.equals(List.of("CREATE SYNONYM \"S\".\"I956_S\" FOR \"DB\".\"S\".\"I956_T\";")), "reference DDL of case synonym: " + got);
        }
        {
            Map<String, List<Map<String, String>>> data = new LinkedHashMap<>();
            data.put("sequence_attributes", list(row("sequence_name", "I956_Q", "data_type", "BIGINT", "datatype", "20", "last_value", "5", "increment_by", "2", "min_value", "1", "max_value", "100", "is_cycled", "f", "is_called", "t", "cache_value", "1", "start_with", "7")));
            List<String> got = CatalogQueries.renderDdl(doc, "sequence", V112, params("database", "DB", "schema", "S", "sequence", "I956_Q"), (q, sql) -> data.get(q.get("key").toString()));
            check(got.equals(List.of("CREATE SEQUENCE \"S\".\"I956_Q\" AS BIGINT START WITH 7 INCREMENT BY 2 MINVALUE 1 MAXVALUE 100 NO CYCLE;")), "reference DDL of case sequence: " + got);
        }
    }

    static void build() throws Exception {
        Map<String, Object> doc = CatalogQueries.shipped();
        // The reference gives placeholders and values; this reader puts each value in as a literal.
        String sql = CatalogQueries.build(CatalogQueries.query(doc, "tables", V112), params("database", "My\"DB", "schema_pattern", "S'%", "table_pattern", null));
        check(sql.equals("SELECT database, schema, tablename, objtype, owner, description, objid FROM \"My\"\"DB\".._v_table"
            + " WHERE schema LIKE 'S''%' AND tablename LIKE '%' AND objtype LIKE '%' AND objid >  200000 ORDER BY database, schema, tablename"),
            "tables: a quoted database, a doubled quote in a value, the defaults: " + sql);
        String seq = CatalogQueries.build(CatalogQueries.query(doc, "sequence_attributes", V112), params("database", "DB", "schema", "S", "sequence", "Q\"x"));
        check(seq.endsWith("FROM \"DB\".\"S\".\"Q\"\"x\"") && seq.contains("WHEN 20 THEN 'BIGINT'"), "sequence_attributes: identifiers quoted, literals of the SQL kept: " + seq);
        // A value that looks like a placeholder or a parameter stays text.
        String tricky = CatalogQueries.build(CatalogQueries.query(doc, "table", V112), params("schema", "{FROM} :relation", "relation", "x' OR '1'='1"));
        check(tricky.contains("schema = '{FROM} :relation'") && tricky.contains("tablename = 'x'' OR ''1''=''1'"), "a value is never scanned again: " + tricky);
        refused("a NUL in a value", "22021", "NUL", () -> CatalogQueries.build(CatalogQueries.query(doc, "table", V112), params("schema", "S\0", "relation", "T")));
        refused("a missing required parameter", "HY024", "needs the parameter 'relation'", () -> CatalogQueries.build(CatalogQueries.query(doc, "table", V112), params("schema", "S")));
        refused("an unknown parameter", "HY024", "has no parameter 'nope'", () -> CatalogQueries.build(CatalogQueries.query(doc, "table", V112), params("schema", "S", "relation", "T", "nope", "x")));
        refused("an empty database", "HY024", "is empty", () -> CatalogQueries.build(CatalogQueries.query(doc, "table", V112), params("database", "", "schema", "S", "relation", "T")));
        Map<String, Object> p = new LinkedHashMap<>();
        p.put("schema", "S"); p.put("relation", "T"); p.put("min_objid", "1; DROP TABLE X");
        refused("an int parameter that is not a number", "HY024", "not a whole number", () -> CatalogQueries.build(CatalogQueries.query(doc, "table", V112), p));
    }

    static void refusals() throws Exception {
        Map<String, Object> doc = CatalogQueries.shipped();
        Map<String, String> ext = row("database", "DB", "schema", "S", "tablename", "E", "objtype", "EXTERNAL TABLE", "owner", "A", "description", null, "objid", "300002");
        refused("an external table", "0A000", "only a permanent table", () -> CatalogQueries.renderDdl(doc, "table", V112, params("schema", "S", "relation", "E"),
            (q, sql) -> q.get("key").equals("table") ? list(ext) : q.get("key").equals("columns") ? list(row("attname", "A")) : list()));
        refused("no such table", "42704", "found no row", () -> CatalogQueries.renderDdl(doc, "table", V112, params("schema", "S", "relation", "NOPE"), (q, sql) -> list()));
        refused("two object rows", "42704", "2 object rows", () -> CatalogQueries.renderDdl(doc, "view", V112, params("schema", "S", "view", "V"),
            (q, sql) -> list(row("viewname", "V", "schema", "S", "description", null, "definition", "SELECT 1;", "objtype", "VIEW"), row("viewname", "V", "schema", "S", "description", null, "definition", "SELECT 2;", "objtype", "VIEW"))));
        // _v_view also lists a materialized, system and management view for an ADMIN user: no CREATE VIEW for them.
        for (String kind : new String[] {"MATERIALIZED VIEW", "SYSTEM VIEW", "MANAGEMENT VIEW"}) {
            refused("a " + kind, "0A000", "not rendered as CREATE VIEW", () -> CatalogQueries.renderDdl(doc, "view", V112, params("schema", "S", "view", "V"),
                (q, sql) -> list(row("viewname", "V", "schema", "S", "description", null, "definition", "SELECT 1;", "objtype", kind))));
        }
        refused("a fetch that gives nothing", "XX000", "gave no result", () -> CatalogQueries.renderDdl(doc, "view", V112, params("schema", "S", "view", "V"), (q, sql) -> null));
        // A failed catalog read reaches the caller; it never becomes empty DDL.
        refused("a failed catalog read", "42501", "Permission denied", () -> CatalogQueries.renderDdl(doc, "view", V112, params("schema", "S", "view", "V"),
            (q, sql) -> { throw new SQLException("Permission denied", "42501"); }));
        refused("a sequence with an unknown type", "0A000", "DATATYPE OID", () -> CatalogQueries.renderDdl(doc, "sequence", V112, params("database", "DB", "schema", "S", "sequence", "Q"),
            (q, sql) -> list(row("sequence_name", "Q", "data_type", null, "datatype", "99", "last_value", "1", "increment_by", "1", "min_value", "1",
                "max_value", "9", "is_cycled", "f", "is_called", "f", "cache_value", "1", "start_with", "1"))));
        // DEFAULT 0 is set although '0' is not true (if_set, not if).
        check(CatalogQueries.isSet("0") && !CatalogQueries.isTrue("0") && !CatalogQueries.isTrue("f") && CatalogQueries.isTrue("t") && !CatalogQueries.isSet(""), "isSet and isTrue");
    }

    /** getDdl through a connection on a scripted wire: the version query, then the queries of the object. */
    static void throughTheConnection() throws Exception {
        String[] vcols = {"DATABASE", "SCHEMA", "VIEWNAME", "OWNER", "DESCRIPTION", "DEFINITION", "OBJTYPE"};
        {
            FakeWire f = new FakeWire();
            f.P().T("VERSION").D("Release 11.2.1.10 [Build 300]").C("SELECT").Z();
            f.P().T("IDENTIFIER_CASE").D("UPPERCASE").C("SELECT").Z();   // 5.1: a plain name reads the identifier case once
            f.P().T(vcols).D("DB", "S", "I956_V", "ADMIN", "it's", "SELECT 1;", "VIEW").C("SELECT").Z();
            f.P().T(vcols).D("DB", "S", "I956_V", "ADMIN", "it's", "SELECT 1;", "VIEW").C("SELECT").Z();
            SmartWireConnection c = f.connection();
            SmartWireCatalog cat = c.unwrap(SmartWireCatalog.class);
            String ddl = cat.getDdl("VIEW", "S", "I956_V");
            check(ddl.equals("CREATE OR REPLACE VIEW \"S\".\"I956_V\" AS\nSELECT 1;\nCOMMENT ON VIEW \"S\".\"I956_V\" IS 'it''s';"), "getDdl of a view: " + ddl);
            check(cat.getDdlStatements("view", null, "S", "I956_V", null).size() == 2, "getDdlStatements: two statements");
            check(!c.inTransaction(), "getDdl opens no transaction");
            String sent = String.join("\n", f.queries());
            check(sent.contains("SELECT version() AS version") && sent.contains("FROM _v_view WHERE schema = 'S' AND viewname = 'I956_V'"),
                "the SQL is the SQL of the shipped file with the values as literals: " + sent);
            check(sent.indexOf("version()") == sent.lastIndexOf("version()"), "the version is read once per connection");
            refused("an unknown kind", "HY024", "no DDL rule", () -> cat.getDdl("index", "S", "X"));
            refused("arguments for a view", "HY024", "takes no arguments", () -> cat.getDdlStatements("view", null, "S", "V", "(INTEGER)"));
            refused("a procedure with no arguments", "HY024", "needs the parameter 'arguments'", () -> cat.getDdl("procedure", "S", "P"));
        }
        {   // The server refuses the catalog read: the error reaches the caller.
            FakeWire f = new FakeWire();
            f.P().T("VERSION").D("Release 7.2.1.11-P2 [Build 7]").C("SELECT").Z();
            f.P().T("IDENTIFIER_CASE").D("UPPERCASE").C("SELECT").Z();   // 5.1: a plain name reads the identifier case once
            f.E("Permission denied on \"_V_VIEW\".").Z();
            SmartWireCatalog cat = f.connection();
            refused("a refused catalog read", "42501", "Permission denied", () -> cat.getDdl("view", "S", "V"));
        }
        {   // A view that gives another column count than the file: an error, never a value under a wrong name.
            FakeWire f = new FakeWire();
            f.P().T("VERSION").D("Release 11.2.1.10 [Build 300]").C("SELECT").Z();
            f.P().T("IDENTIFIER_CASE").D("UPPERCASE").C("SELECT").Z();   // 5.1: a plain name reads the identifier case once
            f.P().T(new String[]{"A", "B"}).D("x", "y").C("SELECT").Z();
            SmartWireCatalog cat = f.connection();
            refused("a wrong column count", "XX000", "columns, not the", () -> cat.getDdl("view", "S", "V"));
        }
        {   // No row: no such object (42704).
            FakeWire f = new FakeWire();
            f.P().T("VERSION").D("Release 11.2.1.10 [Build 300]").C("SELECT").Z();
            f.P().T("IDENTIFIER_CASE").D("UPPERCASE").C("SELECT").Z();   // 5.1: a plain name reads the identifier case once
            f.P().T(vcols).C("SELECT").Z();
            SmartWireCatalog cat = f.connection();
            refused("no such view", "42704", "no such object", () -> cat.getDdl("view", "S", "NOPE"));
        }
        {   // A pooled handle gives the interface too, and never the physical connection.
            FakeWire f = new FakeWire();
            f.P().T("VERSION").D("Release 11.2.1.10 [Build 300]").C("SELECT").Z();
            f.P().T("IDENTIFIER_CASE").D("UPPERCASE").C("SELECT").Z();   // 5.1: a plain name reads the identifier case once
            f.P().T(vcols).D("DB", "S", "V", "ADMIN", null, "SELECT 1;", "VIEW").C("SELECT").Z();
            SmartWirePooledConnection pc = new SmartWirePooledConnection(f.connection());
            java.sql.Connection h = pc.getConnection();
            check(h.isWrapperFor(SmartWireCatalog.class), "the pooled handle is a wrapper for SmartWireCatalog");
            SmartWireCatalog cat = h.unwrap(SmartWireCatalog.class);
            check(cat == h && !(cat instanceof SmartWireConnection), "unwrap gives the handle, not the physical connection");
            check(cat.getDdl("view", "S", "V").startsWith("CREATE OR REPLACE VIEW \"S\".\"V\""), "getDdl through the pooled handle");
        }
    }
}
