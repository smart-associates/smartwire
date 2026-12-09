package biz.smartassociates.smartwire.jdbc;

import java.io.StringReader;
import java.sql.*;
import java.util.*;

/**
 * Live proof for #479: the N setters write NVARCHAR values that read back
 * equal; RETURN_GENERATED_KEYS fails before the INSERT runs. Env as
 * Escape400E2E. Table SW479_N, dropped at the end.
 */
public class NString479E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        int n = 0;
        String v = "a😀bé";
        for (String h : hosts.split(",")) {
            String l = "appliance " + (++n);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/SWTEST?user=" + user, p);
                 Statement s = c.createStatement()) {
                try { s.execute("DROP TABLE SW479_N"); } catch (SQLException ignore) { /* absent */ }
                s.execute("CREATE TABLE SW479_N (ID INT, V NVARCHAR(10))");
                try {
                    try (PreparedStatement ps = c.prepareStatement("INSERT INTO SW479_N VALUES (?, ?)")) {
                        ps.setInt(1, 1); ps.setNString(2, v); ps.executeUpdate();
                        ps.setInt(1, 2); ps.setNCharacterStream(2, new StringReader(v)); ps.executeUpdate();
                        ps.setInt(1, 3); ps.setNClob(2, new StringReader(v), v.length()); ps.executeUpdate();
                    }
                    try (ResultSet rs = s.executeQuery("SELECT ID, V FROM SW479_N ORDER BY ID")) {
                        int k = 0;
                        while (rs.next()) { k++; check(l, "row " + rs.getInt(1) + " reads back equal", v.equals(rs.getString(2))); }
                        check(l, "3 rows", k == 3);
                    }
                    try {
                        c.prepareStatement("INSERT INTO SW479_N VALUES (9, 'k')", Statement.RETURN_GENERATED_KEYS);
                        check(l, "RETURN_GENERATED_KEYS refused", false);
                    } catch (SQLFeatureNotSupportedException e) { check(l, "RETURN_GENERATED_KEYS refused: " + e.getSQLState(), true); }
                    try (ResultSet rs = s.executeQuery("SELECT COUNT(*) FROM SW479_N WHERE ID = 9")) {
                        rs.next(); check(l, "no row written by the refused prepare", rs.getInt(1) == 0);
                    }
                } finally { s.execute("DROP TABLE SW479_N"); }
            }
        }
        System.out.println("NString479E2E: " + passed + " passed, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }

    static void check(String l, String what, boolean ok) {
        System.out.println((ok ? "  ok  " : "  FAIL ") + l + " " + what);
        if (ok) passed++; else failed++;
    }
}
