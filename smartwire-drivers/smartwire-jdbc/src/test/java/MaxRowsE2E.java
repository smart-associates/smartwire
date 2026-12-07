import java.sql.*;
import java.util.*;

/**
 * Live proof for #161: Statement.setMaxRows limits the result on the server
 * and in the driver, and leaves every other statement alone.
 *
 *   SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
 *   SMARTWIRE_TEST_DB (default SWTEST), as in TransactionsE2E.
 *
 * The test creates SW161_E2E and SW161_COPY and drops them at the end.
 * Exit: 0 all passed, 1 a check failed, 2 a variable is missing.
 */
public class MaxRowsE2E {
    static int failed = 0, passed = 0;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER and _PASSWORD"); System.exit(2); }
        Properties props = new Properties(); props.setProperty("password", pwd);
        for (String h : hosts.split(",")) {
            String url = "jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user;
            try (Connection c = DriverManager.getConnection(url, props)) {
                exec(c, "DROP TABLE SW161_E2E", true); exec(c, "DROP TABLE SW161_COPY", true);
                exec(c, "CREATE TABLE SW161_E2E (a INTEGER)", false);
                exec(c, "CREATE TABLE SW161_COPY (a INTEGER)", false);
                // 1000 rows from a cross join of the system view _v_dual-like literal rows
                exec(c, "INSERT INTO SW161_E2E SELECT x FROM (SELECT ROW_NUMBER() OVER (ORDER BY 1) AS x FROM _v_relation_column LIMIT 1000) s", false);
                try { run(h, c, url, props); }
                finally { exec(c, "DROP TABLE SW161_E2E", true); exec(c, "DROP TABLE SW161_COPY", true); }
            } catch (Exception e) { fail(h, "unexpected: " + e); }
        }
        System.out.println("MaxRowsE2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }

    static void run(String h, Connection c, String url, Properties props) throws Exception {
        int total = count(c, "SELECT COUNT(*) FROM SW161_E2E");
        check(h, "fixture has 1000 rows", total == 1000, String.valueOf(total));
        try (Statement s = c.createStatement()) {
            check(h, "getMaxRows default 0", s.getMaxRows() == 0, "");
            s.setMaxRows(7);
            check(h, "getMaxRows after set", s.getMaxRows() == 7, "");
            check(h, "SELECT no LIMIT -> 7 rows", rows(s.executeQuery("SELECT a FROM SW161_E2E ORDER BY a")) == 7, "");
            // The fixture's values differ per appliance (LIMIT picks any 1000 rows on NPS 7.2): compare with MIN.
            int min = count(c, "SELECT MIN(a) FROM SW161_E2E");
            int got = first(s.executeQuery("SELECT a FROM SW161_E2E ORDER BY a;"));
            check(h, "ORDER BY kept: first row is MIN(a)", got == min, got + " vs " + min);
            check(h, "trailing ; and line comment", rows(s.executeQuery("SELECT a FROM SW161_E2E -- c\n;")) == 7, "");
            check(h, "larger LIMIT 500 -> 7 rows (driver cap)", rows(s.executeQuery("SELECT a FROM SW161_E2E LIMIT 500")) == 7, "");
            check(h, "smaller LIMIT 3 -> 3 rows", rows(s.executeQuery("SELECT a FROM SW161_E2E LIMIT 3")) == 3, "");
            check(h, "WITH ... SELECT -> 7 rows", rows(s.executeQuery("WITH w AS (SELECT a FROM SW161_E2E) SELECT a FROM w")) == 7, "");
            check(h, "UNION ALL -> 7 rows", rows(s.executeQuery("SELECT a FROM SW161_E2E UNION ALL SELECT a FROM SW161_E2E")) == 7, "");
            check(h, "aggregate still counts all rows", count(s, "SELECT COUNT(*) FROM SW161_E2E") == 1000, "");
            // INSERT ... SELECT is not limited
            int n = s.executeUpdate("INSERT INTO SW161_COPY SELECT a FROM SW161_E2E");
            check(h, "INSERT ... SELECT copies all 1000 rows", n == 1000 && count(c, "SELECT COUNT(*) FROM SW161_COPY") == 1000, n + " rows");
            s.setMaxRows(0);
            check(h, "setMaxRows(0) -> all rows", rows(s.executeQuery("SELECT a FROM SW161_E2E")) == 1000, "");
            try { s.setMaxRows(-1); fail(h, "negative maxRows accepted"); }
            catch (SQLException e) { check(h, "negative maxRows -> HY024", "HY024".equals(e.getSQLState()), e.getSQLState()); }
        }
        // PreparedStatement
        try (PreparedStatement ps = c.prepareStatement("SELECT a FROM SW161_E2E WHERE a > ? ORDER BY a")) {
            ps.setMaxRows(5); ps.setInt(1, 990);
            check(h, "PreparedStatement -> 5 rows", rows(ps.executeQuery()) == 5, "");
        }
        // metadata after a limited statement is not limited
        try (Statement s = c.createStatement()) {
            s.setMaxRows(1);
            rows(s.executeQuery("SELECT a FROM SW161_E2E"));
            int m = 0;
            try (ResultSet r = c.getMetaData().getColumns(null, null, "SW161_E2E", null)) { while (r.next()) m++; }
            try (ResultSet r = c.getMetaData().getTables(null, null, "SW161%", null)) { int t = 0; while (r.next()) t++; check(h, "getTables after maxRows 1 finds both tables", t == 2, String.valueOf(t)); }
            check(h, "getColumns after maxRows 1", m == 1, String.valueOf(m));
        }
        // manual transaction: a limited read does not abort it
        try (Connection t = DriverManager.getConnection(url, props)) {
            t.setAutoCommit(false);
            try (Statement s = t.createStatement()) {
                s.executeUpdate("INSERT INTO SW161_E2E VALUES (5000)");
                s.setMaxRows(3);
                check(h, "limited read inside a transaction", rows(s.executeQuery("SELECT a FROM SW161_E2E")) == 3, "");
            }
            t.commit();
            check(h, "the transaction commits after a limited read", count(c, "SELECT COUNT(*) FROM SW161_E2E WHERE a = 5000") == 1, "");
        }
    }

    static int rows(ResultSet r) throws SQLException { int n = 0; while (r.next()) n++; r.close(); return n; }
    static int first(ResultSet r) throws SQLException { r.next(); int v = r.getInt(1); r.close(); return v; }
    static int count(Connection c, String sql) throws SQLException { try (Statement s = c.createStatement()) { return count(s, sql); } }
    static int count(Statement s, String sql) throws SQLException { try (ResultSet r = s.executeQuery(sql)) { r.next(); return r.getInt(1); } }
    static void exec(Connection c, String sql, boolean quiet) throws SQLException {
        try (Statement s = c.createStatement()) { s.execute(sql); } catch (SQLException e) { if (!quiet) throw e; }
    }
    static void check(String h, String what, boolean ok, String d) { if (ok) { passed++; System.out.println("[ok] [" + h + "] " + what); } else fail(h, what + ": " + d); }
    static void fail(String h, String what) { failed++; System.out.println("[FAIL] [" + h + "] " + what); }
}
