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
        System.out.println("PASS DstGap792Test: " + checks + " checks");
    }

    static void expect(String what, boolean ok) {
        if (!ok) fail(what);
        checks++;
        System.out.println("ok   " + what);
    }

    static void fail(String what) { System.out.println("FAIL " + what); System.exit(1); }
}
