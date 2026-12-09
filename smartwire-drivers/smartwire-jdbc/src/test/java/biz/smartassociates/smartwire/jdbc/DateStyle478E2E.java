package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.Optional;
import java.util.Properties;

/**
 * Live proof for #478 on each appliance (SMARTWIRE_TEST_HOSTS, _USER,
 * _PASSWORD, _DB default SWTEST): SET DATESTYLE TO 'GERMAN' and RESET
 * DATESTYLE are refused with 0A000; SET DATESTYLE TO 'ISO' runs; getDate and
 * getTimestamp still read after each. Exit 0 passed, 1 failed, 2 env missing.
 */
public class DateStyle478E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER and _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "appliance " + (++n);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user, p);
                 Statement s = c.createStatement()) {
                for (String q : new String[]{"SET DATESTYLE TO 'GERMAN'", "RESET DATESTYLE"}) {
                    try { s.execute(q); check(label + ": " + q + " refused", false); }
                    catch (SQLException e) { check(label + ": " + q + " refused with 0A000", "0A000".equals(e.getSQLState())); }
                    dates(label + " after " + q, s);
                }
                s.execute("SET DATESTYLE TO 'ISO'");
                check(label + ": SET DATESTYLE TO 'ISO' runs", true);
                dates(label + " after ISO", s);
            }
        }
        System.out.println(failed == 0 ? "PASS DateStyle478E2E: " + passed + " checks" : "FAIL DateStyle478E2E: " + failed + " failed");
        System.exit(failed == 0 ? 0 : 1);
    }

    static void dates(String label, Statement s) throws SQLException {
        try (ResultSet r = s.executeQuery("SELECT '2024-06-13'::DATE, '2024-06-13 12:34:56'::TIMESTAMP")) {
            r.next();
            check(label + ": getDate", Date.valueOf("2024-06-13").equals(r.getDate(1)));
            check(label + ": getTimestamp", Timestamp.valueOf("2024-06-13 12:34:56").equals(r.getTimestamp(2)));
        }
    }

    static void check(String what, boolean ok) {
        if (ok) { passed++; System.out.println("ok   " + what); } else { failed++; System.out.println("FAIL " + what); }
    }
}
