package biz.smartassociates.smartwire.jdbc;

import java.sql.Connection;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;

/**
 * Live proof of batch B1 of CATALOG-AND-LOAD.md through this driver:
 * <ol>
 *   <li>Names (5.1): getIdentifierCase is UPPERCASE; exportDdl of the plain
 *       lower-case current schema exports it, and the quoted lower-case
 *       schema is not found (42704); a plain lower-case table name with ß
 *       finds the upper-case table ICX_JDBC_B1_STRAßE (getDdl and a LIKE
 *       pattern of getObjects).</li>
 *   <li>#944: a column default with ', \ and ; inside a literal comes back
 *       as the same data. The live rows of the table with a hostile default
 *       put in their place are refused (0A000), and nothing runs. The
 *       server ends a procedure body at END_PROC also inside a name, which
 *       is why the renderer refuses the word in any place of a body.</li>
 *   <li>Section 6: transaction(work) commits, and rolls back when the work
 *       throws; onConnect of SmartWireDataSource runs on the new session;
 *       getStatusMessage gives the INSERT tag.</li>
 * </ol>
 * Every object is ICX_JDBC_B1_* in the test database and is dropped at the
 * end; the test then checks that none is left.
 *
 * Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_DB,
 * SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD. Exit 0: pass on every host;
 * 1: a check failed; 2: a variable is missing. The output names no host.
 * Only short statements run (NPS 7.2 restarts when a client closes its
 * socket under a running query); none is cancelled.
 */
public class CatalogB1E2E {
    static int failed, passed;

    static void check(String label, String what, boolean ok, String detail) {
        System.out.printf("%s %s %-66s %s%n", ok ? "ok  " : "FAIL", label, what, detail == null ? "" : detail);
        if (ok) passed++; else failed++;
    }

    static final String DEFAULT_TEXT = "it''s \\ ; x";   // as SQL text: it's \ ; x
    static final List<String> SETUP = List.of(
        "CREATE TABLE ICX_JDBC_B1_T (ID INTEGER NOT NULL, D VARCHAR(30) DEFAULT '" + DEFAULT_TEXT + "') DISTRIBUTE ON (ID)",
        // A plain name with ß: NPS folds each character and keeps ß (ICX_JDBC_B1_STRAßE).
        "CREATE TABLE icx_jdbc_b1_straße (X INTEGER) DISTRIBUTE ON RANDOM",
        "CREATE SEQUENCE ICX_JDBC_B1_SEQ AS INTEGER START WITH 7",
        "CREATE TABLE ICX_JDBC_B1_TX (ID INTEGER) DISTRIBUTE ON RANDOM");
    static final List<String> DROPS = List.of("DROP PROCEDURE ICX_JDBC_B1_P(INTEGER)", "DROP SEQUENCE ICX_JDBC_B1_SEQ",
        "DROP TABLE ICX_JDBC_B1_T", "DROP TABLE icx_jdbc_b1_straße", "DROP TABLE ICX_JDBC_B1_TX");

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD"), db = System.getenv("SMARTWIRE_TEST_DB");
        if (hosts == null || user == null || pwd == null || db == null) {
            System.out.println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_DB, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD");
            System.exit(2);
        }
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "host " + (++n);
            SmartWireDataSource ds = new SmartWireDataSource();
            ds.setServerName(h.trim());
            ds.setDatabaseName(db);
            ds.setUser(user);
            ds.setPassword(pwd);
            // onConnect: a TEMP table exists only in the session that made it, so
            // the caller sees it only when the hook ran on the same session.
            ds.setOnConnect(c -> exec(c, "CREATE TEMP TABLE ICX_JDBC_B1_HOOK (X INTEGER)"));
            try (Connection c = ds.getConnection()) {
                try {
                    run(label, c);
                } finally {
                    dropAll(c);
                    left(label, c);
                }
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

    static String one(Connection c, String sql) throws SQLException {
        try (Statement s = c.createStatement(); ResultSet r = s.executeQuery(sql)) { return r.next() ? r.getString(1) : null; }
    }

    static void dropAll(Connection c) {
        for (String d : DROPS) {
            try { exec(c, d); } catch (SQLException ignore) { /* the object is not there: nothing to drop */ }
        }
    }

    static void left(String label, Connection c) throws SQLException {
        String count = one(c, "SELECT COUNT(*) FROM _v_objects WHERE objname LIKE 'ICX\\_JDBC\\_B1\\_%' AND objtype <> 'TEMP TABLE'");
        check(label, "no ICX_JDBC_B1_* object is left", "0".equals(count), count + " left");
    }

    static void run(String label, Connection c) throws SQLException {
        SmartWireCatalog cat = c.unwrap(SmartWireCatalog.class);
        SmartWireSession ses = c.unwrap(SmartWireSession.class);
        dropAll(c);
        check(label, "onConnect ran on the session (its TEMP table is there)",
            "0".equals(one(c, "SELECT COUNT(*) FROM ICX_JDBC_B1_HOOK")), null);
        for (String s : SETUP) exec(c, s);
        String schema = one(c, "SELECT CURRENT_SCHEMA");

        // ---- names (5.1) --------------------------------------------------------------------
        check(label, "getIdentifierCase is UPPERCASE", "UPPERCASE".equals(cat.getIdentifierCase()), cat.getIdentifierCase());
        List<String> seq = cat.exportDdl(schema.toLowerCase(Locale.ROOT), null, List.of("sequence"));
        boolean mine = false;
        for (String s : seq) mine |= s.contains("\"ICX_JDBC_B1_SEQ\"");
        check(label, "exportDdl of the plain lower-case schema exports it", mine, seq.size() + " sequence statement(s)");
        try {
            cat.exportDdl("\"" + schema.toLowerCase(Locale.ROOT) + "\"", null, List.of("sequence"));
            check(label, "exportDdl of the quoted lower-case schema: 42704", false, "no error");
        } catch (SQLException e) {
            check(label, "exportDdl of the quoted lower-case schema: 42704", "42704".equals(e.getSQLState()), e.getSQLState());
        }
        List<String> st = cat.getDdlStatements("table", null, schema.toLowerCase(Locale.ROOT), "icx_jdbc_b1_straße", null);
        check(label, "getDdl of the plain name icx_jdbc_b1_straße finds ICX_JDBC_B1_STRAßE",
            st.get(0).startsWith("CREATE TABLE \"" + schema + "\".\"ICX_JDBC_B1_STRAßE\""), st.get(0).split("\n")[0]);
        List<String> names = new ArrayList<>();
        try (ResultSet r = cat.getObjects(null, schema.toLowerCase(Locale.ROOT), "icx\\_jdbc\\_b1\\_stra%", null, false)) {
            while (r.next()) names.add(r.getString("objname"));
        }
        check(label, "getObjects with a plain lower-case pattern with ß", names.equals(List.of("ICX_JDBC_B1_STRAßE")), names.toString());
        try {
            cat.getDdlStatements("table", null, schema, "\"icx_jdbc_b1_straße\"", null);
            check(label, "getDdl of the quoted lower-case name: 42704", false, "no error");
        } catch (SQLException e) {
            check(label, "getDdl of the quoted lower-case name: 42704", "42704".equals(e.getSQLState()), e.getSQLState());
        }

        // ---- #944 ---------------------------------------------------------------------------
        List<String> t = cat.getDdlStatements("table", null, schema, "icx_jdbc_b1_t", null);
        check(label, "a default with ', \\ and ; inside a literal stays data", t.size() == 1 && t.get(0).contains("'it''s \\ ; x'"),
            t.get(0).replace("\n", " "));
        exec(c, "INSERT INTO ICX_JDBC_B1_T (ID) VALUES (1)");
        check(label, "the server default is the same text", "it's \\ ; x".equals(one(c, "SELECT D FROM ICX_JDBC_B1_T")), null);
        // The live rows of ICX_JDBC_B1_T, with the default of D as another user could make it.
        java.util.Map<String, Object> doc = CatalogQueries.shipped();
        int[] version = CatalogQueries.parseVersion(one(c, "SELECT version()"));
        CatalogQueries.Fetch hostile = (q, sql) -> {
            List<java.util.Map<String, String>> rows = new ArrayList<>();
            List<?> cols = (List<?>) q.get("columns");
            try (Statement s = c.createStatement(); ResultSet r = s.executeQuery(sql)) {
                while (r.next()) {
                    java.util.Map<String, String> m = new java.util.LinkedHashMap<>();
                    for (int i = 0; i < cols.size(); i++) m.put(cols.get(i).toString(), r.getString(i + 1));
                    if ("columns".equals(q.get("key")) && "D".equals(m.get("attname"))) m.put("coldefault", "0; DROP TABLE ICX_JDBC_B1_TX");
                    rows.add(m);
                }
            }
            return rows;
        };
        java.util.Map<String, Object> params = new java.util.LinkedHashMap<>();
        params.put("schema", schema);
        params.put("relation", "ICX_JDBC_B1_T");
        try {
            CatalogQueries.renderDdl(doc, "table", version, params, hostile);
            check(label, "live rows with a hostile default are refused", false, "no error");
        } catch (SQLException e) {
            check(label, "live rows with a hostile default are refused", "0A000".equals(e.getSQLState())
                && e.getMessage().contains("'coldefault'") && e.getMessage().contains("';'"), e.getSQLState() + " " + e.getMessage());
        }
        check(label, "the refusal ran nothing (ICX_JDBC_B1_TX is still there)", "0".equals(one(c, "SELECT COUNT(*) FROM ICX_JDBC_B1_TX")), null);
        try {
            exec(c, "CREATE OR REPLACE PROCEDURE ICX_JDBC_B1_P(INTEGER) RETURNS INTEGER EXECUTE AS CALLER LANGUAGE NZPLSQL AS\n"
                + "BEGIN_PROC\nDECLARE\n  v_end_proc INTEGER;\nBEGIN\n  v_end_proc := $1;\n  RETURN v_end_proc;\nEND;\nEND_PROC");
            check(label, "the server ends a body at END_PROC inside a name", false, "the server took the body");
        } catch (SQLException e) {
            check(label, "the server ends a body at END_PROC inside a name", String.valueOf(e.getMessage()).contains("INTEGER"),
                e.getMessage().split("\n")[0]);
        }

        // ---- section 6 ----------------------------------------------------------------------
        long got = ses.transaction(x -> {
            try (Statement s = x.createStatement()) {
                s.executeUpdate("INSERT INTO ICX_JDBC_B1_TX VALUES (1)");
                check(label, "getStatusMessage after an INSERT", "INSERT 0 1".equals(s.unwrap(SmartWireStatus.class).getStatusMessage()),
                    s.unwrap(SmartWireStatus.class).getStatusMessage());
                return (long) s.executeUpdate("INSERT INTO ICX_JDBC_B1_TX VALUES (2)");
            }
        });
        check(label, "transaction(): commit, the rows are there", got == 1 && "2".equals(one(c, "SELECT COUNT(*) FROM ICX_JDBC_B1_TX"))
            && c.getAutoCommit(), null);
        SQLException mineErr = new SQLException("the work failed on purpose", "22000");
        try {
            ses.transaction(x -> { exec(x, "INSERT INTO ICX_JDBC_B1_TX VALUES (3)"); throw mineErr; });
            check(label, "transaction(): the error of the work comes back", false, "no error");
        } catch (SQLException e) {
            check(label, "transaction(): the error of the work comes back", e == mineErr, String.valueOf(e));
        }
        check(label, "transaction(): rollback, the row of the failed work is gone", "2".equals(one(c, "SELECT COUNT(*) FROM ICX_JDBC_B1_TX")), null);
        try {
            ses.transaction(x -> { exec(x, "COMMIT"); return null; });
            check(label, "transaction(): COMMIT text inside is refused", false, "no error");
        } catch (SQLException e) {
            check(label, "transaction(): COMMIT text inside is refused", "25000".equals(e.getSQLState()), e.getSQLState());
        }
        check(label, "no transaction is open after the work", c.getAutoCommit(), null);
    }
}
