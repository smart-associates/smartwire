package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/**
 * Live proof for #544: literal and NULL columns of a SELECT with FROM are
 * VARCHAR; INTERVAL has a size. Env as Escape400E2E. Table SW544_T, dropped at the end.
 */
public class Types544E2E {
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
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/SWTEST?user=" + user, p);
                 Statement s = c.createStatement()) {
                try { s.execute("DROP TABLE SW544_T"); } catch (SQLException ignore) { /* absent */ }
                s.execute("CREATE TABLE SW544_T (ID INT, IV INTERVAL)");
                try {
                    s.execute("INSERT INTO SW544_T VALUES (1, '1 day')");
                    for (String q : new String[]{"SELECT id, 'lit' AS l, NULL AS z, iv FROM SW544_T", "SELECT id, 'lit' AS l, NULL AS z, iv FROM SW544_T WHERE 1=0"}) {
                        try (ResultSet rs = s.executeQuery(q)) {
                            ResultSetMetaData m = rs.getMetaData();
                            check(l, q + ": L " + m.getColumnType(2) + " " + m.getColumnTypeName(2) + " prec " + m.getPrecision(2),
                                m.getColumnType(2) == Types.VARCHAR && (q.contains("1=0") || m.getPrecision(2) == 3));
                            check(l, q + ": Z " + m.getColumnType(3), m.getColumnType(3) == Types.VARCHAR);
                            check(l, q + ": IV display " + m.getColumnDisplaySize(4), m.getColumnDisplaySize(4) > 0);
                            if (rs.next()) check(l, "L value is a String", "lit".equals(rs.getObject(2)));
                        }
                    }
                } finally { s.execute("DROP TABLE SW544_T"); }
            }
        }
        System.out.println("Types544E2E: " + passed + " passed, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }

    static void check(String l, String what, boolean ok) {
        System.out.println((ok ? "  ok  " : "  FAIL ") + l + " " + what);
        if (ok) passed++; else failed++;
    }
}
