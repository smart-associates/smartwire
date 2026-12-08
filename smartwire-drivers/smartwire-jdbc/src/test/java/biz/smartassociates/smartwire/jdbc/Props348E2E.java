package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/**
 * Live proof for #348: a lower-case security key acts as the canonical key,
 * and an unknown key fails before the login. Env as Meta347E2E.
 */
public class Props348E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "appliance " + (++n), base = "jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user;
            for (String key : new String[]{"sslVerify=full", "sslverify=full"}) outcome(label, key, base + "&" + key, p);
            for (String key : new String[]{"securityLevel=3", "securitylevel=3"}) outcome(label, key, base + "&" + key, p);
            outcome(label, "sslverfy=full", base + "&sslverfy=full", p);
        }
        System.out.println("Props348E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }

    static String last;
    static void outcome(String h, String key, String url, Properties p) {
        String r;
        try (Connection c = DriverManager.getConnection(url, p); Statement s = c.createStatement();
             ResultSet rs = s.executeQuery("SELECT 1")) { rs.next(); r = "CONNECTED"; }
        catch (SQLException e) { r = "SQLException " + e.getSQLState() + ": " + e.getMessage().replaceAll("\\s+", " "); }
        System.out.println("  " + h + " " + key + " -> " + (r.length() > 160 ? r.substring(0, 160) : r));
        String canonical = key.toLowerCase().equals(key) && !key.startsWith("sslverfy") ? r : null;
        if (key.startsWith("sslverfy")) check(h, key + " refused HY024", r.startsWith("SQLException HY024"));
        else if (canonical != null) check(h, key + " acts as the canonical key", outcomeClass(r).equals(outcomeClass(last)));
        last = r;
    }
    static String outcomeClass(String r) { return r.startsWith("CONNECTED") ? "C" : r.startsWith("SQLException") ? "E" + r.split(":")[0] : r; }
    static void check(String h, String what, boolean ok) {
        if (ok) { passed++; System.out.println("  ok  " + h + " " + what); } else { failed++; System.out.println("FAIL " + h + " " + what); }
    }
}
