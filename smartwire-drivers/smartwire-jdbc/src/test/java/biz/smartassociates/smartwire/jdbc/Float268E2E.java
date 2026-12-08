package biz.smartassociates.smartwire.jdbc;

import java.math.BigDecimal;
import java.sql.*;
import java.util.Optional;
import java.util.Properties;
import java.util.Random;

/**
 * Live proof for #268: PreparedStatement binds of extreme float4, float8 and
 * NUMERIC values (the SQL text path, batchExternalTable off) are stored and
 * read back exactly.
 *
 *   SMARTWIRE_TEST_HOSTS     comma-separated appliances
 *   SMARTWIRE_TEST_USER      NPS user
 *   SMARTWIRE_TEST_PASSWORD  password
 *   SMARTWIRE_TEST_DB        a database where the user may CREATE TABLE (default SWTEST)
 *
 * Table SW268_F, dropped at the end. A REAL denormal has no SQL text form
 * that NPS takes (measured "underflow"); the check expects that server
 * refusal, and the exact value in a DOUBLE PRECISION column.
 * Exit: 0 all passed, 1 a check failed, 2 a variable is missing.
 */
public class Float268E2E {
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
                exec(c, "DROP TABLE SW268_F IF EXISTS");
                exec(c, "CREATE TABLE SW268_F (id INT, f REAL, d DOUBLE PRECISION, n NUMERIC(38,30), n0 NUMERIC(38,0)) DISTRIBUTE ON RANDOM");
                try {
                    run(label, c);
                } finally {
                    exec(c, "DROP TABLE SW268_F IF EXISTS");
                }
            } catch (Exception e) {
                fail(label, "connection or unexpected error: " + e);
                e.printStackTrace(System.out);
            }
        }
        System.out.println("Float268E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }

    static int id;

    static void run(String h, Connection c) throws Exception {
        float[] fs = {Float.MAX_VALUE, -Float.MAX_VALUE, Float.MIN_NORMAL, -Float.MIN_NORMAL, 0.1f, -123.456f,
            16777217f, 1e-10f, 1.0E-37f, 9.999999E37f, 3.4028233E38f, 0f};
        for (float f : fs) {
            int k = put(c, "f", ps -> ps.setFloat(1, f));
            float got = getFloat(c, "f", k);
            check(h, "REAL " + f + " round-trips", Float.compare(got, f) == 0 || (f == 0f && got == 0f), "read " + got);
            // A comparison with the same bind finds the row.
            check(h, "REAL " + f + " WHERE f = ? finds it", count(c, "f", ps -> ps.setFloat(1, f)) >= 1, "no row");
        }
        // A REAL denormal: NPS refuses it in SQL text (server limitation); never a silent wrong value.
        for (float f : new float[]{Float.MIN_VALUE, -1.0E-40f}) {
            try { put(c, "f", ps -> ps.setFloat(1, f)); fail(h, "REAL denormal " + f + " was accepted: read " + getFloat(c, "f", id)); }
            catch (SQLException e) { check(h, "REAL denormal " + f + " is refused by the server", String.valueOf(e.getMessage()).contains("underflow"), e.getMessage()); }
            int k = put(c, "d", ps -> ps.setFloat(1, f));
            check(h, "float denormal " + f + " in DOUBLE PRECISION is exact", getDouble(c, "d", k) == (double) f, "read " + getDouble(c, "d", k));
        }
        // Float in DOUBLE PRECISION: a value that stays bare keeps its decimal text.
        int k0 = put(c, "d", ps -> ps.setFloat(1, 0.1f));
        check(h, "float 0.1 in DOUBLE PRECISION reads 0.1", getDouble(c, "d", k0) == 0.1, "read " + getDouble(c, "d", k0));
        int k1 = put(c, "d", ps -> ps.setFloat(1, Float.MAX_VALUE));
        check(h, "Float.MAX_VALUE in DOUBLE PRECISION is the exact float", getDouble(c, "d", k1) == (double) Float.MAX_VALUE, "read " + getDouble(c, "d", k1));

        double[] ds = {Double.MAX_VALUE, -Double.MAX_VALUE, Double.MIN_VALUE, -Double.MIN_VALUE, Double.MIN_NORMAL,
            -2.2250738585072014E-308, 1e-300, 1.2345678901234567E-30, 1.2345678901234567E-22, 1.2345678901234567E37,
            1.2345678901234567E38, 0.1, 1.0 / 3.0, 123456789.123456789, 0.0};
        for (double d : ds) {
            int k = put(c, "d", ps -> ps.setDouble(1, d));
            double got = getDouble(c, "d", k);
            check(h, "DOUBLE " + d + " round-trips", got == d, "read " + got);
            check(h, "DOUBLE " + d + " WHERE d = ? finds it", count(c, "d", ps -> ps.setDouble(1, d)) >= 1, "no row");
        }
        // A double into REAL: the conversion of the server, an honest overflow for Double.MAX_VALUE.
        try { put(c, "f", ps -> ps.setDouble(1, Double.MAX_VALUE)); fail(h, "Double.MAX_VALUE into REAL was accepted"); }
        catch (SQLException e) { check(h, "Double.MAX_VALUE into REAL is refused (overflow)", String.valueOf(e.getMessage()).contains("overflow"), e.getMessage()); }

        // Random sample (a fixed seed): 60 floats and 60 doubles over the whole exponent range.
        Random r = new Random(268);
        int bad = 0;
        for (int i = 0; i < 60; i++) {
            float f = Float.intBitsToFloat(r.nextInt());
            if (!Float.isFinite(f) || (f != 0f && Math.abs(f) < Float.MIN_NORMAL)) continue;
            int k = put(c, "f", ps -> ps.setFloat(1, f));
            float got = getFloat(c, "f", k);
            if (Float.compare(got, f) != 0) { bad++; fail(h, "random REAL " + f + " read " + got); }
        }
        for (int i = 0; i < 60; i++) {
            double d = Double.longBitsToDouble(r.nextLong());
            if (!Double.isFinite(d)) continue;
            int k = put(c, "d", ps -> ps.setDouble(1, d));
            double got = getDouble(c, "d", k);
            if (got != d) { bad++; fail(h, "random DOUBLE " + d + " read " + got); }
        }
        check(h, "random REAL and DOUBLE sample round-trips", bad == 0, bad + " differences");

        // BigDecimal: the E form reads exactly as NUMERIC.
        String[][] bds = {{"n", "1.2345678901234567890123E-7"}, {"n", "1E+3"}, {"n", "-0.000000000000000000000000000001"},
            {"n", "12345678.123456789012345678901234567890"}, {"n0", "1.2345678901234567890123456789E+33"}, {"n0", "99999999999999999999999999999999999999"}};
        for (String[] b : bds) {
            BigDecimal want = new BigDecimal(b[1]);
            int k = put(c, b[0], ps -> ps.setBigDecimal(1, want));
            BigDecimal got = getBig(c, b[0], k);
            check(h, "NUMERIC " + b[1] + " in " + b[0] + " is exact", got != null && got.compareTo(want) == 0, "read " + got);
        }
    }

    interface Binder { void bind(PreparedStatement ps) throws SQLException; }

    static int put(Connection c, String col, Binder b) throws SQLException {
        int k = ++id;
        try (PreparedStatement ps = c.prepareStatement("INSERT INTO SW268_F (" + col + ", id) VALUES (?, " + k + ")")) {
            b.bind(ps);
            ps.executeUpdate();
        }
        return k;
    }

    static int count(Connection c, String col, Binder b) throws SQLException {
        try (PreparedStatement ps = c.prepareStatement("SELECT COUNT(*) FROM SW268_F WHERE " + col + " = ?")) {
            b.bind(ps);
            try (ResultSet rs = ps.executeQuery()) { rs.next(); return rs.getInt(1); }
        }
    }

    static String one(Connection c, String col, int k) throws SQLException {
        try (Statement s = c.createStatement(); ResultSet rs = s.executeQuery("SELECT " + col + " FROM SW268_F WHERE id = " + k)) {
            if (!rs.next()) throw new SQLException("row " + k + " not found");
            return rs.getString(1);
        }
    }

    static float getFloat(Connection c, String col, int k) throws SQLException { return Float.parseFloat(one(c, col, k)); }
    static double getDouble(Connection c, String col, int k) throws SQLException { return Double.parseDouble(one(c, col, k)); }
    static BigDecimal getBig(Connection c, String col, int k) throws SQLException { String s = one(c, col, k); return s == null ? null : new BigDecimal(s); }

    static void exec(Connection c, String sql) throws SQLException { try (Statement s = c.createStatement()) { s.execute(sql); } }

    static void check(String h, String what, boolean ok, String detail) {
        if (ok) { passed++; System.out.println("  [ok]   [" + h + "] " + what); }
        else fail(h, what + ": " + detail);
    }

    static void fail(String h, String what) { failed++; System.out.println("  [FAIL] [" + h + "] " + what); }
}
