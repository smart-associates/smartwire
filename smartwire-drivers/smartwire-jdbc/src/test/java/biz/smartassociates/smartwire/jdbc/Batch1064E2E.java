package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.sql.*;
import java.util.*;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Live proof for #956 (DDL reconstruction), #1063 (JSON decode), #1064 (no
 * cancel after the complete answer) and #1076 (a metadata query is a run).
 *
 *   SMARTWIRE_TEST_HOSTS     comma-separated appliances
 *   SMARTWIRE_TEST_USER      NPS user
 *   SMARTWIRE_TEST_PASSWORD  password
 *   SMARTWIRE_TEST_DB        a database where the user may create objects
 *
 * The DDL part runs on every appliance. The JSON part runs where the server
 * has JSON (NPS 11). The cancel parts run only on NPS 11: a cancel test
 * never runs on NPS 7.2 (a fault there restarts the system). Objects are
 * named I956_*, I1063_* and I1064_*, and the run drops them at the end.
 * Exit: 0 all passed, 1 a check failed, 2 a variable is missing.
 */
public class Batch1064E2E {
    static int failed, passed;

    static void check(String label, String what, boolean ok) {
        if (ok) passed++; else failed++;
        System.out.println((ok ? "  ok   " : "  FAIL ") + label + ": " + what);
    }

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD"), db = System.getenv("SMARTWIRE_TEST_DB");
        if (hosts == null || user == null || pwd == null || db == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD, _DB"); System.exit(2); }
        int n = 0;
        for (String h : hosts.split(",")) {
            String url = "jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user;
            int major;
            try (Connection c = connect(url, pwd)) { major = c.getMetaData().getDatabaseMajorVersion(); }
            String label = "appliance " + (++n) + " (NPS " + major + ")";
            ddl(label, url, pwd);
            if (major >= 11) {
                json(label, url, pwd);
                lateCancel(label, url, pwd);
                metadataRun(label, url, pwd);
            } else {
                System.out.println("  skip " + label + ": no JSON types, and no cancel test on this release");
            }
        }
        System.out.println("Batch1064E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed == 0 ? 0 : 1);
    }

    static Connection connect(String url, String pwd) throws SQLException {
        Properties p = new Properties();
        p.setProperty("password", pwd);
        return DriverManager.getConnection(url, p);
    }

    static void exec(Connection c, String sql) throws SQLException {
        try (Statement s = c.createStatement()) { s.execute(sql); }
    }

    static void quiet(Connection c, String sql) {
        try { exec(c, sql); } catch (SQLException e) { System.out.println("  info cleanup: " + sql + " -> " + e.getMessage()); }
    }

    // ---- #956 ------------------------------------------------------------------

    static void ddl(String label, String url, String pwd) throws Exception {
        try (Connection c = connect(url, pwd)) {
            String schema;
            try (Statement s = c.createStatement(); ResultSet rs = s.executeQuery("SELECT CURRENT_SCHEMA")) { rs.next(); schema = rs.getString(1).trim(); }
            SmartWireCatalog cat = c.unwrap(SmartWireCatalog.class);
            dropAll(c);
            try {
                exec(c, "CREATE TABLE I956_P (PID INTEGER NOT NULL, PN NUMERIC(10,2) NOT NULL, CONSTRAINT I956_P_PK PRIMARY KEY (PID, PN)) DISTRIBUTE ON (PID)");
                exec(c, "CREATE TABLE I956_T (ID INTEGER NOT NULL, \"Mixed Name\" VARCHAR(20) DEFAULT 'x', N NUMERIC(10,2) DEFAULT 0, D DATE,"
                    + " CONSTRAINT I956_T_PK PRIMARY KEY (ID), CONSTRAINT I956_T_U UNIQUE (ID, N),"
                    + " CONSTRAINT I956_T_FK FOREIGN KEY (ID, N) REFERENCES I956_P (PID, PN)) DISTRIBUTE ON (ID) ORGANIZE ON (N, D)");
                exec(c, "COMMENT ON TABLE I956_T IS 'it''s a table'");
                exec(c, "COMMENT ON COLUMN I956_T.N IS 'the ''amount'''");
                exec(c, "CREATE TABLE I956_R (A INTEGER) DISTRIBUTE ON RANDOM");
                exec(c, "CREATE VIEW I956_V AS SELECT ID, N FROM I956_T WHERE N > 0");
                exec(c, "CREATE SYNONYM I956_S FOR I956_T");
                exec(c, "CREATE SEQUENCE I956_Q AS BIGINT START WITH 5 INCREMENT BY 2 MINVALUE 1 MAXVALUE 1000 NO CYCLE");
                exec(c, "CREATE OR REPLACE PROCEDURE I956_PR(INTEGER) RETURNS INTEGER EXECUTE AS CALLER LANGUAGE NZPLSQL AS\n"
                    + "BEGIN_PROC\nBEGIN\n  RETURN $1 + 1;\nEND;\nEND_PROC");

                check(label, "getDdlKinds: " + cat.getDdlKinds(), cat.getDdlKinds().containsAll(List.of("table", "view", "procedure", "synonym", "sequence")));
                Map<String, List<String>> first = new LinkedHashMap<>();
                first.put("table P", cat.getDdlStatements("table", null, schema, "I956_P", null));
                first.put("table T", cat.getDdlStatements("table", null, schema, "I956_T", null));
                first.put("table R", cat.getDdlStatements("table", null, schema, "I956_R", null));
                first.put("view", cat.getDdlStatements("view", null, schema, "I956_V", null));
                first.put("synonym", cat.getDdlStatements("synonym", null, schema, "I956_S", null));
                first.put("sequence", cat.getDdlStatements("sequence", null, schema, "I956_Q", null));
                first.put("procedure", cat.getDdlStatements("procedure", null, schema, "I956_PR", "(INTEGER)"));
                String t = String.join("\n", first.get("table T"));
                System.out.println(t);
                check(label, "table DDL has the columns, the default and NOT NULL",
                    t.contains("\"ID\" INTEGER NOT NULL") && t.contains("\"Mixed Name\" CHARACTER VARYING(20) DEFAULT 'x'") && t.contains("DEFAULT 0"));
                check(label, "table DDL has the keys", t.contains("CONSTRAINT \"I956_T_PK\" PRIMARY KEY (\"ID\")")
                    && t.contains("CONSTRAINT \"I956_T_U\" UNIQUE (\"ID\", \"N\")")
                    && t.contains("FOREIGN KEY (\"ID\", \"N\") REFERENCES \"" + schema + "\".\"I956_P\" (\"PID\", \"PN\")"));
                check(label, "table DDL has DISTRIBUTE ON and ORGANIZE ON", t.contains("DISTRIBUTE ON (\"ID\")") && t.contains("ORGANIZE ON (\"N\", \"D\")"));
                check(label, "table DDL has the comments", t.contains("IS 'it''s a table'") && t.contains("IS 'the ''amount'''"));
                check(label, "a RANDOM table", String.join("\n", first.get("table R")).contains("DISTRIBUTE ON RANDOM"));
                check(label, "the one-text form equals the statements", cat.getDdl("table", schema, "I956_T").equals(t));
                for (String k : new String[]{"view", "synonym", "sequence", "procedure"}) System.out.println(String.join("\n", first.get(k)));

                // Round trip: drop the objects, run the DDL, and the DDL of the new objects must be equal.
                dropAll(c);
                for (String k : new String[]{"table P", "table T", "table R", "view", "synonym", "sequence", "procedure"})
                    for (String st : first.get(k)) exec(c, st);
                Map<String, List<String>> second = new LinkedHashMap<>();
                second.put("table P", cat.getDdlStatements("table", null, schema, "I956_P", null));
                second.put("table T", cat.getDdlStatements("table", null, schema, "I956_T", null));
                second.put("table R", cat.getDdlStatements("table", null, schema, "I956_R", null));
                second.put("view", cat.getDdlStatements("view", null, schema, "I956_V", null));
                second.put("synonym", cat.getDdlStatements("synonym", null, schema, "I956_S", null));
                second.put("sequence", cat.getDdlStatements("sequence", null, schema, "I956_Q", null));
                second.put("procedure", cat.getDdlStatements("procedure", null, schema, "I956_PR", "(INTEGER)"));
                for (String k : first.keySet())
                    check(label, "round trip of " + k + ": the DDL of the rebuilt object is equal", first.get(k).equals(second.get(k)));

                try { cat.getDdl("table", schema, "I956_NOPE"); check(label, "a table that does not exist must fail", false); }
                catch (SQLException e) { check(label, "no such table: 42704 (" + e.getMessage() + ")", "42704".equals(e.getSQLState())); }
                try { cat.getDdl("table", schema, "i956_t"); check(label, "a lower-case name is not the stored name", false); }
                catch (SQLException e) { check(label, "the name is taken as stored (no case folding): 42704", "42704".equals(e.getSQLState())); }
                // Inside a transaction the calls open nothing and leave it usable.
                c.setAutoCommit(false);
                exec(c, "INSERT INTO I956_R VALUES (1)");
                cat.getDdl("view", schema, "I956_V");
                c.rollback();
                c.setAutoCommit(true);
                check(label, "getDdl inside a transaction leaves it usable", true);
                // The JDBC key metadata of the same table.
                int fk = 0;
                try (ResultSet rs = c.getMetaData().getImportedKeys(null, schema, "I956_T")) { while (rs.next()) fk++; }
                int ex = 0;
                try (ResultSet rs = c.getMetaData().getExportedKeys(null, schema, "I956_P")) { while (rs.next()) ex++; }
                check(label, "getImportedKeys and getExportedKeys give the two key columns (" + fk + ", " + ex + ")", fk == 2 && ex == 2);
            } finally {
                dropAll(c);
            }
        }
    }

    static void dropAll(Connection c) {
        for (String sql : new String[]{"DROP VIEW I956_V", "DROP SYNONYM I956_S", "DROP SEQUENCE I956_Q", "DROP PROCEDURE I956_PR(INTEGER)",
                "DROP TABLE I956_T", "DROP TABLE I956_R", "DROP TABLE I956_P"}) {
            try { exec(c, sql); } catch (SQLException e) { /* not there */ }
        }
    }

    // ---- #1063 -----------------------------------------------------------------

    static final String L9 = "{\"a\":\"é€\"}", U8 = "{\"a\":\"é€ż\"}";

    static void json(String label, String url, String pwd) throws Exception {
        try (Connection c = connect(url, pwd)) {
            String[][] tabs = {{"I1063_J", "JSON", L9, U8}, {"I1063_B", "JSONB", L9, U8},
                {"I1063_P", "JSONPATH", "$.\"\u00e9\u20ac\"", "$.\"\u00e9\u20ac\u017c\""}};
            for (String[] t : tabs) quiet(c, "DROP TABLE " + t[0] + " IF EXISTS");
            try {
                // One table for each type: a row with all three types is above the record size limit.
                for (String[] t : tabs) {
                    exec(c, "CREATE TABLE " + t[0] + " (ID INTEGER, V " + t[1] + ")");
                    exec(c, "INSERT INTO " + t[0] + " VALUES (1, '" + t[2] + "')");
                    exec(c, "INSERT INTO " + t[0] + " VALUES (2, '" + t[3] + "')");
                    try (Statement s = c.createStatement(); ResultSet rs = s.executeQuery("SELECT V FROM " + t[0] + " ORDER BY ID")) {
                        rs.next();
                        String one = rs.getString(1);
                        rs.next();
                        String two = rs.getString(1);
                        boolean exact = t[1].equals("JSON");   // JSONB and JSONPATH can change the spacing
                        check(label, "table path, " + t[1] + " stored as LATIN9 reads back: " + one,
                            exact ? t[2].equals(one) : one.contains("\u00e9\u20ac") && !one.contains("\u017c"));
                        check(label, "table path, " + t[1] + " stored as UTF-8 reads back: " + two,
                            exact ? t[3].equals(two) : two.contains("\u00e9\u20ac\u017c"));
                    }
                }
                try (Statement s = c.createStatement(); ResultSet rs = s.executeQuery("SELECT '" + L9 + "'::JSON, '" + U8 + "'::JSON")) {
                    rs.next();
                    check(label, "text-row path reads both: " + rs.getString(1) + " " + rs.getString(2), L9.equals(rs.getString(1)) && U8.equals(rs.getString(2)));
                }
                Properties p = new Properties();
                p.setProperty("password", pwd);
                p.setProperty("json_encoding", "utf8");
                try (Connection u = DriverManager.getConnection(url, p); Statement s = u.createStatement()) {
                    try (ResultSet rs = s.executeQuery("SELECT V FROM I1063_J WHERE ID = 2")) { rs.next(); check(label, "json_encoding=utf8 reads the UTF-8 value", U8.equals(rs.getString(1))); }
                    try (ResultSet rs = s.executeQuery("SELECT V FROM I1063_J WHERE ID = 1")) {
                        rs.next();
                        check(label, "json_encoding=utf8 must refuse the LATIN9 value, got " + rs.getString(1), false);
                    } catch (SQLException e) { check(label, "json_encoding=utf8 refuses the LATIN9 value with 22021", "22021".equals(e.getSQLState())); }
                    try (ResultSet rs = s.executeQuery("SELECT 7")) { rs.next(); check(label, "the connection is in step after the 22021", rs.getInt(1) == 7); }
                }
            } finally {
                for (String[] t : tabs) quiet(c, "DROP TABLE " + t[0] + " IF EXISTS");
            }
        }
    }

    // ---- #1064 (NPS 11 only) ---------------------------------------------------

    static void lateCancel(String label, String url, String pwd) throws Exception {
        try (Connection c = connect(url, pwd); Statement s = c.createStatement()) {
            quiet(c, "DROP TABLE I1064_T IF EXISTS");
            try {
                exec(c, "CREATE TABLE I1064_T (ID INTEGER)");
                c.setAutoCommit(false);
                exec(c, "INSERT INTO I1064_T VALUES (1)");
                // cancel() when the whole answer is here and not yet read: no cancel request may go out.
                WireConnection.afterSendForTests = sql -> {
                    if (!sql.contains("I1064_T WHERE ID = 1")) return;
                    try { Thread.sleep(1500); s.cancel(); } catch (Exception e) { System.out.println("  info cancel: " + e); }
                };
                int got;
                try (ResultSet rs = s.executeQuery("SELECT ID FROM I1064_T WHERE ID = 1")) { rs.next(); got = rs.getInt(1); }
                finally { WireConnection.afterSendForTests = null; }
                check(label, "cancel() on a complete answer: the row came", got == 1);
                Thread.sleep(700);
                exec(c, "INSERT INTO I1064_T VALUES (2)");
                c.commit();
                check(label, "cancel() on a complete answer: the transaction was not aborted, the COMMIT worked", true);
                // The same with the query timeout.
                s.setQueryTimeout(1);
                exec(c, "INSERT INTO I1064_T VALUES (3)");
                WireConnection.afterSendForTests = sql -> {
                    if (!sql.contains("I1064_T WHERE ID = 3")) return;
                    try { Thread.sleep(2200); } catch (InterruptedException e) { /* end */ }
                };
                try (ResultSet rs = s.executeQuery("SELECT ID FROM I1064_T WHERE ID = 3")) { rs.next(); got = rs.getInt(1); }
                finally { WireConnection.afterSendForTests = null; }
                s.setQueryTimeout(0);
                Thread.sleep(700);
                exec(c, "INSERT INTO I1064_T VALUES (4)");
                c.commit();
                c.setAutoCommit(true);
                try (ResultSet rs = s.executeQuery("SELECT COUNT(*) FROM I1064_T")) { rs.next(); got = rs.getInt(1); }
                check(label, "timer on a complete answer: no abort, all 4 rows are committed (" + got + ")", got == 4);
                // A cancel in the middle of a statement still works (the reader waits on the server).
                exec(c, "CREATE OR REPLACE PROCEDURE I1064_SPIN(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS\n"
                    + "BEGIN_PROC\nDECLARE\n  n ALIAS FOR $1;\n  i INTEGER;\nBEGIN\n  i := 0;\n  WHILE i < n LOOP\n    i := i + 1;\n"
                    + "  END LOOP;\n  RETURN i;\nEND;\nEND_PROC");
                c.setAutoCommit(false);
                exec(c, "INSERT INTO I1064_T VALUES (5)");
                s.setQueryTimeout(1);
                try { s.execute("CALL I1064_SPIN(200000)"); check(label, "the slow call must time out", false); }
                catch (SQLTimeoutException e) { check(label, "timeout in the middle of a statement: 57014", "57014".equals(e.getSQLState())); }
                s.setQueryTimeout(0);
                try { exec(c, "INSERT INTO I1064_T VALUES (6)"); check(label, "the transaction must be failed after the cancel", false); }
                catch (SQLException e) { check(label, "after the cancel the transaction is failed (25P02)", "25P02".equals(e.getSQLState())); }
                try { c.commit(); check(label, "commit() must throw", false); }
                catch (SQLException e) { check(label, "commit() gives 40000", "40000".equals(e.getSQLState())); }
                c.setAutoCommit(true);
                try (ResultSet rs = s.executeQuery("SELECT COUNT(*) FROM I1064_T")) { rs.next(); got = rs.getInt(1); }
                check(label, "the connection is open and in step; row 5 was rolled back (" + got + ")", got == 4 && !c.isClosed());
            } finally {
                WireConnection.afterSendForTests = null;
                try { if (!c.getAutoCommit()) { c.rollback(); c.setAutoCommit(true); } } catch (SQLException e) { /* closed */ }
                quiet(c, "DROP TABLE I1064_T IF EXISTS");
                quiet(c, "DROP PROCEDURE I1064_SPIN(INTEGER)");
            }
        }
    }

    // ---- #1076 (NPS 11 only) ---------------------------------------------------

    /** close() from another thread while a metadata query is not yet read: the call gets its answer, then the close. */
    static void metadataRun(String label, String url, String pwd) throws Exception {
        Connection c = connect(url, pwd);
        AtomicReference<Object> result = new AtomicReference<>();
        java.util.concurrent.CountDownLatch sent = new java.util.concurrent.CountDownLatch(1);
        WireConnection.afterSendForTests = sql -> {
            if (!sql.equals("SELECT version()")) return;
            sent.countDown();
            try { Thread.sleep(1500); } catch (InterruptedException e) { /* end */ }
        };
        Thread t = new Thread(() -> {
            try { result.set(c.getMetaData().getDatabaseProductVersion()); } catch (Throwable e) { result.set(e); }
        });
        t.start();
        try {
            sent.await(10, java.util.concurrent.TimeUnit.SECONDS);
            Thread.sleep(200);
            long t0 = System.nanoTime();
            c.close();
            double sec = (System.nanoTime() - t0) / 1e9;
            t.join(20_000);
            check(label, "close() under a metadata query waited for its end (" + sec + " s)", sec > 0.8);
            check(label, "the metadata query got its own answer, not a broken socket: " + result.get(),
                result.get() instanceof String && ((String) result.get()).contains("Release"));
            check(label, "the connection is closed afterwards", c.isClosed());
        } finally {
            WireConnection.afterSendForTests = null;
        }
    }
}
