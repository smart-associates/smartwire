package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.time.*;
import java.util.Calendar;
import java.util.GregorianCalendar;
import java.util.TimeZone;

/**
 * Offline checks for #359: getObject(col, Class) with the java.time classes,
 * the Calendar overloads of the getters and setters, setObject with
 * OffsetDateTime, ZonedDateTime and Instant, and BC values (getDate,
 * getTimestamp and getObject return the BC value; setters send "... BC").
 * Live proof: Temporal359E2E.
 */
public class Temporal359Test {
    static int checks;

    public static void main(String[] a) throws Exception {
        // The checks must not depend on the zone of the build host.
        TimeZone.setDefault(TimeZone.getTimeZone("Europe/London"));
        String[] names = {"D", "TS", "TM", "TZ", "BCD", "BCTS", "I", "V", "N"};
        int[] oids = {1082, 1184, 1083, 1266, 1082, 1184, 23, 1043, 1082};
        String[] vals = {"2024-02-29", "2024-02-29 10:00:00.123456", "10:11:12.345678", "10:11:12+05",
            "0044-03-15 BC", "0044-03-15 10:00:00.5 BC", "42", "x", null};
        FakeWire f = new FakeWire();
        f.P().T(names, oids).D(vals).C("SELECT").Z();
        try (Statement st = f.connection().createStatement(); ResultSet rs = st.executeQuery("SELECT ...")) {
            rs.next();
            eq("getObject LocalDate", LocalDate.of(2024, 2, 29), rs.getObject(1, LocalDate.class));
            eq("getObject LocalDateTime", LocalDateTime.of(2024, 2, 29, 10, 0, 0, 123_456_000), rs.getObject(2, LocalDateTime.class));
            eq("getObject LocalDateTime by label", LocalDateTime.of(2024, 2, 29, 10, 0, 0, 123_456_000), rs.getObject("TS", LocalDateTime.class));
            eq("getObject LocalDate of a timestamp", LocalDate.of(2024, 2, 29), rs.getObject(2, LocalDate.class));
            eq("getObject LocalTime", LocalTime.of(10, 11, 12, 345_678_000), rs.getObject(3, LocalTime.class));
            eq("getObject OffsetTime", OffsetTime.of(10, 11, 12, 0, ZoneOffset.ofHours(5)), rs.getObject(4, OffsetTime.class));
            eq("getObject OffsetDateTime (UTC)", OffsetDateTime.of(2024, 2, 29, 10, 0, 0, 123_456_000, ZoneOffset.UTC),
                rs.getObject(2, OffsetDateTime.class));
            eq("getObject Timestamp", Timestamp.valueOf("2024-02-29 10:00:00.123456"), rs.getObject(2, Timestamp.class));
            eq("getObject Date", Date.valueOf("2024-02-29"), rs.getObject(1, Date.class));
            eq("getObject Integer", 42, rs.getObject(7, Integer.class));
            eq("getObject Long", 42L, rs.getObject(7, Long.class));
            eq("getObject String", "x", rs.getObject(8, String.class));
            eq("getObject NULL LocalDate", null, rs.getObject(9, LocalDate.class));
            state("getObject LocalDate of text", "22007", () -> rs.getObject(8, LocalDate.class));
            state("getObject of an unknown class", "22018", () -> rs.getObject(7, StringBuilder.class));

            // BC: year -43 is 44 BC (proleptic year).
            eq("getObject LocalDate BC", LocalDate.of(-43, 3, 15), rs.getObject(5, LocalDate.class));
            eq("getObject LocalDateTime BC", LocalDateTime.of(-43, 3, 15, 10, 0, 0, 500_000_000), rs.getObject(6, LocalDateTime.class));
            Date d = rs.getDate(5);
            bc("getDate BC", d, 44, 3, 15);
            bc("getObject BC date", (java.util.Date) rs.getObject(5), 44, 3, 15);
            Timestamp t = rs.getTimestamp(6);
            bc("getTimestamp BC", t, 44, 3, 15);
            eq("getTimestamp BC nanos", 500_000_000, t.getNanos());
            bc("getObject BC timestamp", (java.util.Date) rs.getObject(6), 44, 3, 15);

            // Calendar overloads: the fields are read in the zone of the Calendar.
            Calendar utc = Calendar.getInstance(TimeZone.getTimeZone("UTC"));
            Calendar tokyo = Calendar.getInstance(TimeZone.getTimeZone("Asia/Tokyo"));
            eq("getTimestamp(UTC)", Instant.parse("2024-02-29T10:00:00.123456Z"), rs.getTimestamp(2, utc).toInstant());
            eq("getTimestamp(Tokyo)", Instant.parse("2024-02-29T01:00:00.123456Z"), rs.getTimestamp("TS", tokyo).toInstant());
            eq("getDate(Tokyo)", Instant.parse("2024-02-28T15:00:00Z"), Instant.ofEpochMilli(rs.getDate(1, tokyo).getTime()));
            eq("getTime(UTC)", 10 * 3600_000L + 11 * 60_000 + 12_345, rs.getTime(3, utc).getTime());
            eq("getDate(null Calendar) is getDate", rs.getDate(1), rs.getDate(1, null));
        }

        // Setters.
        Calendar utc = Calendar.getInstance(TimeZone.getTimeZone("UTC"));
        Timestamp noonUtc = Timestamp.from(Instant.parse("2024-06-01T12:00:00Z"));   // 13:00 in London (BST)
        has("setTimestamp(UTC) sends the UTC fields", ps -> ps.setTimestamp(1, noonUtc, utc), "TIMESTAMP '2024-06-01 12:00:00.0'");
        has("setTimestamp(no Calendar) sends the default-zone fields", ps -> ps.setTimestamp(1, noonUtc), "TIMESTAMP '2024-06-01 13:00:00.0'");
        has("setDate(UTC)", ps -> ps.setDate(1, new Date(Instant.parse("2024-06-01T23:30:00Z").toEpochMilli()), utc), "DATE '2024-06-01'");
        has("setTime(UTC)", ps -> ps.setTime(1, new Time(Instant.parse("1970-01-01T10:11:12.345Z").toEpochMilli()), utc), "TIME '10:11:12.345'");
        has("setObject LocalDateTime keeps the fraction", ps -> ps.setObject(1, LocalDateTime.of(2024, 6, 1, 12, 0, 0, 500_000_000)),
            "TIMESTAMP '2024-06-01 12:00:00.5'");
        has("setObject OffsetDateTime is the instant", ps -> ps.setObject(1, OffsetDateTime.of(2024, 6, 1, 12, 0, 0, 0, ZoneOffset.ofHours(5))),
            "TIMESTAMP '2024-06-01 08:00:00.0'");
        has("setObject ZonedDateTime is the instant", ps -> ps.setObject(1, ZonedDateTime.of(2024, 6, 1, 12, 0, 0, 0, ZoneOffset.UTC)),
            "TIMESTAMP '2024-06-01 13:00:00.0'");
        has("setObject Instant", ps -> ps.setObject(1, Instant.parse("2024-06-01T12:00:00Z")), "TIMESTAMP '2024-06-01 13:00:00.0'");
        has("setObject Instant as TIMESTAMP", ps -> ps.setObject(1, Instant.parse("2024-06-01T12:00:00Z"), Types.TIMESTAMP),
            "TIMESTAMP '2024-06-01 13:00:00.0'");
        has("setObject OffsetTime is TIMETZ text", ps -> ps.setObject(1, OffsetTime.of(10, 0, 0, 0, ZoneOffset.ofHours(5))), "'10:00:00+05:00'");   // #685: always with seconds
        has("setObject LocalDate BC", ps -> ps.setObject(1, LocalDate.of(-43, 3, 15)), "DATE '0044-03-15 BC'");
        has("setObject LocalDateTime BC", ps -> ps.setObject(1, LocalDateTime.of(-43, 3, 15, 10, 0, 0, 500_000_000)),
            "TIMESTAMP '0044-03-15 10:00:00.5 BC'");
        has("setObject LocalDate year 0 is 1 BC", ps -> ps.setObject(1, LocalDate.of(0, 1, 1), Types.DATE), "DATE '0001-01-01 BC'");
        GregorianCalendar g = new GregorianCalendar();
        g.clear();
        g.set(Calendar.ERA, GregorianCalendar.BC);
        g.set(1, 0, 1);
        has("setDate of a BC java.sql.Date", ps -> ps.setDate(1, new Date(g.getTimeInMillis())), "DATE '0001-01-01 BC'");
        System.out.println("[OK] Temporal359Test: " + checks + " checks passed");
    }

    interface Bind { void on(PreparedStatement ps) throws SQLException; }
    interface Get { Object get() throws SQLException; }

    static void has(String what, Bind b, String want) throws SQLException {
        SmartWirePreparedStatement ps = new SmartWirePreparedStatement(null, null, "SELECT ?");
        b.on(ps);
        String sql = ps.render();
        if (!sql.contains(want)) throw new AssertionError(what + ": want [" + want + "] in [" + sql + "]");
        checks++;
    }

    static void bc(String what, java.util.Date d, int year, int month, int day) {
        GregorianCalendar g = new GregorianCalendar();
        g.setTime(d);
        if (g.get(Calendar.ERA) != GregorianCalendar.BC || g.get(Calendar.YEAR) != year
                || g.get(Calendar.MONTH) + 1 != month || g.get(Calendar.DAY_OF_MONTH) != day)
            throw new AssertionError(what + ": want " + year + "-" + month + "-" + day + " BC, got era " + g.get(Calendar.ERA)
                + " " + g.get(Calendar.YEAR) + "-" + (g.get(Calendar.MONTH) + 1) + "-" + g.get(Calendar.DAY_OF_MONTH));
        checks++;
    }

    static void state(String what, String want, Get g) {
        try { Object o = g.get(); throw new AssertionError(what + ": want SQLState " + want + ", got value " + o); }
        catch (SQLException e) {
            if (!want.equals(e.getSQLState())) throw new AssertionError(what + ": want " + want + ", got " + e.getSQLState() + " " + e.getMessage());
            checks++;
        }
    }

    static void eq(String what, Object want, Object got) {
        if (want == null ? got != null : !want.equals(got)) throw new AssertionError(what + ": want " + want + ", got " + got);
        checks++;
    }
}
