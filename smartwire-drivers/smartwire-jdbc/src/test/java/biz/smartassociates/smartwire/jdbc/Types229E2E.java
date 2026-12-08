package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.Optional;
import java.util.Properties;

/**
 * Live proof for #229: result column types, getObject classes and
 * getBoolean, for literals (the 'D' row path) and a table scan (the DBOS
 * tuple path), on a real NPS.
 *
 *   SMARTWIRE_TEST_HOSTS     comma-separated appliances
 *   SMARTWIRE_TEST_USER      NPS user
 *   SMARTWIRE_TEST_PASSWORD  password
 *   SMARTWIRE_TEST_DB        a database where the user may CREATE TABLE (default SWTEST)
 *
 * Table SW229_T, dropped at the end.
 * Exit: 0 all passed, 1 a check failed, 2 a variable is missing.
 */
public class Types229E2E {
    static int failed, passed;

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
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user, p)) {
                exec(c, "DROP TABLE SW229_T IF EXISTS");
                try {
                    exec(c, "CREATE TABLE SW229_T (b1 BYTEINT, ts TIMESTAMP, iv INTERVAL, tz TIME WITH TIME ZONE, dt DATE, tm TIME)");
                    exec(c, "INSERT INTO SW229_T VALUES (-7, '2020-01-02 03:04:05.123456', '1 day 02:03:04', '03:04:05+01',"
                        + " '2020-01-02', '03:04:05.123456')");
                    check(h, "literals", c, "SELECT -7::byteint, '2020-01-02 03:04:05.123456'::timestamp, '1 day 02:03:04'::interval,"
                        + " '03:04:05+01'::timetz, '2020-01-02'::date, '03:04:05.123456'::time");
                    check(h, "table scan", c, "SELECT b1, ts, iv, tz, dt, tm FROM SW229_T");
                    // getColumns and ResultSetMetaData agree on TIMESTAMP (#228 and #229 together).
                    try (ResultSet rs = c.getMetaData().getColumns(db, null, "SW229_T", "TS");
                         Statement s = c.createStatement(); ResultSet r2 = s.executeQuery("SELECT ts FROM SW229_T")) {
                        rs.next();
                        ok(h, "TIMESTAMP: getColumns and ResultSetMetaData agree",
                            rs.getInt("DATA_TYPE") == Types.TIMESTAMP && r2.getMetaData().getColumnType(1) == Types.TIMESTAMP,
                            rs.getInt("DATA_TYPE") + " / " + r2.getMetaData().getColumnType(1));
                    }
                    booleans(h, c);
                } finally {
                    exec(c, "DROP TABLE SW229_T IF EXISTS");
                }
            } catch (Exception e) {
                fail(h(label), "connection or unexpected error: " + e);
                e.printStackTrace(System.out);
            }
        }
        System.out.println("Types229E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }

    static String h(String s) { return s; }

    static void check(String h, String path, Connection c, String sql) throws SQLException {
        // {JDBC type, class, value}
        Object[][] want = {
            {Types.TINYINT, "java.lang.Integer", -7},
            {Types.TIMESTAMP, "java.sql.Timestamp", Timestamp.valueOf("2020-01-02 03:04:05.123456")},
            {Types.OTHER, "java.lang.String", null},
            {Types.TIME_WITH_TIMEZONE, "java.time.OffsetTime", java.time.OffsetTime.parse("03:04:05+01:00")},
            {Types.DATE, "java.sql.Date", Date.valueOf("2020-01-02")},
            {Types.TIME, "java.sql.Time", new Time(Time.valueOf("03:04:05").getTime() + 123)},
        };
        try (Statement s = c.createStatement(); ResultSet rs = s.executeQuery(sql)) {
            ResultSetMetaData md = rs.getMetaData();
            rs.next();
            for (int i = 0; i < want.length; i++) {
                int col = i + 1;
                Object o = rs.getObject(col);
                boolean typeOk = md.getColumnType(col) == (Integer) want[i][0] && want[i][1].equals(md.getColumnClassName(col));
                boolean classOk = o != null && o.getClass().getName().equals(md.getColumnClassName(col));
                boolean valueOk = want[i][2] == null ? o instanceof String && ((String) o).contains("02:03:04") : want[i][2].equals(o);
                ok(h, path + " column " + col + " (" + md.getColumnTypeName(col) + ")", typeOk && classOk && valueOk,
                    md.getColumnType(col) + " " + md.getColumnClassName(col) + " " + (o == null ? "null" : o.getClass().getName() + ":" + o));
            }
        }
    }

    static void booleans(String h, Connection c) throws SQLException {
        try (Statement s = c.createStatement(); ResultSet rs = s.executeQuery("SELECT true, false, 'yes'::varchar(5), 'nonsense'::varchar(10)")) {
            rs.next();
            ok(h, "getBoolean of BOOL true and false", rs.getBoolean(1) && !rs.getBoolean(2), "");
            ok(h, "getBoolean('yes') is true", rs.getBoolean(3), "false");
            try { boolean b = rs.getBoolean(4); fail(h, "getBoolean('nonsense') returned " + b); }
            catch (SQLException e) { ok(h, "getBoolean('nonsense') throws 22018", "22018".equals(e.getSQLState()), e.getSQLState()); }
        }
    }

    static void exec(Connection c, String sql) throws SQLException { try (Statement s = c.createStatement()) { s.execute(sql); } }

    static void ok(String h, String what, boolean good, String detail) {
        if (good) { passed++; System.out.println("  [ok]   [" + h + "] " + what); }
        else fail(h, what + ": " + detail);
    }

    static void fail(String h, String what) { failed++; System.out.println("  [FAIL] [" + h + "] " + what); }
}
