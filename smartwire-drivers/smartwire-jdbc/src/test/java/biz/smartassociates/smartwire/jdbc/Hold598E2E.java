package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/**
 * Live proof for #598: holdability and result-set downgrades leave warnings;
 * closeOnCompletion closes the statement. Env as Escape400E2E. No table.
 */
public class Hold598E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        int n = 0;
        for (String h : hosts.split(",")) {
            String l = "appliance " + (++n);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/SWTEST?user=" + user, p)) {
                c.setHoldability(ResultSet.CLOSE_CURSORS_AT_COMMIT);   // #691: HOLD is the supported value
                check(l, "setHoldability(CLOSE) warning", c.getWarnings() != null && c.getHoldability() == ResultSet.HOLD_CURSORS_OVER_COMMIT);
                c.clearWarnings();
                try (PreparedStatement ps = c.prepareStatement("SELECT 1", ResultSet.TYPE_SCROLL_SENSITIVE, ResultSet.CONCUR_UPDATABLE)) {
                    check(l, "prepareStatement downgrade warning", c.getWarnings() != null);
                }
                check(l, "getResultSetHoldability = 1", c.getMetaData().getResultSetHoldability() == ResultSet.HOLD_CURSORS_OVER_COMMIT);
                Statement s = c.createStatement();
                s.closeOnCompletion();
                s.executeQuery("SELECT 1").close();
                check(l, "closeOnCompletion closed the statement", s.isClosed());
            }
        }
        System.out.println("Hold598E2E: " + passed + " passed, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }

    static void check(String l, String what, boolean ok) {
        System.out.println((ok ? "  ok  " : "  FAIL ") + l + " " + what);
        if (ok) passed++; else failed++;
    }
}
