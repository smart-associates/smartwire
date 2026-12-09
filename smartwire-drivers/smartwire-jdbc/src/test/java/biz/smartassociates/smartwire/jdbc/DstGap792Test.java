package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.time.LocalDateTime;
import java.util.Calendar;
import java.util.GregorianCalendar;
import java.util.TimeZone;

/**
 * Offline checks for #792 part 2: a TIMESTAMP that falls in a daylight-saving
 * gap of the JVM zone (2024-03-31 02:30:00 in Europe/Paris) reads without an
 * exception. getTimestamp and getObject shift it forward, as
 * Timestamp.valueOf(LocalDateTime) does; getObject(c, LocalDateTime.class)
 * stays exact. A value that is invalid in every zone still throws 22007.
 */
public class DstGap792Test {
    static int checks;

    public static void main(String[] a) throws Exception {
        TimeZone.setDefault(TimeZone.getTimeZone("Europe/Paris"));
        LocalDateTime gap = LocalDateTime.of(2024, 3, 31, 2, 30);
        Timestamp want = Timestamp.valueOf(gap);   // the JDK result: 03:30 CEST
        FakeWire f = new FakeWire();
        f.P().T(new String[]{"TS", "D", "BAD"}, new int[]{1184, 1184, 1184})
            .D("2024-03-31 02:30:00", "2024-03-31 02:30:00.25", "2024-02-30 10:00:00").C("SELECT").Z();
        try (Statement st = f.connection().createStatement(); ResultSet rs = st.executeQuery("SELECT ...")) {
            rs.next();
            Timestamp t;
            try { t = rs.getTimestamp(1); } catch (SQLException e) { fail("getTimestamp threw: " + e); return; }
            expect("getTimestamp shifts forward as Timestamp.valueOf (got " + t + ")", want.equals(t));
            expect("getObject gives the same Timestamp", want.equals(rs.getObject(1)));
            expect("getObject(Timestamp.class) gives the same Timestamp", want.equals(rs.getObject(1, Timestamp.class)));
            expect("getObject(LocalDateTime.class) stays exact", gap.equals(rs.getObject(1, LocalDateTime.class)));
            Timestamp n = rs.getTimestamp(2);
            expect("the fraction survives the shift (got " + n + ")", n.getNanos() == 250_000_000
                && n.getTime() - 250 == want.getTime());
            Calendar paris = new GregorianCalendar(TimeZone.getTimeZone("Europe/Paris"));
            TimeZone.setDefault(TimeZone.getTimeZone("Europe/London"));
            try { rs.getTimestamp(1, paris); expect("getTimestamp(c, cal) in a gap of cal does not throw", true); }
            catch (SQLException e) { fail("getTimestamp(c, cal) threw: " + e); }
            try { rs.getTimestamp(3); fail("2024-02-30 read as a Timestamp"); }
            catch (SQLException e) { expect("an invalid date still throws 22007", "22007".equals(e.getSQLState())); }
        }
        // #805: a DATE whose midnight does not exist (Sao Paulo started DST at 00:00).
        TimeZone.setDefault(TimeZone.getTimeZone("America/Sao_Paulo"));
        FakeWire d = new FakeWire();
        d.P().T(new String[]{"D"}, new int[]{1082}).D("2018-11-04").C("SELECT").Z();
        try (Statement st = d.connection().createStatement(); ResultSet rs = st.executeQuery("SELECT ...")) {
            rs.next();
            Date wantD = Date.valueOf(java.time.LocalDate.of(2018, 11, 4));
            try { expect("getDate in a midnight gap = Date.valueOf (got " + rs.getDate(1) + ")", wantD.equals(rs.getDate(1))); }
            catch (SQLException e) { fail("getDate threw: " + e); }
            expect("getObject of the DATE gives the same Date", wantD.equals(rs.getObject(1)));
            expect("getObject(LocalDate.class) stays exact", java.time.LocalDate.of(2018, 11, 4).equals(rs.getObject(1, java.time.LocalDate.class)));
        }
        // #805: the Berlin gap of 2004.
        TimeZone.setDefault(TimeZone.getTimeZone("Europe/Berlin"));
        FakeWire b = new FakeWire();
        b.P().T(new String[]{"TS"}, new int[]{1184}).D("2004-03-28 02:30:00").C("SELECT").Z();
        try (Statement st = b.connection().createStatement(); ResultSet rs = st.executeQuery("SELECT ...")) {
            rs.next();
            Timestamp wantB = Timestamp.valueOf(LocalDateTime.of(2004, 3, 28, 2, 30));
            try { expect("Berlin 2004-03-28 02:30 = Timestamp.valueOf (got " + rs.getTimestamp(1) + ")", wantB.equals(rs.getTimestamp(1))); }
            catch (SQLException e) { fail("Berlin getTimestamp threw: " + e); }
            expect("Berlin getObject gives the same Timestamp", wantB.equals(rs.getObject(1)));
        }
        System.out.println("PASS DstGap792Test: " + checks + " checks");
    }

    static void expect(String what, boolean ok) {
        if (!ok) fail(what);
        checks++;
        System.out.println("ok   " + what);
    }

    static void fail(String what) { System.out.println("FAIL " + what); System.exit(1); }
}
