package biz.smartassociates.smartwire.jdbc;

import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.SQLTimeoutException;
import java.sql.Statement;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Properties;

/**
 * Live checks for session settings (#102, docs/session-settings.md section 8).
 *
 * Runs only when SMARTWIRE_LIVE_HOSTS is set (comma-separated appliances).
 * The other inputs come from the environment too, so no lab name is in the
 * repository:
 *   SMARTWIRE_LIVE_USER      database user (required)
 *   SMARTWIRE_LIVE_DATABASE  database (default SYSTEM)
 *   SMARTWIRE_LIVE_EXTRA     extra URL keys, for example "kerberos=true"
 * The login uses the ambient Kerberos ticket; no password is read.
 *
 * Per appliance: every active set row of the catalog is applied and read back
 * with SHOW (NPS answers SHOW with a NOTICE "X is Y"), a priority above the
 * user limit fails the connection with the server error, and query_timeout=2
 * cancels a long query after about 2 s, after which SELECT 1 works on the
 * same connection.
 */
public class SessionSettingsE2E {

    static final String LONG_QUERY =
        "SELECT count(*) FROM _v_obj_relation a, _v_obj_relation b, _v_obj_relation c, _v_obj_relation d";

    static int failures;

    public static void main(String[] args) throws Exception {
        String hosts = System.getenv("SMARTWIRE_LIVE_HOSTS");
        if (hosts == null || hosts.isEmpty()) {
            System.out.println("SKIP SessionSettingsE2E: set SMARTWIRE_LIVE_HOSTS to run it");
            System.exit(2);
        }
        String user = System.getenv("SMARTWIRE_LIVE_USER");
        if (user == null || user.isEmpty()) {
            System.out.println("FAIL: set SMARTWIRE_LIVE_USER");
            System.exit(1);
        }
        String db = env("SMARTWIRE_LIVE_DATABASE", "SYSTEM");
        String extra = env("SMARTWIRE_LIVE_EXTRA", "");
        Class.forName("biz.smartassociates.smartwire.jdbc.SmartWireDriver");
        for (String h : hosts.split(",")) {
            String url = "jdbc:smartwire://" + h.trim() + ":5480/" + db + "?user=" + user
                + (extra.isEmpty() ? "" : "&" + extra);
            System.out.println("=== " + h.trim());
            try {
                applyAndShow(url);
                badPriority(url);
                timeout(url);
            } catch (Exception e) {
                fail("unexpected " + e);
                e.printStackTrace(System.out);
            }
        }
        System.out.println(failures == 0 ? "SessionSettingsE2E OK" : "SessionSettingsE2E FAILED: " + failures);
        System.exit(failures == 0 ? 0 : 1);
    }

    /** Every active set row: choose a value that differs from the default,
     *  connect with all of them, and SHOW each back. */
    static void applyAndShow(String url) throws Exception {
        SessionSettings.Catalog cat = SessionSettings.loadCatalog(System.getenv());
        Map<String, String> defaults = new HashMap<>();
        try (Connection c = DriverManager.getConnection(url)) {
            for (SessionSettings.Row r : cat.rows)
                if (r.isActive && r.apply.equals("set") && r.show != null) defaults.put(r.name, show(c, r.show));
        }
        Properties p = new Properties();
        Map<String, String> want = new HashMap<>();
        List<String> applied = new ArrayList<>();
        for (SessionSettings.Row r : cat.rows) {
            if (!r.isActive || !r.apply.equals("set")) continue;
            String v = testValue(r, defaults.get(r.name));
            p.setProperty("session." + r.name, v);
            want.put(r.name, v);
            applied.add(r.name);
        }
        try (Connection c = DriverManager.getConnection(url, p)) {
            for (SessionSettings.Row r : cat.rows) {
                if (!want.containsKey(r.name)) continue;
                if (r.show == null) { System.out.println("  applied " + r.name + " = " + want.get(r.name) + " (no SHOW in the catalog)"); continue; }
                String got = show(c, r.show);
                boolean ok = matches(r, want.get(r.name), got);
                System.out.println("  " + (ok ? "OK  " : "FAIL") + " " + r.name + " = " + want.get(r.name)
                    + "  default [" + defaults.get(r.name) + "]  SHOW [" + got + "]");
                if (!ok) failures++;
            }
        }
        System.out.println("  applied " + applied.size() + " set rows");
    }

    static String testValue(SessionSettings.Row r, String def) {
        String d = def == null ? "" : def.toLowerCase(Locale.ROOT);
        switch (r.type) {
            case "timezone": return "Europe/Warsaw";
            case "string": return "SW live " + r.name + " it's";
            case "enum": return r.allowed.get(0);
            case "bool": return d.endsWith(" on") ? "off" : "on";
            case "int": return r.min == null ? "9" : r.min.add(java.math.BigDecimal.valueOf(7)).toPlainString();
            case "number": return r.min == null ? "1500" : r.min.multiply(java.math.BigDecimal.valueOf(2)).toPlainString();
            default: throw new IllegalStateException(r.type);
        }
    }

    /** The NOTICE ends with "is <value>"; compare that tail with the value. */
    static boolean matches(SessionSettings.Row r, String want, String notice) {
        int at = notice.lastIndexOf(" is ");
        if (at < 0) return false;
        String got = notice.substring(at + 4).trim();
        switch (r.type) {
            case "bool": return got.equalsIgnoreCase(want);
            case "int": case "number":
                try { return new java.math.BigDecimal(got).compareTo(new java.math.BigDecimal(want)) == 0; }
                catch (NumberFormatException e) { return false; }
            default: return got.equals(want) || got.equals("'" + want + "'");
        }
    }

    static String show(Connection c, String what) throws SQLException {
        try (Statement s = c.createStatement()) {
            s.execute("SHOW " + what);
        }
        List<String> n = c.unwrap(SmartWireConnection.class).wire().lastNotices;
        return n.isEmpty() ? "" : n.get(n.size() - 1);
    }

    /** A priority above the user limit must fail the connection with the server error. */
    static void badPriority(String url) {
        Properties p = new Properties();
        p.setProperty("session.priority", "CRITICAL");
        try (Connection c = DriverManager.getConnection(url, p)) {
            fail("priority CRITICAL connected; expected the server to refuse it");
        } catch (SQLException e) {
            String m = e.getMessage();
            boolean ok = m.contains("session setting 'priority'") && m.contains("connection property session.priority")
                && m.contains("query error:");
            System.out.println("  " + (ok ? "OK  " : "FAIL") + " bad priority: " + m);
            if (!ok) failures++;
        }
    }

    static void timeout(String url) throws Exception {
        Properties p = new Properties();
        p.setProperty("session.query_timeout", "2");
        try (Connection c = DriverManager.getConnection(url, p); Statement s = c.createStatement()) {
            check(s.getQueryTimeout() == 2, "getQueryTimeout gives the session default 2");
            long t0 = System.nanoTime();
            try {
                s.executeQuery(LONG_QUERY);
                fail("the long query finished; expected a timeout");
            } catch (SQLTimeoutException e) {
                double sec = (System.nanoTime() - t0) / 1e9;
                boolean ok = sec >= 1.9 && sec < 10 && e.getMessage().contains("query timeout of 2 s expired");
                System.out.printf("  %s timeout after %.2f s: %s%n", ok ? "OK  " : "FAIL", sec, e.getMessage());
                if (!ok) failures++;
            }
            try (ResultSet rs = s.executeQuery("SELECT 1")) {
                check(rs.next() && "1".equals(rs.getString(1)), "SELECT 1 on the same connection after the timeout");
            }
            // A per-statement value replaces the session default; 0 = no limit.
            s.setQueryTimeout(0);
            check(s.getQueryTimeout() == 0, "setQueryTimeout(0) replaces the default");
            // cancel() with no statement running sends nothing and does not fail.
            s.cancel();
            try (ResultSet rs = s.executeQuery("SELECT 2")) {
                check(rs.next() && "2".equals(rs.getString(1)), "idle cancel() does not hit the next statement");
            }
            // An explicit cancel() from another thread while the long query runs.
            Thread t = new Thread(() -> {
                try { Thread.sleep(1500); s.cancel(); } catch (Exception e) { System.out.println("  cancel thread: " + e); }
            });
            t.start();
            long t1 = System.nanoTime();
            try {
                s.executeQuery(LONG_QUERY);
                fail("the long query finished; expected cancel() to stop it");
            } catch (SQLException e) {
                double sec = (System.nanoTime() - t1) / 1e9;
                boolean ok = !(e instanceof SQLTimeoutException) && sec < 10;
                System.out.printf("  %s cancel() after %.2f s: %s%n", ok ? "OK  " : "FAIL", sec, e.getMessage());
                if (!ok) failures++;
            }
            t.join();
            try (ResultSet rs = s.executeQuery("SELECT 1")) {
                check(rs.next(), "SELECT 1 on the same connection after cancel()");
            }
        }
    }

    static void check(boolean ok, String what) {
        System.out.println("  " + (ok ? "OK  " : "FAIL") + " " + what);
        if (!ok) failures++;
    }

    static void fail(String what) { System.out.println("  FAIL " + what); failures++; }

    static String env(String k, String d) { String v = System.getenv(k); return v == null || v.isEmpty() ? d : v; }
}
