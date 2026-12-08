package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.time.*;

/**
 * #358: setTime keeps milliseconds, setDouble binds DOUBLE PRECISION, and
 * setObject(i, x, targetSqlType) converts to the target type. The render()
 * text is the SQL that goes to the server. Live proof: Bind358E2E.
 */
public class Bind358Test {
    static int checks;

    interface Bind { void on(PreparedStatement ps) throws SQLException; }

    public static void main(String[] a) throws Exception {
        has("setTime keeps ms", ps -> ps.setTime(1, new Time(Time.valueOf("10:11:12").getTime() + 345)), "TIME '10:11:12.345'");
        has("setTime whole second", ps -> ps.setTime(1, Time.valueOf("10:11:12")), "TIME '10:11:12'");
        has("setTime 5 ms", ps -> ps.setTime(1, new Time(Time.valueOf("10:11:12").getTime() + 5)), "TIME '10:11:12.005'");
        has("setDouble is DOUBLE PRECISION", ps -> ps.setDouble(1, 1.0), " CAST('1.0' AS DOUBLE PRECISION)");
        has("setDouble 0.1", ps -> ps.setDouble(1, 0.1), " CAST('0.1' AS DOUBLE PRECISION)");
        has("setDouble negative after '-' (#46)", ps -> ps.setDouble(1, -2.5), " CAST('-2.5' AS DOUBLE PRECISION)");
        has("setObject String as INTEGER", ps -> ps.setObject(1, "42", Types.INTEGER), "SELECT  42");
        has("setObject String as BIGINT", ps -> ps.setObject(1, " -9000000000 ", Types.BIGINT), "SELECT  -9000000000");
        has("setObject String as NUMERIC", ps -> ps.setObject(1, "1.50", Types.NUMERIC), "SELECT  1.50");
        has("setObject Integer as DOUBLE", ps -> ps.setObject(1, 3, Types.DOUBLE), "CAST('3.0' AS DOUBLE PRECISION)");
        has("setObject Integer as VARCHAR", ps -> ps.setObject(1, 3, Types.VARCHAR), "SELECT '3'");
        has("setObject String as BOOLEAN", ps -> ps.setObject(1, "true", Types.BOOLEAN), "SELECT true");
        has("setObject Integer as BOOLEAN", ps -> ps.setObject(1, 0, Types.BOOLEAN), "SELECT false");
        has("setObject LocalDateTime as TIMESTAMP", ps -> ps.setObject(1, LocalDateTime.of(2024, 6, 1, 12, 0), Types.TIMESTAMP),
            "TIMESTAMP '2024-06-01 12:00:00.0'");
        has("setObject String as TIMESTAMP", ps -> ps.setObject(1, "2024-06-01 12:00:00.5", Types.TIMESTAMP),
            "TIMESTAMP '2024-06-01 12:00:00.5'");
        has("setObject LocalDate as DATE", ps -> ps.setObject(1, LocalDate.of(2024, 2, 29), Types.DATE), "DATE '2024-02-29'");
        has("setObject String as DATE", ps -> ps.setObject(1, "2024-02-29", Types.DATE), "DATE '2024-02-29'");
        has("setObject LocalTime as TIME", ps -> ps.setObject(1, LocalTime.of(10, 11, 12, 345_000_000), Types.TIME), "TIME '10:11:12.345'");
        has("setObject Timestamp as DATE", ps -> ps.setObject(1, Timestamp.valueOf("2024-06-01 12:00:00"), Types.DATE), "DATE '2024-06-01'");
        has("setObject null as INTEGER", ps -> ps.setObject(1, null, Types.INTEGER), "SELECT NULL");
        has("setObject LocalDateTime, no type", ps -> ps.setObject(1, LocalDateTime.of(2024, 6, 1, 12, 0)), "TIMESTAMP '2024-06-01 12:00:00.0'");
        has("setObject LocalDate, no type", ps -> ps.setObject(1, LocalDate.of(2024, 6, 1)), "DATE '2024-06-01'");
        has("setObject with scale", ps -> ps.setObject(1, "1.567", Types.DECIMAL, 2), "SELECT  1.57");
        // A value that is not of the target type is refused, never sent as text.
        refused("text as INTEGER", ps -> ps.setObject(1, "42; DROP TABLE x", Types.INTEGER), "22018");
        refused("fraction as INTEGER", ps -> ps.setObject(1, "1.5", Types.INTEGER), "22018");
        refused("text as DATE", ps -> ps.setObject(1, "yesterday", Types.DATE), "22007");
        refused("text as BOOLEAN", ps -> ps.setObject(1, "maybe", Types.BOOLEAN), "22018");
        try {
            new SmartWirePreparedStatement(null, null, "SELECT ?").setObject(1, new Object(), Types.ARRAY);
            throw new AssertionError("ARRAY must be refused");
        } catch (SQLFeatureNotSupportedException e) { checks++; }
        System.out.println("[OK] Bind358Test: " + checks + " checks passed");
    }

    static void has(String what, Bind b, String want) throws SQLException {
        SmartWirePreparedStatement ps = new SmartWirePreparedStatement(null, null, "SELECT ?");
        b.on(ps);
        String sql = ps.render();
        if (!sql.contains(want)) throw new AssertionError(what + ": want [" + want + "] in [" + sql + "]");
        checks++;
    }

    static void refused(String what, Bind b, String state) throws SQLException {
        SmartWirePreparedStatement ps = new SmartWirePreparedStatement(null, null, "SELECT ?");
        try { b.on(ps); throw new AssertionError(what + ": must be refused, got " + safeRender(ps)); }
        catch (SQLException e) {
            if (!state.equals(e.getSQLState())) throw new AssertionError(what + ": SQLSTATE " + e.getSQLState() + " " + e.getMessage());
            checks++;
        }
    }

    static String safeRender(SmartWirePreparedStatement ps) { try { return ps.render(); } catch (SQLException e) { return e.toString(); } }
}
