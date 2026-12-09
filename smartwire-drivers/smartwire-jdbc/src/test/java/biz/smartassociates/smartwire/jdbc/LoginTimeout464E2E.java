package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.Optional;
import java.util.Properties;

/**
 * Live proof for #464 (SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD, _DB default
 * SWTEST): with DriverManager.setLoginTimeout(3), a connect to a TEST-NET
 * address (192.0.2.1, no route) fails within 6 s, and a connect to each
 * appliance works, and a query after 4 s idle runs (the login limit does not
 * apply after the login). Exit 0 passed, 1 failed, 2 env missing.
 */
public class LoginTimeout464E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER and _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        DriverManager.setLoginTimeout(3);
        long t0 = System.nanoTime();
        try { DriverManager.getConnection("jdbc:smartwire://192.0.2.1:5480/" + db + "?user=" + user, p); check("dead host: an error", false); }
        catch (SQLException e) {
            long ms = (System.nanoTime() - t0) / 1_000_000L;
            check("dead host fails in " + ms + " ms (" + e.getMessage() + ")", ms < 6000);
        }
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "appliance " + (++n);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user, p);
                 Statement s = c.createStatement()) {
                Thread.sleep(4000);   // idle past the 3 s login limit: the session read has no timeout (#381)
                try (ResultSet r = s.executeQuery("SELECT 1")) {
                    check(label + ": connect with setLoginTimeout(3), and a query after 4 s idle", r.next());
                } catch (SQLException e) {
                    check(label + ": a query after the login works (" + e.getMessage() + ")", false);
                }
            }
        }
        System.out.println(failed == 0 ? "PASS LoginTimeout464E2E: " + passed + " checks" : "FAIL LoginTimeout464E2E: " + failed + " failed");
        System.exit(failed == 0 ? 0 : 1);
    }

    static void check(String what, boolean ok) {
        if (ok) { passed++; System.out.println("ok   " + what); } else { failed++; System.out.println("FAIL " + what); }
    }
}
