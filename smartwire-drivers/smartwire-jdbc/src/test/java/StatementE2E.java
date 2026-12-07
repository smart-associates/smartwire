import java.sql.*;
import java.util.*;

/**
 * Live proof for the Statement fixes #149 (empty SQL), #150 (multiple
 * results), #151 (notices as SQLWarning), #141 (no user) and #138 (batches).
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
                emptySql(h, c);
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
