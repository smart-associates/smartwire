package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/**
 * Live proof for #507: computed and stored FLOAT4 and FLOAT8 NaN and
 * infinities read as Float and Double values. Env as Escape400E2E.
 * Table SW507_T, dropped at the end.
 */
public class Float507E2E {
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
                try (ResultSet rs = s.executeQuery("SELECT 'NaN'::float4, 'Infinity'::float4, '-Infinity'::float4, 'NaN'::float8, 'Infinity'::float8")) {
                    rs.next();
                    check(l, "computed float4 NaN " + rs.getObject(1), Float.isNaN((Float) rs.getObject(1)));
                    check(l, "computed float4 inf " + rs.getObject(2), ((Float) rs.getObject(2)) == Float.POSITIVE_INFINITY);
                    check(l, "computed float4 -inf " + rs.getObject(3), ((Float) rs.getObject(3)) == Float.NEGATIVE_INFINITY);
                    check(l, "computed float8 NaN " + rs.getObject(4), Double.isNaN((Double) rs.getObject(4)));
                    check(l, "computed float8 inf " + rs.getObject(5), ((Double) rs.getObject(5)) == Double.POSITIVE_INFINITY);
                }
                try { s.execute("DROP TABLE SW507_T"); } catch (SQLException ignore) { /* absent */ }
                s.execute("CREATE TABLE SW507_T (R REAL)");
                try {
                    for (String v : new String[]{"'Infinity'", "'-Infinity'", "1.5"}) s.execute("INSERT INTO SW507_T VALUES (" + v + ")");
                    List<Float> got = new ArrayList<>();
                    try (ResultSet rs = s.executeQuery("SELECT R FROM SW507_T")) { while (rs.next()) got.add(rs.getFloat(1)); }
                    check(l, "stored REAL values " + got, got.size() == 3 && got.contains(Float.POSITIVE_INFINITY)
                        && got.contains(Float.NEGATIVE_INFINITY) && got.contains(1.5f));   // NPS refuses to store NaN in REAL
                    try (ResultSet rs = s.executeQuery("SELECT R * 2 FROM SW507_T")) {
                        int k = 0; while (rs.next()) { rs.getObject(1); k++; }
                        check(l, "computed R * 2 rows read " + k, k == 3);
                    }
                } finally { s.execute("DROP TABLE SW507_T"); }
            }
        }
        System.out.println("Float507E2E: " + passed + " passed, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }

    static void check(String l, String what, boolean ok) {
        System.out.println((ok ? "  ok  " : "  FAIL ") + l + " " + what);
        if (ok) passed++; else failed++;
    }
}
