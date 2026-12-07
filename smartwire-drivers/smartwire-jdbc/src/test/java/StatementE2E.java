import java.sql.*;
import java.util.*;

/**
 * Live proof for the Statement fixes #149 (empty SQL), #150 (multiple
 * results), #151 (notices as SQLWarning), #141 (no user), #138 (batches)
 * #183 (unset parameters) and #185 (nested block comments).
 *
 *   SMARTWIRE_TEST_HOSTS     comma-separated appliances
 *   SMARTWIRE_TEST_USER      NPS user
 *   SMARTWIRE_TEST_PASSWORD  password, or
 *   SMARTWIRE_TEST_KERBEROS  1 = use the ticket in KRB5CCNAME
 *   SMARTWIRE_TEST_DB        a database where the user may CREATE TABLE
 *                            (default SWTEST)
 *
 * The test creates tables named SWJ_* and drops them at the end. Exit: 0 all
 * passed, 1 a check failed, 2 a variable is missing.
 */
public class StatementE2E {
    static int failed = 0, passed = 0;
    static String url;
    static Properties props = new Properties();

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        boolean krb = "1".equals(System.getenv("SMARTWIRE_TEST_KERBEROS"));
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || (!krb && pwd == null)) {
            System.out.println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD or SMARTWIRE_TEST_KERBEROS=1");
            System.exit(2);
        }
        if (!krb) props.setProperty("password", pwd);
        for (String h : hosts.split(",")) {
            url = "jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user + (krb ? "&kerberos=true" : "");
            try (Connection c = DriverManager.getConnection(url, props)) {
                exec(c, "DROP TABLE SWJ_150", true); exec(c, "DROP TABLE SWJ_138", true); exec(c, "DROP TABLE SWJ_138D", true); exec(c, "DROP TABLE SWJ_183", true);
                try {
                    emptySql(h, c);
                    multiResults(h, c);
                    warnings(h, c);
                    noUser(h, db);
                    batches(h, c);
                    unsetParams(h, c);
                    nestedComments(h, c);
                } finally {
                    exec(c, "DROP TABLE SWJ_150", true); exec(c, "DROP TABLE SWJ_138", true); exec(c, "DROP TABLE SWJ_138D", true); exec(c, "DROP TABLE SWJ_183", true);
                }
            } catch (Exception e) {
                fail(h, "connection or unexpected error: " + e);
            }
        }
        System.out.println("StatementE2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }

    /** #149: an empty or blank text is refused, comment-only SQL runs, and the connection stays in step. */
    static void emptySql(String h, Connection c) throws Exception {
        try (Statement s = c.createStatement()) {
            for (String sql : new String[]{"", "   "}) {
                sqlState(h, "#149 execute('" + sql + "')", "42601", () -> s.execute(sql));
                check(h, "#149 after '" + sql + "': SELECT 42 returns 42", one(s, "SELECT 42") == 42, "");
            }
            for (String sql : new String[]{"-- c", "/* c */", ";"}) {
                boolean rs = s.execute(sql);
                check(h, "#149 execute('" + sql + "') gives no result set", !rs && s.getResultSet() == null, "");
                check(h, "#149 after '" + sql + "': SELECT 42 returns 42", one(s, "SELECT 42") == 42, "");
            }
            check(h, "#149 SELECT 43 returns 43", one(s, "SELECT 43") == 43, "");
        }
        // The wire layer itself gets the server's EmptyQueryResponse for '' (the
        // Statement refuses it before the send). Password login only.
        String pwd = props.getProperty("password");
        if (pwd == null) return;
        biz.smartassociates.smartwire.jdbc.proto.WireConnection w = new biz.smartassociates.smartwire.jdbc.proto.WireConnection();
        w.connect(h, 5480, Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST"),
            System.getenv("SMARTWIRE_TEST_USER"), pwd, 0);
        try {
            check(h, "#149 wire: query('') returns no result", w.query("") == null, "");
            check(h, "#149 wire: query('   ') returns no result", w.query("   ") == null, "");
            biz.smartassociates.smartwire.jdbc.proto.WireConnection.Result r = w.query("SELECT 42");
            check(h, "#149 wire: SELECT 42 after the empty queries returns 42", r != null && "42".equals(r.rows.get(0)[0]), "");
            r = w.query("SELECT 43");
            check(h, "#149 wire: SELECT 43 returns 43", r != null && "43".equals(r.rows.get(0)[0]), "");
        } finally { w.close(); }
    }

    /** #150: every row set and every update count, in order. */
    static void multiResults(String h, Connection c) throws Exception {
        exec(c, "CREATE TABLE SWJ_150 (a INTEGER)", false);
        try (Statement s = c.createStatement()) {
            check(h, "#150 SELECT;SELECT: execute() = true", s.execute("SELECT 1 AS x; SELECT 2 AS y"), "");
            check(h, "#150 first row set x = 1", "X".equalsIgnoreCase(s.getResultSet().getMetaData().getColumnName(1)) && first(s.getResultSet()) == 1, "");
            check(h, "#150 getMoreResults() = true", s.getMoreResults(), "");
            check(h, "#150 second row set y = 2", "Y".equalsIgnoreCase(s.getResultSet().getMetaData().getColumnName(1)) && first(s.getResultSet()) == 2, "");
            check(h, "#150 then no more results", !s.getMoreResults() && s.getUpdateCount() == -1, "");

            check(h, "#150 INSERT;INSERT;SELECT: execute() = false",
                !s.execute("INSERT INTO SWJ_150 VALUES (1); INSERT INTO SWJ_150 VALUES (2); SELECT COUNT(*) FROM SWJ_150"), "");
            check(h, "#150 first update count = 1", s.getUpdateCount() == 1, String.valueOf(s.getUpdateCount()));
            check(h, "#150 second update count = 1", !s.getMoreResults() && s.getUpdateCount() == 1, String.valueOf(s.getUpdateCount()));
            check(h, "#150 then the COUNT row set = 2", s.getMoreResults() && first(s.getResultSet()) == 2, "");
            check(h, "#150 then no more results", !s.getMoreResults() && s.getUpdateCount() == -1, "");

            // Table scans: the rows come as dbos tuples.
            s.execute("SELECT a FROM SWJ_150 ORDER BY a; SELECT COUNT(*) FROM SWJ_150");
            List<Integer> r1 = all(s.getResultSet());
            check(h, "#150 scan;count: first row set [1, 2]", r1.equals(List.of(1, 2)), r1.toString());
            check(h, "#150 scan;count: second row set 2", s.getMoreResults() && first(s.getResultSet()) == 2, "");

            // maxRows counts the rows of the whole query, over all row sets (#161, security review).
            s.setMaxRows(1);
            s.execute("SELECT a FROM SWJ_150 ORDER BY a; SELECT a FROM SWJ_150 ORDER BY a DESC");
            List<Integer> m1 = all(s.getResultSet());
            boolean more = s.getMoreResults();
            List<Integer> m2 = all(s.getResultSet());
            check(h, "#150 maxRows 1 limits the rows of the whole query", m1.equals(List.of(1)) && more && m2.isEmpty(), m1 + " " + m2);
            SQLWarning mw = s.getWarnings();
            check(h, "#150 the empty second set has a maxRows warning", mw != null && mw.getMessage().contains("maxRows 1") && mw.getMessage().contains("result set 2"),
                mw == null ? "null" : mw.getMessage());
            s.setMaxRows(0);
            sqlState(h, "#150 executeUpdate of a SELECT", "07000", () -> s.executeUpdate("SELECT 1"));
            sqlState(h, "#150 executeQuery of an INSERT", "02000", () -> s.executeQuery("INSERT INTO SWJ_150 VALUES (9)"));
            s.execute("DELETE FROM SWJ_150 WHERE a = 9");

            // An error in statement 2: raised, and statement 1 is committed (auto-commit).
            try { s.execute("INSERT INTO SWJ_150 VALUES (3); SELECT * FROM SWJ_NOSUCH"); fail(h, "#150 error in statement 2: no exception"); }
            catch (SQLException e) {
                check(h, "#150 error in statement 2: the message names it and the 1 statement that ran",
                    e.getMessage().contains("SWJ_NOSUCH") && e.getMessage().contains("statement 2 of the SQL text failed")
                        && e.getMessage().contains("1 statement(s) before it ran and are committed"), e.getMessage());
            }
            check(h, "#150 error in statement 2: the row of statement 1 is committed", one(s, "SELECT COUNT(*) FROM SWJ_150 WHERE a = 3") == 1, "");
            check(h, "#150 error in statement 2: the connection stays in step", one(s, "SELECT 44") == 44, "");

            // More results than the driver stores: 54000, never a silent loss; the connection stays in step.
            int cap = biz.smartassociates.smartwire.jdbc.proto.WireConnection.MAX_STEPS;
            sqlState(h, "#150 " + (cap + 2) + " statements in one text", "54000", () -> s.execute("SELECT 1;".repeat(cap + 2)));
            check(h, "#150 after the cap error: the connection stays in step", one(s, "SELECT 45") == 45, "");
        }
        // #140: in a transaction, an error in statement 2 fails the transaction; rollback removes statement 1.
        try (Connection t = DriverManager.getConnection(url, props)) {
            t.setAutoCommit(false);
            try (Statement s = t.createStatement()) {
                try { s.execute("INSERT INTO SWJ_150 VALUES (4); SELECT * FROM SWJ_NOSUCH"); fail(h, "#150 tx: no exception"); }
                catch (SQLException e) { check(h, "#150 tx: the error of statement 2 is raised", e.getMessage().contains("SWJ_NOSUCH"), e.getMessage()); }
                sqlState(h, "#150 tx: the next statement", "25P02", () -> s.execute("SELECT 1"));
                t.rollback();
                check(h, "#150 tx: after rollback the row of statement 1 is gone", one(s, "SELECT COUNT(*) FROM SWJ_150 WHERE a = 4") == 0, "");
                t.commit();
            }
        }
    }

    /** #151: notices reach the caller as SQLWarnings. */
    static void warnings(String h, Connection c) throws Exception {
        try (Statement s = c.createStatement()) {
            s.execute("SHOW DATESTYLE");
            SQLWarning w = s.getWarnings();
            check(h, "#151 SHOW DATESTYLE: the answer is a warning", w != null && w.getMessage().startsWith("Output style is ISO"), w == null ? "null" : w.getMessage());
            check(h, "#151 SHOW: SQLSTATE 01000", w != null && "01000".equals(w.getSQLState()), "");
            s.execute("EXPLAIN SELECT * FROM SWJ_150");
            w = s.getWarnings();
            check(h, "#151 EXPLAIN: the plan is a warning", w != null && w.getMessage().contains("QUERY PLAN") && w.getMessage().contains("SWJ_150"), w == null ? "null" : w.getMessage());
            one(s, "SELECT 1");
            check(h, "#151 the next execute clears the chain", s.getWarnings() == null, "");
            // SQL text BEGIN twice: the second gives a NOTICE "already a transaction in progress".
            s.execute("BEGIN");
            s.execute("BEGIN");
            w = s.getWarnings();
            check(h, "#151 nested BEGIN: the notice is a warning", w != null && w.getMessage().contains("already a transaction in progress"), w == null ? "null" : w.getMessage());
            s.execute("ROLLBACK");
            check(h, "#151 the Connection chain has no statement notice", c.getWarnings() == null, "");
        }
        // #102: the SHOW answer of a session setting still reaches the caller.
        Properties p = new Properties(); p.putAll(props); p.setProperty("session.inlist_threshold", "77");
        try (Connection d = DriverManager.getConnection(url, p); Statement s = d.createStatement()) {
            s.execute("SHOW INLIST_THRESHOLD");
            SQLWarning w = s.getWarnings();
            check(h, "#151 with a session setting: SHOW gives the set value", w != null && w.getMessage().contains("77"), w == null ? "null" : w.getMessage());
        } catch (SQLException e) {
            check(h, "#151 session setting connect", false, e.getMessage());
        }
    }

    /** #141: no user: 28000 without Kerberos; with a Kerberos ticket the user comes from its principal. */
    static void noUser(String h, String db) throws Exception {
        String base = "jdbc:smartwire://" + h + ":5480/" + db;
        sqlState(h, "#141 password login with no user", "28000", () -> DriverManager.getConnection(base, props).close());
        // Kerberos: only when a ticket cache is given (KRB5CCNAME) and SMARTWIRE_TEST_KRB_USER names its user.
        String krbUser = System.getenv("SMARTWIRE_TEST_KRB_USER");
        if (System.getenv("KRB5CCNAME") == null || krbUser == null) {
            System.out.println("[skip] [" + h + "] #141 Kerberos with no user: set KRB5CCNAME and SMARTWIRE_TEST_KRB_USER");
            return;
        }
        try (Connection k = DriverManager.getConnection(base + "?kerberos=true", new Properties());
             Statement s = k.createStatement(); ResultSet r = s.executeQuery("SELECT CURRENT_USER")) {
            r.next();
            check(h, "#141 kerberos=true with no user connects as the principal's user", krbUser.equalsIgnoreCase(r.getString(1)), r.getString(1));
        } catch (SQLException e) {
            check(h, "#141 kerberos=true with no user connects", false, e.getSQLState() + " " + e.getMessage());
        }
    }

    /** #138: Statement and PreparedStatement batches. */
    static void batches(String h, Connection c) throws Exception {
        exec(c, "CREATE TABLE SWJ_138 (a INTEGER NOT NULL, s VARCHAR(20), d DATE, n NUMERIC(10,2), t TIMESTAMP, b BOOLEAN)", false);
        try (Statement s = c.createStatement()) {
            check(h, "#138 empty batch gives int[0]", s.executeBatch().length == 0, "");
            // A mixed batch: DDL, DML, and an UPDATE of 3 rows.
            s.addBatch("CREATE TABLE SWJ_138D (a INTEGER)");
            s.addBatch("INSERT INTO SWJ_138D VALUES (1)");
            s.addBatch("INSERT INTO SWJ_138D VALUES (2)");
            s.addBatch("INSERT INTO SWJ_138D VALUES (3)");
            s.addBatch("DELETE FROM SWJ_138D WHERE a >= 2");
            s.addBatch("DROP TABLE SWJ_138D");
            int[] n = s.executeBatch();
            check(h, "#138 mixed Statement batch counts [0, 1, 1, 1, 2, 0]", Arrays.equals(n, new int[]{0, 1, 1, 1, 2, 0}), Arrays.toString(n));
            s.addBatch("SHOW DATESTYLE");
            s.addBatch("SHOW INLIST_THRESHOLD");
            s.executeBatch();
            SQLWarning bw = s.getWarnings();
            check(h, "#138 the notices of every batch statement are warnings", bw != null && bw.getMessage().contains("Output style")
                && bw.getNextWarning() != null && bw.getNextWarning().getMessage().contains("INLIST_THRESHOLD"), bw == null ? "null" : bw.getMessage());
            try (CallableStatement cs = c.prepareCall("{call no_such_proc_138()}")) {
                try { cs.addBatch(); fail(h, "#138 CallableStatement.addBatch: no exception"); }
                catch (SQLFeatureNotSupportedException e) { check(h, "#138 CallableStatement.addBatch is refused before anything runs", true, ""); }
            }
            check(h, "#138 Spring sees batch support", c.getMetaData().supportsBatchUpdates() && c.getMetaData().supportsMultipleResultSets(), "");
            s.addBatch("SELECT 1");
            try { s.executeBatch(); fail(h, "#138 SELECT in a batch: no exception"); }
            catch (BatchUpdateException e) { check(h, "#138 SELECT in a batch throws BatchUpdateException", e.getMessage().contains("result set"), e.getMessage()); }
        }
        // PreparedStatement: 200 parameter sets with every bound type, NULLs and a quote.
        long t0 = System.nanoTime();
        try (PreparedStatement ps = c.prepareStatement("INSERT INTO SWJ_138 VALUES (?, ?, ?, ?, ?, ?)")) {
            for (int i = 1; i <= 200; i++) {
                ps.setInt(1, i);
                if (i % 10 == 0) ps.setNull(2, Types.VARCHAR); else ps.setString(2, "O'Brien " + i);
                ps.setDate(3, java.sql.Date.valueOf("2026-12-07"));
                ps.setBigDecimal(4, new java.math.BigDecimal("-12.50"));
                ps.setTimestamp(5, java.sql.Timestamp.valueOf("2026-12-07 10:11:12.5"));
                ps.setBoolean(6, i % 2 == 0);
                ps.addBatch();
            }
            int[] n = ps.executeBatch();
            long ms = (System.nanoTime() - t0) / 1_000_000;
            check(h, "#138 prepared batch: 200 counts of 1", n.length == 200 && Arrays.stream(n).allMatch(x -> x == 1), n.length + "");
            System.out.println("[info] [" + h + "] #138 200-row prepared batch (client loop): " + ms + " ms");
        }
        try (Statement s = c.createStatement()) {
            check(h, "#138 200 rows stored", one(s, "SELECT COUNT(*) FROM SWJ_138") == 200, "");
            check(h, "#138 20 NULL strings", one(s, "SELECT COUNT(*) FROM SWJ_138 WHERE s IS NULL") == 20, "");
            try (ResultSet r = s.executeQuery("SELECT s, d, n, t, b FROM SWJ_138 WHERE a = 7")) {
                r.next();
                check(h, "#138 row 7 values round-trip",
                    "O'Brien 7".equals(r.getString(1)) && "2026-12-07".equals(r.getString(2))
                        && new java.math.BigDecimal("-12.50").compareTo(r.getBigDecimal(3)) == 0
                        && r.getString(4).startsWith("2026-12-07 10:11:12.5") && !r.getBoolean(5),
                    r.getString(1) + " " + r.getString(2) + " " + r.getString(3) + " " + r.getString(4) + " " + r.getString(5));
            }
        }
        // A bad row in the middle (NOT NULL), auto-commit: [1], the first row is committed, the third never ran.
        try (PreparedStatement ps = c.prepareStatement("INSERT INTO SWJ_138 (a) VALUES (?)")) {
            ps.setInt(1, 2001); ps.addBatch();
            ps.setNull(1, Types.INTEGER); ps.addBatch();
            ps.setInt(1, 2003); ps.addBatch();
            try { ps.executeBatch(); fail(h, "#138 bad row: no exception"); }
            catch (BatchUpdateException e) {
                check(h, "#138 bad row: counts [1] and the message names statement 2 of 3",
                    Arrays.equals(e.getUpdateCounts(), new int[]{1}) && e.getMessage().contains("statement 2 of 3"), Arrays.toString(e.getUpdateCounts()) + " " + e.getMessage());
            }
        }
        try (Statement s = c.createStatement()) {
            check(h, "#138 bad row: row 1 committed, row 3 never ran",
                one(s, "SELECT COUNT(*) FROM SWJ_138 WHERE a = 2001") == 1 && one(s, "SELECT COUNT(*) FROM SWJ_138 WHERE a = 2003") == 0, "");
        }
        // Manual commit: a failed batch rolls back as a whole; a good batch commits.
        try (Connection t = DriverManager.getConnection(url, props)) {
            t.setAutoCommit(false);
            try (PreparedStatement ps = t.prepareStatement("INSERT INTO SWJ_138 (a) VALUES (?)")) {
                ps.setInt(1, 3001); ps.addBatch();
                ps.setNull(1, Types.INTEGER); ps.addBatch();
                try { ps.executeBatch(); fail(h, "#138 tx bad batch: no exception"); } catch (BatchUpdateException e) { /* expected */ }
                t.rollback();
                ps.setInt(1, 3002); ps.addBatch();
                ps.setInt(1, 3003); ps.addBatch();
                check(h, "#138 tx good batch counts [1, 1]", Arrays.equals(ps.executeBatch(), new int[]{1, 1}), "");
                t.commit();
            }
        }
        try (Statement s = c.createStatement()) {
            check(h, "#138 tx: the failed batch left nothing, the good one committed",
                one(s, "SELECT COUNT(*) FROM SWJ_138 WHERE a = 3001") == 0 && one(s, "SELECT COUNT(*) FROM SWJ_138 WHERE a IN (3002, 3003)") == 2, "");
        }
    }

    /** #183: an unset parameter throws 07001 and nothing runs; setNull still sends NULL. */
    static void unsetParams(String h, Connection c) throws Exception {
        exec(c, "CREATE TABLE SWJ_183 (a INTEGER, b VARCHAR(10))", false);
        try (PreparedStatement ps = c.prepareStatement("INSERT INTO SWJ_183 VALUES (?, ?)")) {
            ps.setInt(1, 1);
            sqlState(h, "#183 executeUpdate with parameter 2 unset", "07001", ps::executeUpdate);
            sqlState(h, "#183 addBatch with parameter 2 unset", "07001", ps::addBatch);
            check(h, "#183 the failed addBatch added nothing", ps.executeBatch().length == 0, "");
            ps.setNull(2, Types.VARCHAR);
            check(h, "#183 setNull: executeUpdate returns 1", ps.executeUpdate() == 1, "");
            ps.clearParameters();
            sqlState(h, "#183 execute after clearParameters", "07001", ps::execute);
        }
        try (Statement s = c.createStatement()) {
            check(h, "#183 only the setNull row reached the table",
                one(s, "SELECT COUNT(*) FROM SWJ_183") == 1 && one(s, "SELECT COUNT(*) FROM SWJ_183 WHERE a = 1 AND b IS NULL") == 1, "");
            check(h, "#183 after the refusals: SELECT 42 returns 42", one(s, "SELECT 42") == 42, "");
        }
    }

    /** #185: NPS nests block comments; the driver's lexers follow the same rule. */
    static void nestedComments(String h, Connection c) throws Exception {
        try (Statement s = c.createStatement()) {
            check(h, "#185 '/* a /* b */ */ SELECT 6' returns 6", one(s, "/* a /* b */ */ SELECT 6") == 6, "");
            boolean rs = s.execute("/* a /* b */ SELECT 7 */");
            check(h, "#185 '/* a /* b */ SELECT 7 */' has no statement", !rs && s.getResultSet() == null, "");
            s.setMaxRows(1);
            try (ResultSet r = s.executeQuery("/* a /* b */ */ SELECT 1 UNION ALL SELECT 2 /* x /* LIMIT 9 */ */")) {
                check(h, "#185 maxRows 1 after a nested comment: 1 row", all(r).size() == 1, "");
            }
            s.setMaxRows(0);
            check(h, "#185 after the comments: SELECT 42 returns 42", one(s, "SELECT 42") == 42, "");
        }
        try (PreparedStatement ps = c.prepareStatement("/* x /* ? */ ? */ SELECT ?")) {
            ps.setInt(1, 5);
            try (ResultSet r = ps.executeQuery()) {
                check(h, "#185 prepared: one placeholder after the nested comment, returns 5", first(r) == 5, "");
            }
        }
    }

    static int first(ResultSet r) throws SQLException { r.next(); return r.getInt(1); }

    static List<Integer> all(ResultSet r) throws SQLException {
        List<Integer> out = new ArrayList<>();
        while (r.next()) out.add(r.getInt(1));
        return out;
    }

    static int one(Statement s, String sql) throws SQLException {
        try (ResultSet r = s.executeQuery(sql)) { r.next(); return r.getInt(1); }
    }

    static void exec(Connection c, String sql, boolean quiet) throws SQLException {
        try (Statement s = c.createStatement()) { s.execute(sql); }
        catch (SQLException e) { if (!quiet) throw e; }
    }

    interface Action { void run() throws Exception; }

    static void sqlState(String h, String what, String want, Action a) {
        try { a.run(); fail(h, what + ": no exception"); }
        catch (SQLException e) { check(h, what + " throws " + want, want.equals(e.getSQLState()), e.getSQLState() + " " + e.getMessage()); }
        catch (Exception e) { fail(h, what + ": " + e); }
    }

    static void check(String h, String what, boolean ok, String detail) {
        if (ok) { passed++; System.out.println("[ok] [" + h + "] " + what); }
        else fail(h, what + ": " + detail);
    }

    static void fail(String h, String what) { failed++; System.out.println("[FAIL] [" + h + "] " + what); }
}
