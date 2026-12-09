package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/**
 * Live proof for #358: setTime keeps milliseconds, setDouble is DOUBLE
 * PRECISION in an expression, setObject honours targetSqlType, and a double
 * into a NUMERIC column keeps its value. Table SW358_T, dropped at the end.
 * Env: SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD, _DB (default SWTEST).
 */
public class Bind358E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        int n = 0;
        for (String h : hosts.split(",")) {
            String L = "appliance " + (++n);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user, p)) {
                exec(c, "DROP TABLE SW358_T IF EXISTS");
                try {
                    exec(c, "CREATE TABLE SW358_T (T TIME, N NUMERIC(20,6), D DOUBLE PRECISION)");
                    try (PreparedStatement ps = c.prepareStatement("INSERT INTO SW358_T VALUES (?, ?, ?)")) {
                        ps.setTime(1, new Time(Time.valueOf("10:11:12").getTime() + 345));
                        ps.setDouble(2, 123.456);
                        ps.setDouble(3, 0.1);
                        ps.executeUpdate();
                    }
                    try (Statement s = c.createStatement(); ResultSet rs = s.executeQuery("SELECT T::VARCHAR(30), N::VARCHAR(40), D FROM SW358_T")) {
                        rs.next();
                        eq(L, "setTime keeps ms", "10:11:12.345", rs.getString(1));
                        eq(L, "setDouble into NUMERIC(20,6)", "123.456000", rs.getString(2));
                        eq(L, "setDouble into DOUBLE", 0.1, rs.getDouble(3));
                    }
                    try (PreparedStatement ps = c.prepareStatement("SELECT ? / 3")) {
                        ps.setDouble(1, 1.0);
                        try (ResultSet rs = ps.executeQuery()) {
                            rs.next();
                            String tn = rs.getMetaData().getColumnTypeName(1).toUpperCase();
                            check(L, "SELECT ?/3 type " + tn, tn.equals("FLOAT8") || tn.startsWith("DOUBLE"));
                            // A computed float8 comes back as server text with 15
                            // significant digits, so compare with that tolerance.
                            double v = rs.getDouble(1);
                            check(L, "SELECT ?/3 value " + v + " is not NUMERIC 0.333333", Math.abs(v - 1.0 / 3) < 1e-13);
                        }
                    }
                    obj(c, L, "42", Types.INTEGER, "INT", "42");
                    obj(c, L, java.time.LocalDateTime.of(2024, 6, 1, 12, 0), Types.TIMESTAMP, "TIMESTAMP", "2024-06-01 12:00:00");
                    obj(c, L, "2024-02-29", Types.DATE, "DATE", "2024-02-29");
                    obj(c, L, "1.50", Types.NUMERIC, "NUMERIC", "1.5");   // NPS prints the constant 1.50 as 1.5
                    obj(c, L, 7, Types.VARCHAR, "CHARACTER VARYING", "7");   // #506: the DDL name
                } finally { exec(c, "DROP TABLE SW358_T IF EXISTS"); }
            } catch (Exception e) { failed++; System.out.println("FAIL " + L + ": " + e); }
        }
        System.out.println("Bind358E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }

    static void obj(Connection c, String L, Object x, int type, String wantType, String wantText) throws SQLException {
        try (PreparedStatement ps = c.prepareStatement("SELECT ?")) {
            ps.setObject(1, x, type);
            try (ResultSet rs = ps.executeQuery()) {
                rs.next();
                String tn = rs.getMetaData().getColumnTypeName(1).toUpperCase();
                check(L, "setObject(" + x + ", " + type + ") type " + tn, tn.startsWith(wantType));
                eq(L, "setObject(" + x + ", " + type + ") value", wantText, rs.getString(1));
            }
        }
    }
    static void exec(Connection c, String s) throws SQLException { try (Statement st = c.createStatement()) { st.execute(s); } }
    static void eq(String h, String what, Object want, Object got) { check(h, what + " -> " + got, Objects.equals(want, got)); }
    static void check(String h, String what, boolean ok) {
        if (ok) { passed++; System.out.println("  ok  " + h + " " + what); } else { failed++; System.out.println("FAIL " + h + " " + what); }
    }
}
