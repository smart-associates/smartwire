package biz.smartassociates.smartwire.jdbc;

import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Properties;

/**
 * Live proof of CATALOG-AND-LOAD.md sections 3 to 5 through this driver.
 *
 * <ol>
 *   <li>Make the test objects ICX_JDBC_* in the current schema.</li>
 *   <li>Call each catalog list of SmartWireCatalog once and check the rows
 *       against the test objects and the login user.</li>
 *   <li>getDdl of two external tables with many options: drop each, run the
 *       DDL, and compare the external_table row and the columns before and
 *       after. The guards refuse a fixed-length and a compressed table.</li>
 *   <li>The DDL export of the test objects (the export algorithm of the
 *       driver, with list rows kept to the ICX_JDBC_* names, because the
 *       shared schema holds the objects of other tests): drop them, run the
 *       statements, export again; the two exports must be equal. Then the
 *       public exportDdl: a filtered kind list, a missing schema (42704),
 *       an empty kind list, and the full export of the schema as information.</li>
 *   <li>Drop every ICX_JDBC_* object.</li>
 * </ol>
 *
 * Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_DB,
 * SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD. Exit 0: pass on every host;
 * 1: a check failed; 2: a variable is missing. The output names no host:
 * host 1, host 2. Only short catalog statements run (NPS 7.2 restarts when
 * a client closes its socket under a running query); none is cancelled.
 */
public class CatalogExtE2E {
    static int failed, passed;
    static final String PREFIX = "ICX_JDBC_";

    static void check(String label, String what, boolean ok, String detail) {
        System.out.printf("%s %s %-58s %s%n", ok ? "ok  " : "FAIL", label, what, detail == null ? "" : detail);
        if (ok) passed++; else failed++;
    }

    static final Map<String, String> EXT = new LinkedHashMap<>();
    static {
        EXT.put("ICX_JDBC_EXT1", "CREATE EXTERNAL TABLE ICX_JDBC_EXT1 (ID INTEGER NOT NULL, NAME VARCHAR(20), NOTE NVARCHAR(10),"
            + " D DATE, T TIMESTAMP, B BOOLEAN, N NUMERIC(10,2)) USING (DATAOBJECT ('/tmp/icx_jdbc_ext1.dat')"
            + " DELIMITER ';' ESCAPECHAR '\\' NULLVALUE 'N/A' QUOTEDVALUE 'DOUBLE' REQUIREQUOTES TRUE"
            + " MAXERRORS 7 MAXROWS 1000 SKIPROWS 1 FILLRECORD TRUE TRUNCSTRING TRUE CRINSTRING TRUE"
            + " CTRLCHARS TRUE LFINSTRING TRUE IGNOREZERO TRUE DATESTYLE 'DMY' DATEDELIM '/'"
            + " TIMESTYLE '12HOUR' TIMEDELIM '.' BOOLSTYLE 'Y_N' Y2BASE 1950 LOGDIR '/tmp'"
            + " REMOTESOURCE 'ODBC' SOCKETBUFSIZE 65536 INCLUDEZEROSECONDS TRUE TIMEEXTRAZEROS TRUE"
            + " DECIMALDELIM ',' DATETIMEDELIM 'T' MERIDIANDELIM '_' DISABLENFC TRUE INCLUDEHEADER TRUE)");
        EXT.put("ICX_JDBC_EXT2", "CREATE EXTERNAL TABLE ICX_JDBC_EXT2 (X INTEGER, NOTE NVARCHAR(10), T TIMESTAMP) USING"
            + " (DATAOBJECT ('/tmp/icx_jdbc_ext2.dat') DELIMITER '\\t' NULLVALUE '' DATEDELIM ''"
            + " TIMEDELIM '' DATETIMEDELIM '' MERIDIANDELIM '' ENCODING 'UTF8' QUOTEDVALUE 'SINGLE'"
            + " RECORDDELIM '\\r\\n' MAXERRORS 0)");
    }
    static final Map<String, String> GUARDED = new LinkedHashMap<>();
    static {
        GUARDED.put("ICX_JDBC_FIX", "CREATE EXTERNAL TABLE ICX_JDBC_FIX (X INTEGER, C CHAR(5)) USING (DATAOBJECT"
            + " ('/tmp/icx_jdbc_fix.dat') FORMAT 'FIXED' LAYOUT (X INT BYTES 10, C CHAR(5) BYTES 5))");
        GUARDED.put("ICX_JDBC_CMP", "CREATE EXTERNAL TABLE ICX_JDBC_CMP (X INTEGER) USING (DATAOBJECT ('/tmp/icx_jdbc_cmp.dat')"
            + " FORMAT 'INTERNAL' COMPRESS TRUE)");
    }
    static final List<String> SETUP = new ArrayList<>(List.of(
        "CREATE TABLE ICX_JDBC_T (ID INTEGER, NAME VARCHAR(20)) DISTRIBUTE ON (ID)",
        "INSERT INTO ICX_JDBC_T VALUES (1, 'a')",
        // Created parent first; the child sorts first by name. The export must keep the creation order.
        "CREATE TABLE ICX_JDBC_Z_PARENT (ID INTEGER NOT NULL, CONSTRAINT ICX_JDBC_Z_PARENT_PK PRIMARY KEY (ID)) DISTRIBUTE ON (ID)",
        "CREATE TABLE ICX_JDBC_A_CHILD (ID INTEGER NOT NULL, PID INTEGER, CONSTRAINT ICX_JDBC_A_CHILD_FK FOREIGN KEY"
            + " (PID) REFERENCES ICX_JDBC_Z_PARENT (ID)) DISTRIBUTE ON RANDOM",
        "CREATE VIEW ICX_JDBC_VB AS SELECT ID FROM ICX_JDBC_Z_PARENT",
        "CREATE VIEW ICX_JDBC_VA AS SELECT ID FROM ICX_JDBC_VB",
        "CREATE SEQUENCE ICX_JDBC_SEQ AS INTEGER START WITH 10 INCREMENT BY 5",
        "CREATE OR REPLACE PROCEDURE ICX_JDBC_P(INTEGER) RETURNS INTEGER EXECUTE AS CALLER LANGUAGE NZPLSQL AS\n"
            + "BEGIN_PROC\nBEGIN\n  RETURN $1 * 2;\nEND;\nEND_PROC",
        "CREATE SYNONYM ICX_JDBC_SYN FOR ICX_JDBC_T"));
    static {
        SETUP.addAll(EXT.values());
        SETUP.addAll(GUARDED.values());
        SETUP.add("COMMENT ON TABLE ICX_JDBC_EXT1 IS 'icx external table'");
        SETUP.add("COMMENT ON COLUMN ICX_JDBC_EXT1.NAME IS 'the name''s text'");
    }
    /** The objects of the export round trip, dependants first. */
    static final List<String> EXPORT_DROPS = List.of("DROP SYNONYM ICX_JDBC_SYN", "DROP VIEW ICX_JDBC_VA", "DROP VIEW ICX_JDBC_VB",
        "DROP PROCEDURE ICX_JDBC_P(INTEGER)", "DROP TABLE ICX_JDBC_A_CHILD", "DROP TABLE ICX_JDBC_Z_PARENT", "DROP TABLE ICX_JDBC_T",
        "DROP SEQUENCE ICX_JDBC_SEQ", "DROP TABLE ICX_JDBC_EXT1", "DROP TABLE ICX_JDBC_EXT2");
    static final List<String> DROPS = new ArrayList<>(EXPORT_DROPS);
    static { DROPS.add("DROP TABLE ICX_JDBC_FIX"); DROPS.add("DROP TABLE ICX_JDBC_CMP"); }

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD"), db = System.getenv("SMARTWIRE_TEST_DB");
        if (hosts == null || user == null || pwd == null || db == null) {
            System.out.println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_DB, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD");
            System.exit(2);
        }
        Class.forName("biz.smartassociates.smartwire.jdbc.SmartWireDriver");
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "host " + (++n);
            Properties p = new Properties();
            p.setProperty("user", user);
            p.setProperty("password", pwd);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h.trim() + ":5480/" + db, p)) {
                c.setAutoCommit(true);
                run(label, c, db, user);
            } catch (Exception e) {
                check(label, "connection or unexpected error", false, String.valueOf(e).split("\n")[0]);
            }
        }
        System.out.println("passed " + passed + ", failed " + failed);
        System.exit(failed == 0 ? 0 : 1);
    }

    static void exec(Connection c, String sql) throws SQLException {
        try (Statement s = c.createStatement()) { s.execute(sql); }
    }

    static void dropAll(Connection c) {
        for (String d : DROPS) {
            try { exec(c, d); } catch (SQLException ignore) { /* the object is not there: nothing to drop */ }
        }
    }

    static String one(Connection c, String sql) throws SQLException {
        try (Statement s = c.createStatement(); ResultSet rs = s.executeQuery(sql)) { rs.next(); return rs.getString(1); }
    }

    static List<Map<String, String>> rows(ResultSet rs) throws SQLException {
        List<Map<String, String>> out = new ArrayList<>();
        try (ResultSet r = rs) {
            int n = r.getMetaData().getColumnCount();
            while (r.next()) {
                Map<String, String> m = new LinkedHashMap<>();
                for (int i = 1; i <= n; i++) m.put(r.getMetaData().getColumnLabel(i), r.getString(i));
                out.add(m);
            }
        }
        return out;
    }

    static boolean has(List<Map<String, String>> rows, String col, String value) {
        for (Map<String, String> r : rows) if (value.equals(r.get(col))) return true;
        return false;
    }

    static void run(String label, Connection c, String db, String user) throws Exception {
        String version = one(c, "SELECT version()");
        label = label + (version.contains("Release 7.") ? " (7.2)" : " (11.x)");
        String schema = one(c, "SELECT current_schema");
        SmartWireCatalog cat = c.unwrap(SmartWireCatalog.class);
        dropAll(c);
        try {
            for (String s : SETUP) exec(c, s);
            lists(label, cat, schema, user);
            externalTables(label, c, cat, schema);
            export(label, c, cat, db, schema);
        } finally {
            dropAll(c);
            List<Map<String, String>> left = rows(cat.getObjects(null, schema, "ICX\\_JDBC\\_%", null, false));
            check(label, "every ICX_JDBC_* object is dropped", left.isEmpty(), left.size() + " left");
        }
    }

    static void lists(String label, SmartWireCatalog cat, String schema, String user) throws SQLException {
        List<Map<String, String>> r;
        r = rows(cat.getTableSizes(null, schema, "ICX\\_JDBC\\_T", false));
        check(label, "getTableSizes: ICX_JDBC_T", r.size() == 1 && "ICX_JDBC_T".equals(r.get(0).get("tablename")), r.size() + " rows");
        r = rows(cat.getSessions(null, null));
        check(label, "getSessions: at least the own session (no ADMIN: some rows)", !r.isEmpty(), r.size() + " rows");
        r = rows(cat.getRunningQueries());
        check(label, "getRunningQueries: a valid answer", true, r.size() + " rows");
        r = rows(cat.getQueryHistory(null, null));
        check(label, "getQueryHistory: a valid answer (no ADMIN: some rows)", true, r.size() + " rows");
        r = rows(cat.getUsers(null));
        check(label, "getUsers: the login user", has(r, "username", user.toUpperCase(java.util.Locale.ROOT)), r.size() + " rows");
        r = rows(cat.getGroups(null));
        check(label, "getGroups: a valid answer", true, r.size() + " rows");
        r = rows(cat.getGroupMembers(null, null));
        check(label, "getGroupMembers: a valid answer", true, r.size() + " rows");
        r = rows(cat.getFunctions(null, null, null, false));
        check(label, "getFunctions: a valid answer", true, r.size() + " rows");
        r = rows(cat.getAggregates(null, null, null, false));
        check(label, "getAggregates: a valid answer", true, r.size() + " rows");
        r = rows(cat.getObjects(null, schema, "ICX\\_JDBC\\_EXT1", null, false));
        check(label, "getObjects: ICX_JDBC_EXT1 is an EXTERNAL TABLE", r.size() == 1 && "EXTERNAL TABLE".equals(r.get(0).get("objtype")),
            r.isEmpty() ? "no row" : r.get(0).get("objtype"));
        r = rows(cat.getPlainViews(null, schema, "ICX\\_JDBC\\_V%"));
        check(label, "getPlainViews: ICX_JDBC_VA and ICX_JDBC_VB", r.size() == 2 && has(r, "viewname", "ICX_JDBC_VA") && has(r, "objtype", "VIEW"),
            r.size() + " rows");
        r = rows(cat.getExternalTable(null, schema, "ICX_JDBC_EXT1"));
        check(label, "getExternalTable: dataobject and options", r.size() == 1 && "/tmp/icx_jdbc_ext1.dat".equals(r.get(0).get("dataobject"))
            && ";".equals(r.get(0).get("delim")), r.isEmpty() ? "no row" : r.get(0).get("dataobject"));
        try {
            cat.getExternalTable(null, schema, "ICX_JDBC_NONE");
            check(label, "getExternalTable of a missing table: 42704", false, "no error");
        } catch (SQLException e) {
            check(label, "getExternalTable of a missing table: 42704", "42704".equals(e.getSQLState()), e.getSQLState());
        }
    }

    static void externalTables(String label, Connection c, SmartWireCatalog cat, String schema) throws SQLException {
        for (Map.Entry<String, String> e : EXT.entrySet()) {
            String name = e.getKey();
            List<Map<String, String>> before = rows(cat.getExternalTable(null, schema, name));
            List<Map<String, String>> colsBefore = rows(cat.catalogQuery("columns", Map.of("schema", schema, "relation", name)));
            List<String> ddl = cat.getDdlStatements("EXTERNAL_TABLE", null, schema, name, null);
            check(label, "getDdl external_table " + name, ddl.get(0).startsWith("CREATE EXTERNAL TABLE"), ddl.size() + " statements");
            exec(c, "DROP TABLE " + name);
            for (String s : ddl) exec(c, s);
            List<Map<String, String>> after = rows(cat.getExternalTable(null, schema, name));
            List<Map<String, String>> colsAfter = rows(cat.catalogQuery("columns", Map.of("schema", schema, "relation", name)));
            check(label, "round trip " + name + ": same _v_external row", before.equals(after), diff(before, after));
            colsBefore.forEach(m -> m.remove("objid"));
            colsAfter.forEach(m -> m.remove("objid"));
            check(label, "round trip " + name + ": same columns", strip(colsBefore).equals(strip(colsAfter)), colsBefore.size() + " columns");
        }
        for (String name : GUARDED.keySet()) {
            try {
                cat.getDdl("external_table", schema, name);
                check(label, "the guard refuses " + name, false, "no error");
            } catch (SQLException e) {
                check(label, "the guard refuses " + name, "0A000".equals(e.getSQLState()) && e.getMessage().contains("format"), e.getSQLState());
            }
        }
    }

    /** The columns rows without the fields that a re-create changes (object ids). */
    static List<Map<String, String>> strip(List<Map<String, String>> rows) {
        List<Map<String, String>> out = new ArrayList<>();
        for (Map<String, String> r : rows) {
            Map<String, String> m = new LinkedHashMap<>(r);
            m.keySet().removeIf(k -> k.contains("objid") || k.equals("relid"));
            out.add(m);
        }
        return out;
    }

    static String diff(List<Map<String, String>> a, List<Map<String, String>> b) {
        if (a.size() != 1 || b.size() != 1) return a.size() + " vs " + b.size() + " rows";
        StringBuilder d = new StringBuilder();
        for (String k : a.get(0).keySet())
            if (!java.util.Objects.equals(a.get(0).get(k), b.get(0).get(k))) d.append(k).append(' ');
        return d.length() == 0 ? "equal" : "differs: " + d;
    }

    /**
     * The fetch of the export round trip: the real catalog queries of the
     * driver, with the list rows kept to the ICX_JDBC_* names (test only).
     */
    static CatalogQueries.Fetch icxFetch(Connection c, Map<String, Object> doc) {
        return (q, sql) -> {
            List<Map<String, String>> out = new ArrayList<>();
            List<?> cols = (List<?>) q.get("columns");
            try (Statement s = c.createStatement(); ResultSet rs = s.executeQuery(sql)) {
                while (rs.next()) {
                    Map<String, String> m = new LinkedHashMap<>();
                    for (int i = 0; i < cols.size(); i++) m.put(cols.get(i).toString(), rs.getString(i + 1));
                    out.add(m);
                }
            }
            String key = String.valueOf(q.get("key"));
            @SuppressWarnings("unchecked")
            List<Object> order = (List<Object>) ((Map<String, Object>) ((Map<String, Object>) doc.get("ddl")).get("export")).get("order");
            for (Object o : order) {
                @SuppressWarnings("unchecked") Map<String, Object> r = (Map<String, Object>) o;
                if (key.equals(r.get("list_query"))) {
                    @SuppressWarnings("unchecked") Map<String, Object> dp = (Map<String, Object>) r.get("ddl_params");
                    String nameCol = null;
                    for (Map.Entry<String, Object> d : dp.entrySet())
                        if (!d.getKey().equals("database") && !d.getKey().equals("schema") && !d.getKey().equals("arguments")) nameCol = d.getValue().toString();
                    String col = nameCol;
                    out.removeIf(x -> x.get(col) == null || !x.get(col).startsWith(PREFIX) || GUARDED.containsKey(x.get(col)));
                    break;
                }
            }
            return out;
        };
    }

    static List<String> heads(List<String> stmts) {
        List<String> out = new ArrayList<>();
        for (String s : stmts) {
            String f = s.split("\n")[0].split(" IS ")[0];
            out.add(f.endsWith(" AS") ? f.substring(0, f.length() - 3) : f);
        }
        return out;
    }

    static void export(String label, Connection c, SmartWireCatalog cat, String db, String schema) throws Exception {
        Map<String, Object> doc = CatalogQueries.shipped();
        int[] version = CatalogQueries.parseVersion(one(c, "SELECT version()"));
        CatalogQueries.Fetch fetch = icxFetch(c, doc);
        List<String> first = CatalogQueries.exportDdl(doc, version, schema, db, null, fetch);
        List<String> h = heads(first);
        System.out.println("---- " + label + " exported DDL (ICX_JDBC_* objects), " + first.size() + " statements");
        for (String x : h) System.out.println("     " + x);
        int seq = idx(h, "CREATE SEQUENCE"), parent = idx(h, "\"ICX_JDBC_Z_PARENT\""), child = idx(h, "\"ICX_JDBC_A_CHILD\""),
            ext = idx(h, "CREATE EXTERNAL TABLE"), vb = idx(h, "\"ICX_JDBC_VB\""), va = idx(h, "\"ICX_JDBC_VA\""),
            proc = idx(h, "CREATE OR REPLACE PROCEDURE"), syn = idx(h, "CREATE SYNONYM");
        check(label, "export order: sequence, tables by objid, external, views by objid, procedure, synonym",
            seq == 0 && seq < parent && parent < child && child < ext && ext < vb && vb < va && va < proc && proc < syn,
            seq + " " + parent + " " + child + " " + ext + " " + vb + " " + va + " " + proc + " " + syn);
        for (String d : EXPORT_DROPS) exec(c, d);
        boolean ran = true;
        String err = "";
        try { for (String s : first) exec(c, s); }
        catch (SQLException e) { ran = false; err = e.getMessage().split("\n")[0]; }
        check(label, "the exported DDL runs in order", ran, ran ? first.size() + " statements" : err);
        List<String> again = CatalogQueries.exportDdl(doc, version, schema, db, null, fetch);
        check(label, "the export after the re-run equals the first", again.equals(first), again.size() + " statements");
        // The public method: a filtered kind list (any case). Sequences of other tests may be there too.
        List<String> seqs = cat.exportDdl(schema, null, List.of("SEQUENCE"));
        boolean mine = false, onlySeq = true;
        for (String s : seqs) { mine |= s.contains("\"ICX_JDBC_SEQ\""); onlySeq &= s.startsWith("CREATE SEQUENCE"); }
        check(label, "exportDdl(schema, null, [SEQUENCE]) through the driver", mine && onlySeq, seqs.size() + " statements");
        try {
            cat.exportDdl("ICX_JDBC_NOPE", null, null);
            check(label, "exportDdl of a missing schema: 42704", false, "no error");
        } catch (SQLException e) {
            check(label, "exportDdl of a missing schema: 42704", "42704".equals(e.getSQLState()), e.getSQLState());
        }
        try {
            cat.exportDdl(schema, null, List.of());
            check(label, "exportDdl with an empty kind list: HY024", false, "no error");
        } catch (SQLException e) {
            check(label, "exportDdl with an empty kind list: HY024", "HY024".equals(e.getSQLState()), e.getSQLState());
        }
        // A guard stops the public export and names the object.
        try {
            cat.exportDdl(schema, db, List.of("external_table"));
            check(label, "exportDdl stops at a refused object", false, "no error");
        } catch (SQLException e) {
            check(label, "exportDdl stops at a refused object", "0A000".equals(e.getSQLState()) && e.getMessage().contains("DDL export of external_table"),
                e.getMessage().contains("ICX_JDBC_") ? "names an ICX_JDBC_ object" : "names an object of another test");
        }
        // Information only: other tests change the shared schema while this runs.
        try {
            System.out.println("info " + label + " full exportDdl of the schema: " + cat.exportDdl(schema, null, null).size() + " statements");
        } catch (SQLException e) {
            System.out.println("info " + label + " full exportDdl of the schema refused (" + e.getSQLState() + "): "
                + e.getMessage().replaceAll("\\s+", " ").substring(0, Math.min(140, e.getMessage().length())));
        }
    }

    static int idx(List<String> h, String part) {
        for (int i = 0; i < h.size(); i++) if (h.get(i).contains(part)) return i;
        return -1;
    }
}
