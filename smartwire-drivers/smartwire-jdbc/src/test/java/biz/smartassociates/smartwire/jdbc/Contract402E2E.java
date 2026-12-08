package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/** Live proof for #402. Env as Props348E2E. No table is created. */
public class Contract402E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        int n = 0;
        for (String h : hosts.split(",")) {
            String l = "appliance " + (++n), url = "jdbc:smartwire://" + h + ":5480/SWTEST?user=" + user;
            try (Connection c = DriverManager.getConnection(url, p); Statement s = c.createStatement()) {
                ResultSet e = s.executeQuery("SELECT 1 WHERE 1=0");
                check(l, "isLast false on an empty result", !e.isLast());
                ResultSet r = s.executeQuery("SELECT 1 UNION ALL SELECT 2");
                r.next(); boolean mid = r.isLast(); r.next();
                check(l, "isLast false on row 1, true on row 2", !mid && r.isLast());
                r.close();
                check(l, "isLast on a closed result set throws", throwsSql(() -> r.isLast()));
                check(l, "setFetchSize(-1) throws", throwsSql(() -> s.setFetchSize(-1)));
                try (PreparedStatement ps = c.prepareStatement("SELECT 1")) {
                    check(l, "ps.executeQuery(String) throws", throwsSql(() -> ps.executeQuery("SELECT 2")));
                    try (ResultSet q = ps.executeQuery()) { q.next(); check(l, "ps.executeQuery() returns 1", q.getInt(1) == 1); }
                }
            }
            Connection c2 = DriverManager.getConnection(url, p);
            Statement s2 = c2.createStatement();
            PreparedStatement ps2 = c2.prepareStatement("SELECT 1");
            ResultSet r2 = s2.executeQuery("SELECT 1 UNION ALL SELECT 2");
            r2.next();
            c2.close();
            check(l, "conn.close closes statement, prepared statement and result set", s2.isClosed() && ps2.isClosed() && r2.isClosed());
            check(l, "rs.next after conn.close throws", throwsSql(() -> r2.next()));
        }
        System.out.println("Contract402E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }
    interface Call { void run() throws SQLException; }
    static boolean throwsSql(Call c) { try { c.run(); return false; } catch (SQLException e) { return true; } }
    static void check(String h, String what, boolean ok) {
        if (ok) { passed++; System.out.println("  ok  " + h + " " + what); } else { failed++; System.out.println("FAIL " + h + " " + what); }
    }
}
