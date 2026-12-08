package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.math.BigDecimal;
import java.sql.*;

/**
 * Offline checks for #160: a getter on a value that does not convert throws
 * SQLException with a SQLSTATE, never NumberFormatException or
 * IllegalArgumentException; values that JDBC allows to convert do convert.
 */
public class Getters160Test {

    private static int checks;

    public static void main(String[] args) throws Exception {
        // columns: 1 text, 2 int4, 3 int8 big, 4 numeric, 5 timestamp, 6 date, 7 time with zone, 8 bc date, 9 null
        WireConnection.Result r = new WireConnection.Result(
            new String[]{"T", "I", "B", "N", "TS", "D", "TZ", "BC", "NUL", "HUGE", "TINY"},
            new int[]{1043, 23, 20, 1700, 1184, 1082, 1266, 1082, 23, 1700, 1700});
        r.rows.add(new String[]{"DEFINITION_SCHEMA", "12912664", "9223372036854775807", "-7.90",
            "2026-12-07 10:11:12.345", "2026-12-07", "10:11:12+01", "0001-01-01 BC", null, "1e999999999", "-1e-999999999"});
        SmartWireResultSet rs = new SmartWireResultSet(null, r);
        rs.next();

        // text that is not a number: 22018
        for (String g : new String[]{"byte", "short", "int", "long", "float", "double", "decimal"})
            state("get" + g + " on text", "22018", () -> get(rs, g, 1));
        // out of range: 22003
        state("getShort 12912664", "22003", () -> rs.getShort(2));
        state("getByte 12912664", "22003", () -> rs.getByte(2));
        state("getInt on max int8", "22003", () -> rs.getInt(3));
        expect("getLong max int8", rs.getLong(3), Long.MAX_VALUE);
        expect("getInt 12912664", rs.getInt(2), 12912664);
        // numeric to whole numbers truncates toward zero (as pgjdbc)
        expect("getInt -7.90", rs.getInt(4), -7);
        expect("getBigDecimal -7.90", rs.getBigDecimal(4), new BigDecimal("-7.90"));
        // exponent bombs: answered at once, no 10^999999999 (security review)
        long t0 = System.nanoTime();
        state("getLong 1e999999999", "22003", () -> rs.getLong(10));
        state("getInt -1e999999999 range", "22003", () -> rs.getInt(10));
        expect("getInt -1e-999999999 is 0", rs.getInt(11), 0);
        expect("exponent values take under 1 s", (System.nanoTime() - t0) < 1_000_000_000L, true);
        // dates and times: 22007 for what does not parse; JDBC conversions that make sense work
        state("getDate on text", "22007", () -> rs.getDate(1));
        state("getDate on int", "22007", () -> rs.getDate(2));
        state("getTime on int", "22007", () -> rs.getTime(2));
        state("getTimestamp on int", "22007", () -> rs.getTimestamp(2));
        expect("getDate on a timestamp", rs.getDate(5), Date.valueOf("2026-12-07"));
        // #229: getTime keeps the milliseconds of the fraction (it dropped them).
        expect("getTime on a timestamp", rs.getTime(5), new Time(Time.valueOf("10:11:12").getTime() + 345));
        expect("getTimestamp on a timestamp", rs.getTimestamp(5), Timestamp.valueOf("2026-12-07 10:11:12.345"));
        expect("getTimestamp on a date", rs.getTimestamp(6), Timestamp.valueOf("2026-12-07 00:00:00"));
        state("getTime on a time with zone: never drop the offset", "22007", () -> rs.getTime(7));
        // #359 (owner decision): a BC value reads as the BC value, never the AD date and no longer 22007.
        expect("getDate on a BC date is BC", era(rs.getDate(8)), java.util.GregorianCalendar.BC);
        expect("getTimestamp on a BC date is BC", era(rs.getTimestamp(8)), java.util.GregorianCalendar.BC);
        // getObject keeps its types
        expect("getObject int4", rs.getObject(2), 12912664);
        expect("getObject numeric", rs.getObject(4), new BigDecimal("-7.90"));
        // NULL stays the JDBC default
        expect("getInt NULL", rs.getInt(9), 0);
        expect("wasNull", rs.wasNull(), true);
        // the message names the column, its type and the value
        try { rs.getInt(1); } catch (SQLException e) {
            expect("message", e.getMessage().contains("column 1") && e.getMessage().contains("DEFINITION_SCHEMA"), true);
        }
        System.out.println("Getters160Test: " + checks + " checks passed");
    }

    static int era(java.util.Date d) {
        java.util.GregorianCalendar g = new java.util.GregorianCalendar();
        g.setTime(d);
        return g.get(java.util.Calendar.ERA);
    }

    interface Action { Object run() throws Exception; }

    static Object get(SmartWireResultSet rs, String g, int c) throws SQLException {
        switch (g) {
            case "byte": return rs.getByte(c);
            case "short": return rs.getShort(c);
            case "int": return rs.getInt(c);
            case "long": return rs.getLong(c);
            case "float": return rs.getFloat(c);
            case "double": return rs.getDouble(c);
            default: return rs.getBigDecimal(c);
        }
    }

    static void state(String what, String want, Action a) {
        try { Object v = a.run(); fail(what + ": no exception, got " + v); }
        catch (SQLException e) {
            if (!want.equals(e.getSQLState())) fail(what + ": SQLSTATE " + e.getSQLState() + ", want " + want + " (" + e.getMessage() + ")");
            pass(what + " -> " + want);
        }
        catch (Exception e) { fail(what + ": got " + e + ", want SQLException " + want); }
    }

    static void expect(String what, Object got, Object want) {
        if (!want.equals(got)) fail(what + ": got [" + got + "], want [" + want + "]");
        pass(what);
    }

    static void pass(String what) { checks++; System.out.println("[ok] " + what); }

    static void fail(String what) { System.out.println("[FAIL] " + what); System.exit(1); }
}
