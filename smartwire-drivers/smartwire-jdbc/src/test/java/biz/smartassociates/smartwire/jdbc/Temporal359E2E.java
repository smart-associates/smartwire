package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.time.*;
import java.util.*;

/**
 * Live proof for #359: setObject with LocalDateTime, OffsetDateTime, Instant
 * and BC values is stored; getObject(col, Class), the Calendar overloads and
 * BC reads give the right values. Table SW359_T, dropped at the end.
 * Env: SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD, _DB (default SWTEST).
 */
public class Temporal359E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        Instant inst = Instant.parse("2024-06-01T12:00:00Z");
        int n = 0;
        for (String h : hosts.split(",")) {
            String L = "appliance " + (++n);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user, p)) {
                exec(c, "DROP TABLE SW359_T IF EXISTS");
                try {
                    exec(c, "CREATE TABLE SW359_T (K INT, TS TIMESTAMP, D DATE, TM TIME, TZ TIMETZ)");
                    try (PreparedStatement ps = c.prepareStatement("INSERT INTO SW359_T VALUES (?, ?, ?, ?, ?)")) {
                        Object[][] rows = {
                            {1, LocalDateTime.of(2024, 6, 1, 12, 0, 0, 500_000_000), LocalDate.of(2024, 2, 29), LocalTime.of(10, 11, 12), OffsetTime.of(10, 0, 0, 0, ZoneOffset.ofHours(5))},
                            {2, OffsetDateTime.of(2024, 6, 1, 17, 0, 0, 0, ZoneOffset.ofHours(5)), LocalDate.of(-43, 3, 15), null, null},
                            {3, inst, LocalDate.of(0, 1, 1), null, null},
                            {4, LocalDateTime.of(-43, 3, 15, 10, 0, 0, 500_000_000), null, null, null},
                        };
                        for (Object[] r : rows) { for (int i = 0; i < 5; i++) ps.setObject(i + 1, r[i]); ps.executeUpdate(); }
                        Calendar utc = Calendar.getInstance(TimeZone.getTimeZone("UTC"));
                        ps.setInt(1, 5);
                        ps.setTimestamp(2, Timestamp.from(inst), utc);
                        ps.setDate(3, null, utc); ps.setTime(4, null); ps.setObject(5, null);
                        ps.executeUpdate();
                    }
                    Map<Integer, String[]> txt = new HashMap<>();
                    try (Statement s = c.createStatement(); ResultSet rs = s.executeQuery(
                            "SELECT K, TS::VARCHAR(40), D::VARCHAR(40), TM::VARCHAR(40), TZ::VARCHAR(40) FROM SW359_T ORDER BY K")) {
                        while (rs.next()) txt.put(rs.getInt(1), new String[]{rs.getString(2), rs.getString(3), rs.getString(4), rs.getString(5)});
                    }
                    eq(L, "LocalDateTime stored", "2024-06-01 12:00:00.5", txt.get(1)[0]);
                    eq(L, "LocalDate stored", "2024-02-29", txt.get(1)[1]);
                    eq(L, "OffsetTime stored", "10:00:00+05", txt.get(1)[3]);
                    eq(L, "LocalDate 44 BC stored", "0044-03-15 BC", txt.get(2)[1]);
                    eq(L, "LocalDate year 0 stored as 1 BC", "0001-01-01 BC", txt.get(3)[1]);
                    eq(L, "setTimestamp(UTC) stored the UTC fields", "2024-06-01 12:00:00", txt.get(5)[0]);
                    try (Statement s = c.createStatement(); ResultSet rs = s.executeQuery("SELECT K, TS, D, TM, TZ FROM SW359_T ORDER BY K")) {
                        rs.next();
                        eq(L, "getObject LocalDateTime", LocalDateTime.of(2024, 6, 1, 12, 0, 0, 500_000_000), rs.getObject(2, LocalDateTime.class));
                        eq(L, "getObject LocalDate", LocalDate.of(2024, 2, 29), rs.getObject("D", LocalDate.class));
                        eq(L, "getObject LocalTime", LocalTime.of(10, 11, 12), rs.getObject(4, LocalTime.class));
                        eq(L, "getObject OffsetTime", OffsetTime.of(10, 0, 0, 0, ZoneOffset.ofHours(5)), rs.getObject(5, OffsetTime.class));
                        eq(L, "getObject OffsetDateTime (UTC)", OffsetDateTime.of(2024, 6, 1, 12, 0, 0, 500_000_000, ZoneOffset.UTC),
                            rs.getObject(2, OffsetDateTime.class));
                        eq(L, "getTimestamp(UTC)", Instant.parse("2024-06-01T12:00:00.5Z"),
                            rs.getTimestamp(2, Calendar.getInstance(TimeZone.getTimeZone("UTC"))).toInstant());
                        rs.next();
                        eq(L, "OffsetDateTime round trip is the instant", inst, rs.getTimestamp(2).toInstant());
                        eq(L, "getObject LocalDate 44 BC", LocalDate.of(-43, 3, 15), rs.getObject(3, LocalDate.class));
                        eq(L, "getDate 44 BC has ERA=BC", "BC 44-3-15", era(rs.getDate(3)));
                        eq(L, "getObject 44 BC has ERA=BC", "BC 44-3-15", era((java.util.Date) rs.getObject(3)));
                        rs.next();
                        eq(L, "Instant round trip", inst, rs.getTimestamp(2).toInstant());
                        rs.next();
                        eq(L, "getObject LocalDateTime 44 BC", LocalDateTime.of(-43, 3, 15, 10, 0, 0, 500_000_000), rs.getObject(2, LocalDateTime.class));
                        eq(L, "getTimestamp 44 BC has ERA=BC", "BC 44-3-15", era(rs.getTimestamp(2)));
                        eq(L, "getTimestamp 44 BC nanos", 500_000_000, rs.getTimestamp(2).getNanos());
                        eq(L, "getDate NULL", null, rs.getObject(3, LocalDate.class));
                    }
                    // In a context with no column type, an Instant must be a TIMESTAMP, not VARCHAR text.
                    try (PreparedStatement ps = c.prepareStatement("SELECT ?")) {
                        ps.setObject(1, LocalDateTime.of(2024, 6, 1, 12, 0));
                        try (ResultSet rs = ps.executeQuery()) {
                            rs.next();
                            eq(L, "SELECT ? LocalDateTime is TIMESTAMP", Types.TIMESTAMP, rs.getMetaData().getColumnType(1));
                        }
                    }
                } finally { exec(c, "DROP TABLE SW359_T IF EXISTS"); }
            } catch (Exception e) { failed++; System.out.println("FAIL " + L + ": " + e); }
        }
        System.out.println("Temporal359E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }

    static String era(java.util.Date d) {
        GregorianCalendar g = new GregorianCalendar();
        g.setTime(d);
        return (g.get(Calendar.ERA) == GregorianCalendar.BC ? "BC " : "AD ") + g.get(Calendar.YEAR) + "-"
            + (g.get(Calendar.MONTH) + 1) + "-" + g.get(Calendar.DAY_OF_MONTH);
    }
    static void exec(Connection c, String s) throws SQLException { try (Statement st = c.createStatement()) { st.execute(s); } }
    static void eq(String h, String what, Object want, Object got) {
        boolean ok = Objects.equals(want, got);
        if (ok) { passed++; System.out.println("  ok  " + h + " " + what); }
        else { failed++; System.out.println("FAIL " + h + " " + what + ": want " + want + ", got " + got); }
    }
}
