package biz.smartassociates.smartwire.jdbc;

import java.math.BigDecimal;
import java.math.BigInteger;
import java.sql.*;
import java.util.Calendar;
import java.util.TimeZone;

/**
 * Value checks for the decode-speed pass of the row path (binary tuple, then
 * the ResultSet getters). The pass changed how a row cell is built and read,
 * never what it holds, so each value is compared with a literal that does not
 * come from the code under test: java.time, BigDecimal and Timestamp.valueOf.
 * Types: INT8, INT4, NUMERIC (18 and 38 digits), DOUBLE, VARCHAR (LATIN9),
 * NVARCHAR (UTF-8), DATE, TIMESTAMP, TIME and BOOLEAN; NULL; negatives;
 * dates before 1970 and in BC; timestamps with microseconds.
 * Plain main(), no appliance. The speed check is RowDecodeBench (not run in CI).
 */
public class RowDecodePerfTest {
    static int checks;

    static byte[] latin9(String s) {
        byte[] b = new byte[s.length()];
        for (int i = 0; i < b.length; i++) {
            char c = s.charAt(i);
            b[i] = c == '€' ? (byte) 0xA4 : c == 'Š' ? (byte) 0xA6 : c == 'ž' ? (byte) 0xB8 : (byte) c;
        }
        return b;
    }

    static DbosRows layout() {
        return new DbosRows(
            DbosRows.col("ID", DbosRows.NZ_INT8, 20),
            DbosRows.col("I4", DbosRows.NZ_INT, 23),
            DbosRows.numeric("N", 18, 4),
            DbosRows.numeric("N38", 38, 10),
            DbosRows.col("D", DbosRows.NZ_DOUBLE, 701),
            DbosRows.col("V", DbosRows.NZ_VARCHAR, 1043),
            DbosRows.col("NV", DbosRows.NZ_NVARCHAR, 2530),
            DbosRows.col("DT", DbosRows.NZ_DATE, 1082),
            DbosRows.col("TS", DbosRows.NZ_TIMESTAMP, 1114),
            DbosRows.col("B", DbosRows.NZ_BOOL, 16),
            DbosRows.col("TM", DbosRows.NZ_TIME, 1083),
            DbosRows.numeric("N9", 9, 2));
    }

    public static void main(String[] a) throws Exception {
        // The checks must not depend on the zone of the build host.
        TimeZone.setDefault(TimeZone.getTimeZone("Europe/London"));
        DbosRows L = layout();
        FakeWire f = new FakeWire();
        f.P().T(L.names(), L.oids()).msg('X', L.descriptor());
        // Row 1: typical values; a date and a timestamp before 1970; microseconds; LATIN9 and UTF-8.
        f.msg('Y', L.tuple(1L, -2147483648, new BigInteger("1234567890123456"), new BigInteger("12345678901234567890123456789012345678"),
            -0.5, latin9("€uro Š ž"), "héllo € 😀", DbosRows.days(1969, 7, 20),
            DbosRows.micros(1969, 12, 31, 23, 59, 59, 999_999), true, 3_723_456_789L, BigInteger.valueOf(-12345)));
        // Row 2: extremes and negatives; a BC date and a BC timestamp.
        f.msg('Y', L.tuple(Long.MIN_VALUE, Integer.MAX_VALUE, new BigInteger("-999999999999999999"),
            new BigInteger("-12345678901234567890123456789012345678"), 1.0e10, latin9(""), "", DbosRows.days(-43, 3, 15),
            DbosRows.micros(-43, 3, 15, 10, 0, 0, 500_000), false, 0L, BigInteger.valueOf(99999999)));
        // Row 3: all NULL.
        f.msg('Y', L.tuple(null, null, null, null, null, null, null, null, null, null, null, null));
        // Row 4: a leap day, zero, the epoch of the server, Long.MAX_VALUE, a whole double.
        f.msg('Y', L.tuple(Long.MAX_VALUE, 0, BigInteger.ZERO, BigInteger.ZERO, 3.0, latin9("a b "), "nv", DbosRows.days(2024, 2, 29),
            DbosRows.micros(2000, 1, 1, 0, 0, 0, 0), false, 86_399_999_999L, BigInteger.valueOf(7)));
        f.C("SELECT").Z();
        try (Statement st = f.connection().createStatement(); ResultSet rs = st.executeQuery("SELECT ...")) {
            ResultSetMetaData md = rs.getMetaData();
            eq("columns", 12, md.getColumnCount());

            // ---- row 1
            ok(rs.next());
            eq("1 ID", 1L, rs.getObject(1)); eq("1 ID getLong", 1L, rs.getLong(1));
            eq("1 I4", -2147483648, rs.getObject(2)); eq("1 I4 getInt", -2147483648, rs.getInt(2));
            eq("1 N", new BigDecimal("123456789012.3456"), rs.getObject(3));
            eq("1 N text", "123456789012.3456", rs.getString(3));
            eq("1 N38", new BigDecimal("1234567890123456789012345678.9012345678"), rs.getObject(4));
            eq("1 N38 text", "1234567890123456789012345678.9012345678", rs.getString(4));
            eq("1 D", -0.5, rs.getObject(5)); eq("1 D text", "-0.5", rs.getString(5));
            eq("1 V LATIN9", "€uro Š ž", rs.getObject(6));
            eq("1 NV UTF-8", "héllo € 😀", rs.getObject(7));
            eq("1 DT text", "1969-07-20", rs.getString(8));
            eq("1 DT", Date.valueOf("1969-07-20"), rs.getObject(8));
            eq("1 TS text", "1969-12-31 23:59:59.999999", rs.getString(9));
            eq("1 TS", Timestamp.valueOf("1969-12-31 23:59:59.999999"), rs.getObject(9));
            eq("1 TS nanos", 999_999_000, rs.getTimestamp(9).getNanos());
            eq("1 B", Boolean.TRUE, rs.getObject(10)); eq("1 B text", "true", rs.getString(10));
            eq("1 TM text", "01:02:03.456789", rs.getString(11));
            eq("1 TM", new Time(Time.valueOf("01:02:03").getTime() + 456), rs.getObject(11));
            eq("1 N9", new BigDecimal("-123.45"), rs.getObject(12));
            eq("1 N9 text", "-123.45", rs.getString(12));
            eq("1 TS LocalDateTime", java.time.LocalDateTime.of(1969, 12, 31, 23, 59, 59, 999_999_000), rs.getObject(9, java.time.LocalDateTime.class));

            // ---- row 2
            ok(rs.next());
            eq("2 ID", Long.MIN_VALUE, rs.getObject(1));
            eq("2 I4", Integer.MAX_VALUE, rs.getObject(2));
            eq("2 N", new BigDecimal("-99999999999999.9999"), rs.getObject(3));
            eq("2 N38", new BigDecimal("-1234567890123456789012345678.9012345678"), rs.getObject(4));
            eq("2 D", 1.0e10, rs.getObject(5)); eq("2 D text", "1.0E10", rs.getString(5));
            eq("2 V empty", "", rs.getObject(6));
            eq("2 NV empty", "", rs.getObject(7));
            eq("2 DT text", "0044-03-15 BC", rs.getString(8));
            eq("2 DT LocalDate", java.time.LocalDate.of(-43, 3, 15), rs.getObject(8, java.time.LocalDate.class));
            bc("2 DT BC", rs.getDate(8), 44, 3, 15);
            eq("2 TS text", "0044-03-15 10:00:00.5 BC", rs.getString(9));
            bc("2 TS BC", rs.getTimestamp(9), 44, 3, 15);
            eq("2 TS BC nanos", 500_000_000, rs.getTimestamp(9).getNanos());
            eq("2 B", Boolean.FALSE, rs.getObject(10));
            eq("2 TM text", "00:00:00", rs.getString(11));
            eq("2 N9", new BigDecimal("999999.99"), rs.getObject(12));

            // ---- row 3: NULL in every column
            ok(rs.next());
            for (int c = 1; c <= 12; c++) {
                eq("3 NULL getObject " + c, null, rs.getObject(c));
                ok("3 wasNull " + c, rs.wasNull());
                eq("3 NULL getString " + c, null, rs.getString(c));
            }
            eq("3 NULL getLong is 0", 0L, rs.getLong(1));
            eq("3 NULL getBoolean is false", false, rs.getBoolean(10));
            eq("3 NULL getDate", null, rs.getDate(8));
            eq("3 NULL getTimestamp", null, rs.getTimestamp(9));
            eq("3 NULL getBigDecimal", null, rs.getBigDecimal(3));

            // ---- row 4
            ok(rs.next());
            eq("4 ID", Long.MAX_VALUE, rs.getObject(1));
            eq("4 I4", 0, rs.getObject(2));
            eq("4 N", new BigDecimal("0.0000"), rs.getObject(3)); eq("4 N text", "0.0000", rs.getString(3));
            eq("4 N38 text", "0.0000000000", rs.getString(4));
            eq("4 D", 3.0, rs.getObject(5)); eq("4 D text", "3", rs.getString(5));
            eq("4 V keeps spaces", "a b ", rs.getObject(6));
            eq("4 DT", Date.valueOf("2024-02-29"), rs.getObject(8));
            eq("4 TS text", "2000-01-01 00:00:00", rs.getString(9));
            eq("4 TS", Timestamp.valueOf("2000-01-01 00:00:00"), rs.getObject(9));
            eq("4 TM text", "23:59:59.999999", rs.getString(11));
            eq("4 N9 text", "0.07", rs.getString(12));
            ok(!rs.next());
        }

        // Calendar overloads and the zones that have a gap: the same instants as java.time.
        for (String zone : new String[]{"UTC", "America/New_York", "Europe/Paris", "Australia/Lord_Howe", "Asia/Kolkata"}) {
            TimeZone.setDefault(TimeZone.getTimeZone(zone));
            FakeWire g = new FakeWire();
            g.P().T(L.names(), L.oids()).msg('X', L.descriptor());
            g.msg('Y', L.tuple(1L, 1, BigInteger.ONE, BigInteger.ONE, 1.5, latin9("x"), "x", DbosRows.days(2024, 3, 31),
                DbosRows.micros(2024, 3, 31, 2, 30, 0, 123_456), true, 1L, BigInteger.ONE));
            g.msg('Y', L.tuple(1L, 1, BigInteger.ONE, BigInteger.ONE, 1.5, latin9("x"), "x", DbosRows.days(1900, 1, 1),
                DbosRows.micros(1900, 1, 1, 0, 0, 0, 1), true, 1L, BigInteger.ONE));
            g.C("SELECT").Z();
            try (Statement st = g.connection().createStatement(); ResultSet rs = st.executeQuery("SELECT ...")) {
                rs.next();
                // 2024-03-31 02:30 is a gap in Europe/Paris: the instant moves forward, as Timestamp.valueOf does.
                eq(zone + " TS instant", Timestamp.valueOf(java.time.LocalDateTime.of(2024, 3, 31, 2, 30, 0, 123_456_000)),
                    rs.getTimestamp(9));
                eq(zone + " DT instant", Date.valueOf(java.time.LocalDate.of(2024, 3, 31)), rs.getDate(8));
                Calendar tokyo = Calendar.getInstance(TimeZone.getTimeZone("Asia/Tokyo"));
                eq(zone + " TS in Tokyo", java.time.Instant.parse("2024-03-30T17:30:00.123456Z"), rs.getTimestamp(9, tokyo).toInstant());
                rs.next();
                eq(zone + " 1900 TS", Timestamp.valueOf(java.time.LocalDateTime.of(1900, 1, 1, 0, 0, 0, 1_000)), rs.getTimestamp(9));
                eq(zone + " 1900 DT", Date.valueOf(java.time.LocalDate.of(1900, 1, 1)), rs.getDate(8));
            }
        }

        // Getter fast paths (boolean text, a number that starts with a digit): the special and the odd forms still convert.
        String[] bt = {"true", "false", "t", "f", "TRUE", " True ", "yes", "off", "1", "0"};
        boolean[] bw = {true, false, true, false, true, true, true, false, true, false};
        String[] dt = {"1.5", "-2.25", "nan", "NaN", "inf", "-inf", "+Infinity", "-Infinity", "1e3", "0", " 7 "};
        double[] dw = {1.5, -2.25, Double.NaN, Double.NaN, Double.POSITIVE_INFINITY, Double.NEGATIVE_INFINITY, Double.POSITIVE_INFINITY,
            Double.NEGATIVE_INFINITY, 1000, 0, 7};
        FakeWire h = new FakeWire();
        h.P().T(new String[]{"B", "D"}, new int[]{16, 701});
        for (int i = 0; i < Math.max(bt.length, dt.length); i++) h.D(bt[i % bt.length], dt[i % dt.length]);
        h.C("SELECT").Z();
        try (Statement st = h.connection().createStatement(); ResultSet rs = st.executeQuery("SELECT ...")) {
            for (int i = 0; i < Math.max(bt.length, dt.length); i++) {
                ok(rs.next());
                eq("boolean [" + bt[i % bt.length] + "]", bw[i % bw.length], rs.getBoolean(1));
                double want = dw[i % dw.length];
                double got = rs.getDouble(2);
                ok("double [" + dt[i % dt.length] + "] want " + want + " got " + got, Double.compare(want, got) == 0);
                float gf = rs.getFloat(2);
                ok("float [" + dt[i % dt.length] + "]", Float.compare((float) want, gf) == 0);
            }
        }
        System.out.println("[OK] RowDecodePerfTest: " + checks + " checks passed");
    }

    static void ok(boolean c) { ok("true", c); }
    static void ok(String l, boolean c) { if (!c) throw new AssertionError(l); checks++; }

    static void eq(String l, Object w, Object g) {
        if (w == null ? g != null : !w.equals(g)) throw new AssertionError(l + ": want [" + w + "] got [" + g + "]");
        checks++;
    }

    static void bc(String l, java.util.Date d, int year, int month, int day) {
        java.util.GregorianCalendar g = new java.util.GregorianCalendar();
        g.setTime(d);
        eq(l + " era", java.util.GregorianCalendar.BC, g.get(java.util.Calendar.ERA));
        eq(l + " year", year, g.get(java.util.Calendar.YEAR));
        eq(l + " month", month - 1, g.get(java.util.Calendar.MONTH));
        eq(l + " day", day, g.get(java.util.Calendar.DAY_OF_MONTH));
    }
}
