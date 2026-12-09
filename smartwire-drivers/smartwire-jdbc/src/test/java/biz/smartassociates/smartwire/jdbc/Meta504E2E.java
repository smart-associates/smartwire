package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/**
 * Live proof for #504: REMARKS of getTables and getColumns, COLUMN_DEF of
 * getColumns. Env as Escape400E2E. Objects SW504_T and SW504_V, dropped at the end.
 */
public class Meta504E2E {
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
                try { s.execute("DROP VIEW SW504_V"); } catch (SQLException ignore) { /* absent */ }
                try { s.execute("DROP TABLE SW504_T"); } catch (SQLException ignore) { /* absent */ }
                s.execute("CREATE TABLE SW504_T (ID INTEGER NOT NULL DEFAULT 7, V1 VARCHAR(20) DEFAULT 'zz', PRIMARY KEY(ID))");
                try {
                    s.execute("COMMENT ON TABLE SW504_T IS 'table remark'");
                    s.execute("COMMENT ON COLUMN SW504_T.V1 IS 'col remark'");
                    s.execute("CREATE VIEW SW504_V AS SELECT * FROM SW504_T");
                    s.execute("COMMENT ON VIEW SW504_V IS 'view remark'");
                    DatabaseMetaData md = c.getMetaData();
                    Map<String, String> rem = new HashMap<>();
                    try (ResultSet rs = md.getTables("SWTEST", null, "SW504_%", null)) {
                        while (rs.next()) rem.put(rs.getString("TABLE_NAME"), rs.getString("REMARKS"));
                    }
                    check(l, "table REMARKS " + rem.get("SW504_T"), "table remark".equals(rem.get("SW504_T")));
                    check(l, "view REMARKS " + rem.get("SW504_V"), "view remark".equals(rem.get("SW504_V")));
                    try (ResultSet rs = md.getColumns("SWTEST", null, "SW504_T", null)) {
                        rs.next();
                        check(l, "ID COLUMN_DEF " + rs.getString("COLUMN_DEF"), "7".equals(rs.getString("COLUMN_DEF")));
                        rs.next();
                        check(l, "V1 REMARKS " + rs.getString("REMARKS"), "col remark".equals(rs.getString("REMARKS")));
                        String d = rs.getString("COLUMN_DEF");
                        check(l, "V1 COLUMN_DEF " + d, d != null && d.startsWith("'zz'"));
                    }
                    // A null catalog takes the all-database path (#142).
                    try (ResultSet rs = md.getTables(null, null, "SW504_T", null)) {
                        check(l, "null catalog REMARKS", rs.next() && "table remark".equals(rs.getString("REMARKS")));
                    }
                } finally {
                    try { s.execute("DROP VIEW SW504_V"); } catch (SQLException ignore) { /* absent */ }
                    s.execute("DROP TABLE SW504_T");
                }
            }
        }
        System.out.println("Meta504E2E: " + passed + " passed, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }

    static void check(String l, String what, boolean ok) {
        System.out.println((ok ? "  ok  " : "  FAIL ") + l + " " + what);
        if (ok) passed++; else failed++;
    }
}
