package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.time.*;

/**
 * #685: setObject(LocalTime) lost its microseconds (java.sql.Time holds
 * milliseconds), setObject(OffsetTime) in UTC sent "10:00:05Z" (refused by
 * NPS), and the targets TIME_WITH_TIMEZONE and TIMESTAMP_WITH_TIMEZONE threw
 * 0A000. The render() text is the SQL that goes to the server.
 */
public class TimeBind685Test {
    static int checks;

    interface Bind { void on(PreparedStatement ps) throws SQLException; }

    public static void main(String[] a) throws Exception {
        LocalTime lt = LocalTime.of(1, 2, 3, 123_456_000);
        has("setObject LocalTime keeps micros", ps -> ps.setObject(1, lt), "TIME '01:02:03.123456'");
        has("setObject LocalTime TIME keeps micros", ps -> ps.setObject(1, lt, Types.TIME), "TIME '01:02:03.123456'");
        has("LocalTime whole second", ps -> ps.setObject(1, LocalTime.of(1, 2, 3)), "TIME '01:02:03'");
        has("LocalTime ms", ps -> ps.setObject(1, LocalTime.of(10, 11, 12, 345_000_000), Types.TIME), "TIME '10:11:12.345'");
        has("LocalTime nanos round half even", ps -> ps.setObject(1, LocalTime.of(1, 2, 3, 1_500)), "TIME '01:02:03.000002'");
        has("OffsetTime UTC", ps -> ps.setObject(1, OffsetTime.of(10, 0, 5, 0, ZoneOffset.UTC)), "'10:00:05+00:00'");
        has("OffsetTime UTC zero seconds", ps -> ps.setObject(1, OffsetTime.of(10, 0, 0, 0, ZoneOffset.UTC)), "'10:00:00+00:00'");
        has("OffsetTime negative offset", ps -> ps.setObject(1, OffsetTime.of(10, 30, 0, 500_000_000, ZoneOffset.ofHoursMinutes(-5, -30))), "'10:30:00.5-05:30'");
        has("OffsetTime as TIME_WITH_TIMEZONE", ps -> ps.setObject(1, OffsetTime.of(1, 2, 3, 0, ZoneOffset.UTC), Types.TIME_WITH_TIMEZONE), "'01:02:03+00:00'");
        has("String as TIME_WITH_TIMEZONE", ps -> ps.setObject(1, "01:02:03+01:00", Types.TIME_WITH_TIMEZONE), "'01:02:03+01:00'");
        Timestamp want = Timestamp.from(Instant.parse("2024-06-01T12:00:00Z"));
        has("ODT as TIMESTAMP_WITH_TIMEZONE", ps -> ps.setObject(1, OffsetDateTime.parse("2024-06-01T12:00:00Z"), Types.TIMESTAMP_WITH_TIMEZONE),
            "TIMESTAMP '" + want + "'");
        refused("text as TIME_WITH_TIMEZONE", ps -> ps.setObject(1, "noon", Types.TIME_WITH_TIMEZONE), "22007");
        System.out.println("[OK] TimeBind685Test: " + checks + " checks passed");
    }

    static void has(String what, Bind b, String want) throws SQLException {
        SmartWirePreparedStatement ps = new SmartWirePreparedStatement(null, null, "SELECT ?");
        b.on(ps);
        String sql = ps.render();
        if (!sql.contains(want)) throw new AssertionError(what + ": want [" + want + "] in [" + sql + "]");
        checks++;
    }

    static void refused(String what, Bind b, String state) throws SQLException {
        try {
            b.on(new SmartWirePreparedStatement(null, null, "SELECT ?"));
            throw new AssertionError(what + ": not refused");
        } catch (SQLException e) {
            if (!state.equals(e.getSQLState())) throw new AssertionError(what + ": state " + e.getSQLState());
            checks++;
        }
    }
}
