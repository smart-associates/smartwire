package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.Optional;
import java.util.Properties;

/**
 * Live proof for #281: ResultSetMetaData precision, scale and display size of
 * a query result match the declared column types, on each appliance (the
 * typmod header differs: 16 on NPS 11.2, 12 on NPS 7.2). Also checks that
 * getPrecision equals the COLUMN_SIZE of DatabaseMetaData.getColumns (#228)
 * for the same column, for a table scan, an empty result and a computed CAST.
 *
 *   SMARTWIRE_TEST_HOSTS     comma-separated appliances
 *   SMARTWIRE_TEST_USER      NPS user
 *   SMARTWIRE_TEST_PASSWORD  password
 *   SMARTWIRE_TEST_DB        a database where the user may CREATE TABLE (default SWTEST)
 *
 * Table SW281_T, dropped at the end. Exit: 0 all passed, 1 a check failed, 2 a variable is missing.
 */
public class Meta281E2E {
    static int failed, passed;

    // column, precision, scale, display size
    static final Object[][] WANT = {
        {"N1", 12, 3, 14}, {"N2", 38, 0, 39}, {"N3", 5, 5, 7},
        {"V", 20, 0, 20}, {"C", 7, 0, 7}, {"NC", 9, 0, 9}, {"NV", 11, 0, 11},
        {"TS", 26, 6, 26},
    };

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) {
            System.out.println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD");
            System.exit(2);
        }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "appliance " + (++n);   // never a lab host name in the output
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user, p);
                 Statement s = c.createStatement()) {
                s.execute("DROP TABLE SW281_T IF EXISTS");
                s.execute("CREATE TABLE SW281_T (N1 NUMERIC(12,3), N2 NUMERIC(38,0), N3 NUMERIC(5,5), V VARCHAR(20),"
                    + " C CHAR(7), NC NCHAR(9), NV NVARCHAR(11), TS TIMESTAMP)");
                try {
                    s.execute("INSERT INTO SW281_T VALUES (123456789.123, 1, 0.12345, 'v', 'c', 'n', 'nv', '2026-12-08 10:11:12.123456')");
                    check(label, "scan", s, "SELECT * FROM SW281_T");
                    check(label, "empty", s, "SELECT * FROM SW281_T WHERE 1 = 0");
                    try (ResultSet r = s.executeQuery("SELECT CAST(1.5 AS NUMERIC(9,2)) A, CAST('x' AS VARCHAR(5)) B,"
                            + " CAST('y' AS CHAR(3)) C, CAST('z' AS NCHAR(4)) D")) {
                        ResultSetMetaData m = r.getMetaData();
                        ok(label, "cast: NUMERIC(9,2)", m.getPrecision(1) == 9 && m.getScale(1) == 2, m.getPrecision(1) + "," + m.getScale(1));
                        ok(label, "cast: VARCHAR(5)", m.getPrecision(2) == 5, "" + m.getPrecision(2));
                        ok(label, "cast: CHAR(3)", m.getPrecision(3) == 3, "" + m.getPrecision(3));
                        ok(label, "cast: NCHAR(4)", m.getPrecision(4) == 4, "" + m.getPrecision(4));
                    }
                    // The same sizes as DatabaseMetaData.getColumns (#228).
                    try (ResultSet r = s.executeQuery("SELECT * FROM SW281_T");
                         ResultSet cols = c.getMetaData().getColumns(null, null, "SW281_T", null)) {
                        ResultSetMetaData m = r.getMetaData();
                        int seen = 0;
                        while (cols.next()) {
                            String name = cols.getString("COLUMN_NAME");
                            for (int i = 1; i <= m.getColumnCount(); i++) {
                                if (!m.getColumnName(i).equalsIgnoreCase(name)) continue;
                                seen++;
                                int size = cols.getInt("COLUMN_SIZE");
                                ok(label, "getColumns COLUMN_SIZE of " + name + " equals getPrecision", size == m.getPrecision(i),
                                    "getColumns " + size + ", getPrecision " + m.getPrecision(i));
                            }
                        }
                        ok(label, "getColumns: every column was compared", seen == WANT.length, "" + seen);
                    }
                } finally {
                    s.execute("DROP TABLE SW281_T IF EXISTS");
                }
            } catch (Exception e) {
                fail(label, "connection or unexpected error: " + e);
                e.printStackTrace(System.out);
            }
        }
        System.out.println("Meta281E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }

    static void check(String h, String what, Statement s, String sql) throws SQLException {
        try (ResultSet r = s.executeQuery(sql)) {
            ResultSetMetaData m = r.getMetaData();
            for (int i = 0; i < WANT.length; i++) {
                int c = i + 1;
                String name = (String) WANT[i][0];
                ok(h, what + ": " + name + " precision " + WANT[i][1], m.getPrecision(c) == (int) WANT[i][1], "" + m.getPrecision(c));
                ok(h, what + ": " + name + " scale " + WANT[i][2], m.getScale(c) == (int) WANT[i][2], "" + m.getScale(c));
                ok(h, what + ": " + name + " display size " + WANT[i][3], m.getColumnDisplaySize(c) == (int) WANT[i][3], "" + m.getColumnDisplaySize(c));
            }
        }
    }

    static void ok(String h, String what, boolean cond, String detail) {
        if (cond) { passed++; System.out.println("ok   [" + h + "] " + what); }
        else fail(h, what + ": " + detail);
    }
    static void fail(String h, String what) { failed++; System.out.println("FAIL [" + h + "] " + what); }
}
