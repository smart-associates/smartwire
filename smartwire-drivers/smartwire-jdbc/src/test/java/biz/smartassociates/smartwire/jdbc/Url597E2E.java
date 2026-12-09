package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/**
 * Live proof for #597: a %xx-encoded user, password and database log in; a
 * bracketed IPv6 (IPv4-mapped) address connects; a URL without a database
 * fails with 08001. Env as Escape400E2E. No table. The address is never printed.
 */
public class Url597E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD"); System.exit(2); }
        int n = 0;
        for (String h : hosts.split(",")) {
            String l = "appliance " + (++n);
            String url = "jdbc:smartwire://" + h + ":5480/SW%54EST?user=" + enc(user) + "&password=" + enc(pwd);
            try (Connection c = DriverManager.getConnection(url, new Properties()); Statement s = c.createStatement();
                 ResultSet rs = s.executeQuery("SELECT CURRENT_CATALOG, CURRENT_USER")) {
                rs.next();
                check(l, "%xx URL login: " + rs.getString(1), "SWTEST".equals(rs.getString(1)) && user.equalsIgnoreCase(rs.getString(2)));
            } catch (SQLException e) { check(l, "%xx URL login: " + e.getSQLState(), false); }
            Properties p = new Properties();
            p.setProperty("user", user); p.setProperty("password", pwd);
            String ip = java.net.InetAddress.getByName(h).getHostAddress();
            if (ip.indexOf(':') < 0) ip = "::ffff:" + ip;
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://[" + ip + "]:5480/SWTEST", p);
                 Statement s = c.createStatement(); ResultSet rs = s.executeQuery("SELECT 1")) {
                check(l, "bracketed IPv6 address connects", rs.next());
            } catch (SQLException e) { check(l, "bracketed IPv6 address: " + e.getSQLState(), false); }
            try { DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/", p).close(); check(l, "no database refused", false); }
            catch (SQLException e) { check(l, "no database: " + e.getSQLState(), "08001".equals(e.getSQLState())); }
        }
        System.out.println("Url597E2E: " + passed + " passed, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }

    static String enc(String s) {
        StringBuilder b = new StringBuilder();
        for (byte x : s.getBytes(java.nio.charset.StandardCharsets.UTF_8)) b.append(String.format(Locale.ROOT, "%%%02X", x & 0xFF));
        return b.toString();
    }

    static void check(String l, String what, boolean ok) {
        System.out.println((ok ? "  ok  " : "  FAIL ") + l + " " + what);
        if (ok) passed++; else failed++;
    }
}
