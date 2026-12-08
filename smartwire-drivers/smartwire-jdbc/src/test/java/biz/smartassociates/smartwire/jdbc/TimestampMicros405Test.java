package biz.smartassociates.smartwire.jdbc;

import java.sql.*;

/**
 * #405: NPS TIMESTAMP keeps microseconds and rounds half to even (measured on
 * NPS 7.2 and 11.2). The driver applies the same rule before it sends the
 * literal. Live proof: TimestampMicros405E2E.
 */
public class TimestampMicros405Test {
    static int checks;

    public static void main(String[] a) throws Exception {
        lit("nanos round up", "2024-01-02 03:04:05", 123456789, "TIMESTAMP '2024-01-02 03:04:05.123457'");
        lit("below the half rounds down", "2024-01-02 03:04:05", 123456499, "TIMESTAMP '2024-01-02 03:04:05.123456'");
        lit("tie to even (down)", "2024-01-02 03:04:05", 123456500, "TIMESTAMP '2024-01-02 03:04:05.123456'");
        lit("tie to even (up)", "2024-01-02 03:04:05", 123457500, "TIMESTAMP '2024-01-02 03:04:05.123458'");
        lit("tie 0.5 us to even (down)", "2024-01-02 03:04:05", 500, "TIMESTAMP '2024-01-02 03:04:05.0'");
        lit("tie 1.5 us to even (up)", "2024-01-02 03:04:05", 1500, "TIMESTAMP '2024-01-02 03:04:05.000002'");
        lit("carry into the next second", "2024-01-02 03:04:05", 999999500, "TIMESTAMP '2024-01-02 03:04:06.0'");
        lit("carry into the next year", "2023-12-31 23:59:59", 999999999, "TIMESTAMP '2024-01-01 00:00:00.0'");
        lit("whole microseconds stay", "2024-01-02 03:04:05", 123456000, "TIMESTAMP '2024-01-02 03:04:05.123456'");
        lit("no fraction stays", "2024-01-02 03:04:05", 0, "TIMESTAMP '2024-01-02 03:04:05.0'");
        System.out.println("TimestampMicros405Test: " + checks + " checks passed");
    }

    static void lit(String what, String base, int nanos, String want) throws SQLException {
        Timestamp t = Timestamp.valueOf(base);
        t.setNanos(nanos);
        SmartWirePreparedStatement ps = new SmartWirePreparedStatement(null, null, "SELECT ?");
        ps.setTimestamp(1, t);
        String sql = ps.render();
        if (!sql.contains(want)) { System.out.println("[FAIL] " + what + ": want [" + want + "] in [" + sql + "]"); System.exit(1); }
        checks++;
        System.out.println("[ok] " + what);
    }
}
