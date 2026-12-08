package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/**
 * Live proof for #357: the binary row decoder gives the server text for
 * INTERVAL, DATE, TIMESTAMP and NCHAR, and getDate/getTimestamp refuse a BC
 * value. Each value is stored in table SW357_T (dropped at the end) so the
 * rows come back as dbos tuples; V::VARCHAR(100) is the server text.
 * Env: SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD, _DB (default SWTEST).
 */
public class Decode357E2E {
    static int failed, passed;
    static final String[][] CASES = {
        {"INTERVAL", "'-04:05:06'"}, {"INTERVAL", "'-0.5 seconds'"}, {"INTERVAL", "'-1 day -02:00:00'"},
        {"INTERVAL", "'1 day'"}, {"INTERVAL", "'3 days 04:00:00'"}, {"INTERVAL", "'1 year 2 months'"},
        {"INTERVAL", "'-1 year'"}, {"INTERVAL", "'2 years 1 month 3 days 00:00:01'"}, {"INTERVAL", "'0 seconds'"},
        {"INTERVAL", "'04:05:06.25'"},
        {"DATE", "'0001-01-01 BC'"}, {"DATE", "'0044-03-15 BC'"}, {"DATE", "'0001-01-01'"}, {"DATE", "'2024-02-29'"},
        {"TIMESTAMP", "'0044-03-15 10:00:00 BC'"}, {"TIMESTAMP", "'2024-06-01 12:34:56.789'"},
        {"NCHAR(10)", "'abc'"}, {"NCHAR(10)", "''"}, {"NCHAR(40)", "'ab'"}, {"NCHAR(5)", "'\u00e4\u00f6\u00fc'"}, {"NCHAR(4)", "'\uD83D\uDE00a'"},
    };

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "appliance " + (++n);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user, p)) {
                for (String[] cs : CASES) {
                    exec(c, "DROP TABLE SW357_T IF EXISTS");
                    try {
                        exec(c, "CREATE TABLE SW357_T (V " + cs[0] + ")");
                        exec(c, "INSERT INTO SW357_T VALUES (" + cs[1] + ")");
                        try (Statement s = c.createStatement(); ResultSet rs = s.executeQuery("SELECT V, V::" + (cs[0].startsWith("NCHAR") ? "NVARCHAR" : "VARCHAR") + "(100) FROM SW357_T")) {
                            rs.next();
                            String got = rs.getString(1), want = rs.getString(2);
                            // The server's ::VARCHAR of a BC timestamp drops ":00" seconds
                            // ("0044-03-15 10:00 BC"); the driver keeps hh:mm:ss as for AD.
                            String exp = want.equals("0044-03-15 10:00 BC") ? "0044-03-15 10:00:00 BC" : want;
                            check(label, cs[0] + " " + cs[1] + " -> [" + got + "] server [" + want + "]", exp.equals(got));
                            if (want.endsWith(" BC")) {
                                check(label, cs[0] + " " + cs[1] + " getDate refuses BC (22007)", throws22007(() -> rs.getDate(1)));
                                check(label, cs[0] + " " + cs[1] + " getTimestamp refuses BC (22007)", throws22007(() -> rs.getTimestamp(1)));
                                check(label, cs[0] + " " + cs[1] + " getObject refuses BC (22007)", throws22007(() -> rs.getObject(1)));
                            }
                        }
                    } finally { exec(c, "DROP TABLE SW357_T IF EXISTS"); }
                }
            } catch (Exception e) { failed++; System.out.println("FAIL " + label + ": " + e); }
        }
        System.out.println("Decode357E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }

    interface Get { Object get() throws SQLException; }
    static boolean throws22007(Get g) {
        try { Object o = g.get(); System.out.println("    returned " + o); return false; }
        catch (SQLException e) { return "22007".equals(e.getSQLState()); }
    }
    static void exec(Connection c, String s) throws SQLException { try (Statement st = c.createStatement()) { st.execute(s); } }
    static void check(String h, String what, boolean ok) {
        if (ok) { passed++; System.out.println("  ok  " + h + " " + what); } else { failed++; System.out.println("FAIL " + h + " " + what); }
    }
}
