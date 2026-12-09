package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.Optional;
import java.util.Properties;

/**
 * Live proof for #465 on NPS 11.2 ONLY (SMARTWIRE_TEST_HOSTS must name only
 * 11.2 appliances: a cancel test on NPS 7.2 risks a restart, #188).
 * A scan of SW465_N (128 rows, 5-way join) with setQueryTimeout(1) gives
 * SQLTimeoutException 57014; the same scan with cancel() after 1 s gives
 * 57014; the next query returns its value. Table dropped at the end.
 */
public class Cancel465E2E {
    static int failed, passed;
    static final String SCAN = "SELECT count(*) FROM SW465_N a, SW465_N b, SW465_N c, SW465_N d, SW465_N e"
        + " WHERE a.i+b.i+c.i+d.i+e.i > -1";

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS (11.2 only), _USER and _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        for (String h : hosts.split(",")) {
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user, p);
                 Statement s = c.createStatement()) {
                String v = c.getMetaData().getDatabaseProductVersion();
                if (!v.contains("Release 11")) { System.out.println("SKIP: not NPS 11 (#188)"); continue; }
                s.execute("DROP TABLE SW465_N IF EXISTS");
                s.execute("CREATE TABLE SW465_N (i INT)");
                s.execute("INSERT INTO SW465_N SELECT 1 FROM _v_dual");
                for (int k = 0; k < 7; k++) s.execute("INSERT INTO SW465_N SELECT i FROM SW465_N");   // 128 rows
                try (Statement t = c.createStatement()) {
                    t.setQueryTimeout(1);
                    t.executeQuery(SCAN);
                    check("timeout: an error", false);
                } catch (SQLTimeoutException e) {
                    check("timeout: SQLTimeoutException 57014 (" + e.getMessage() + ")", "57014".equals(e.getSQLState()));
                } catch (SQLException e) {
                    check("timeout: got " + e.getClass().getSimpleName() + " [" + e.getSQLState() + "] " + e.getMessage(), false);
                }
                Statement t = c.createStatement();
                Thread th = new Thread(() -> { try { Thread.sleep(1000); t.cancel(); } catch (Exception e) { System.out.println("cancel: " + e); } });
                th.start();
                try { t.executeQuery(SCAN); check("cancel: an error", false); }
                catch (SQLException e) {
                    check("cancel: 57014, not a timeout (" + e.getSQLState() + " " + e.getMessage() + ")",
                        "57014".equals(e.getSQLState()) && !(e instanceof SQLTimeoutException));
                }
                th.join();
                t.close();
                try (ResultSet r = s.executeQuery("SELECT 42")) { r.next(); check("the next query returns 42", r.getInt(1) == 42); }
                s.execute("DROP TABLE SW465_N");
            }
        }
        System.out.println(failed == 0 ? "PASS Cancel465E2E: " + passed + " checks" : "FAIL Cancel465E2E: " + failed + " failed");
        System.exit(failed == 0 ? 0 : 1);
    }

    static void check(String what, boolean ok) {
        if (ok) { passed++; System.out.println("ok   " + what); } else { failed++; System.out.println("FAIL " + what); }
    }
}
