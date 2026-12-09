package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.Optional;
import java.util.Properties;

/**
 * Live proof for #473 on NPS 11.2 ONLY (it skips NPS 7.x: a failed drain
 * closes the socket mid-query, which can restart NPS 7.2, #188). Run it with
 * a small heap (java -Xmx64m). A 2 097 152-row result of 100-character text
 * does not fit; the driver cancels and drains, the caller gets 53200, and the
 * next query returns 42 on the same connection. Table SW473_N, dropped.
 */
public class Oom473E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS (11.2), _USER and _PASSWORD"); System.exit(2); }
        if (Runtime.getRuntime().maxMemory() > 256L << 20) { System.out.println("run with a small heap, for example -Xmx64m"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        String pad = "x".repeat(100);
        for (String h : hosts.split(",")) {
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user, p);
                 Statement s = c.createStatement()) {
                if (!c.getMetaData().getDatabaseProductVersion().contains("Release 11")) { System.out.println("SKIP: not NPS 11 (#188)"); continue; }
                s.execute("DROP TABLE SW473_N IF EXISTS");
                s.execute("CREATE TABLE SW473_N (i INT)");
                s.execute("INSERT INTO SW473_N SELECT 1 FROM _v_dual");
                for (int k = 0; k < 7; k++) s.execute("INSERT INTO SW473_N SELECT i FROM SW473_N");   // 128 rows
                long t0 = System.nanoTime();
                try (ResultSet r = s.executeQuery("SELECT a.i, '" + pad + "' FROM SW473_N a, SW473_N b, SW473_N c")) {
                    check("the result did not fit: an error", false);
                } catch (SQLException e) {
                    check("53200 after " + (System.nanoTime() - t0) / 1_000_000L + " ms (" + e.getMessage() + ")", "53200".equals(e.getSQLState()));
                }
                check("the connection stays open", !c.isClosed());
                try (ResultSet r = s.executeQuery("SELECT 42")) { r.next(); check("the next query returns 42", r.getInt(1) == 42); }
                s.execute("DROP TABLE SW473_N");
            }
        }
        System.out.println(failed == 0 ? "PASS Oom473E2E: " + passed + " checks" : "FAIL Oom473E2E: " + failed + " failed");
        System.exit(failed == 0 ? 0 : 1);
    }

    static void check(String what, boolean ok) {
        if (ok) { passed++; System.out.println("ok   " + what); } else { failed++; System.out.println("FAIL " + what); }
    }
}
