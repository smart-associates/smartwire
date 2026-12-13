package biz.smartassociates.smartwire.jdbc;

import java.sql.Date;
import java.sql.Timestamp;
import java.util.Calendar;
import java.util.GregorianCalendar;
import java.util.Random;
import java.util.TimeZone;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Decode-speed pass, the Temporal half: the hand reader of date and timestamp
 * text and the reused calendars must give what the code before the pass gave.
 * The "before" code is copied below as the oracle (a regex, and two new
 * calendars for each value). Both run over valid texts, invalid texts, BC,
 * the 1582 calendar cutover, daylight-saving gaps and several zones, in a
 * random order so that the zone calendar of a thread is renewed many times.
 * Plain main(), no appliance.
 */
public class RowDecodeOracleTest {
    static int checks;

    // ---- the code before the pass ------------------------------------------
    private static final Pattern TEXT = Pattern.compile(
        "^(\\d{4,})-(\\d{2})-(\\d{2})(?:[ T](\\d{2}):(\\d{2}):(\\d{2})(?:\\.(\\d{1,9}))?)?( BC)?$");

    /** {year, month, day, hour, minute, second, nano, hasTime} or null; an exception as its class name. */
    static Object refParse(String t) {
        try {
            Matcher m = TEXT.matcher(t);
            if (!m.matches()) return null;
            int[] f = new int[8];
            int y = Integer.parseInt(m.group(1));
            f[0] = m.group(8) != null ? 1 - y : y;
            f[1] = Integer.parseInt(m.group(2));
            f[2] = Integer.parseInt(m.group(3));
            if (m.group(4) != null) {
                f[7] = 1;
                f[3] = Integer.parseInt(m.group(4));
                f[4] = Integer.parseInt(m.group(5));
                f[5] = Integer.parseInt(m.group(6));
                if (m.group(7) != null) f[6] = Integer.parseInt((m.group(7) + "00000000").substring(0, 9));
            }
            return java.util.Arrays.toString(f);
        } catch (RuntimeException e) { return e.getClass().getName(); }
    }

    static Object newParse(String t) {
        try {
            Temporal.Fields f = Temporal.parse(t);
            if (f == null) return null;
            return java.util.Arrays.toString(new int[]{f.year, f.month, f.day, f.hour, f.minute, f.second, f.nano, f.hasTime ? 1 : 0});
        } catch (RuntimeException e) { return e.getClass().getName(); }
    }

    private static final TimeZone UTC = TimeZone.getTimeZone("UTC");

    private static long refMillis(int year, int month, int day, int h, int mi, int s, int ms, TimeZone tz) {
        set(new GregorianCalendar(UTC), false, year, month, day, h, mi, s, ms).getTimeInMillis();
        return set(new GregorianCalendar(tz), true, year, month, day, h, mi, s, ms).getTimeInMillis();
    }

    private static GregorianCalendar set(GregorianCalendar g, boolean lenient, int year, int month, int day, int h, int mi, int s, int ms) {
        g.clear();
        g.setLenient(lenient);
        g.set(Calendar.ERA, year <= 0 ? GregorianCalendar.BC : GregorianCalendar.AD);
        g.set(Calendar.YEAR, year <= 0 ? 1 - year : year);
        g.set(Calendar.MONTH, month - 1);
        g.set(Calendar.DAY_OF_MONTH, day);
        g.set(Calendar.HOUR_OF_DAY, h);
        g.set(Calendar.MINUTE, mi);
        g.set(Calendar.SECOND, s);
        g.set(Calendar.MILLISECOND, ms);
        return g;
    }

    /** The instant, or the exception class, of the old code. */
    static Object refInstant(Temporal.Fields f, Calendar cal, boolean timestamp) {
        try {
            TimeZone tz = cal == null ? TimeZone.getDefault() : cal.getTimeZone();
            long ms = timestamp ? refMillis(f.year, f.month, f.day, f.hour, f.minute, f.second, 0, tz)
                                : refMillis(f.year, f.month, f.day, 0, 0, 0, 0, tz);
            return ms;
        } catch (RuntimeException e) { return e.getClass().getName(); }
    }

    static Object newInstant(Temporal.Fields f, Calendar cal, boolean timestamp) {
        try { return timestamp ? Temporal.timestamp(f, cal).getTime() : Temporal.date(f, cal).getTime(); }
        catch (RuntimeException e) { return e.getClass().getName(); }
    }

    public static void main(String[] a) {
        Random rnd = new Random(1117);

        // ---- the text reader
        String[] fixed = {
            "2024-02-29", "2024-02-29 10:00:00", "2024-02-29 10:00:00.1", "2024-02-29 10:00:00.123456", "2024-02-29 10:00:00.123456789",
            "2024-02-29 10:00:00.1234567890", "2024-02-29T10:00:00", "2024-02-29T10:00:00.5", "2024-02-29 10:00:00.", "2024-02-29 10:00",
            "0044-03-15 BC", "0044-03-15 10:00:00.5 BC", "0044-03-15 10:00:00 BC", "0044-03-15 bc", "0044-03-15BC", "0044-03-15  BC",
            "12345-01-01", "123-01-01", "12345-01-01 00:00:00", "99999999999-01-01", "2024-1-01", "2024-01-1", "2024/01/01", "2024-01-01 ",
            " 2024-01-01", "", "x", "2024", "2024-01-01 1:00:00", "2024-01-01 10-00-00", "2024-01-01 10:00:00Z", "2024-01-01 10:00:00+01",
            "٢٠٢٤-01-01", "2024-13-45", "2024-02-30", "2024-01-01 25:61:61", "0000-01-01", "0001-01-01 BC",
            "2024-02-29 10:00:00.000000001", "2024-02-29 10:00:00.999999999", "2024-02-29 10:00:00.0", "2024-02-29 BC", "2024-02-29 10:00:00 B",
        };
        for (String t : fixed) eq("parse [" + t + "]", refParse(t), newParse(t));
        for (int i = 0; i < 20000; i++) {
            StringBuilder sb = new StringBuilder();
            sb.append(String.format("%04d-%02d-%02d", rnd.nextInt(10000), rnd.nextInt(14), rnd.nextInt(33)));
            if (rnd.nextInt(3) > 0) {
                sb.append(rnd.nextInt(8) == 0 ? 'T' : ' ').append(String.format("%02d:%02d:%02d", rnd.nextInt(26), rnd.nextInt(62), rnd.nextInt(62)));
                if (rnd.nextBoolean()) { sb.append('.'); for (int k = rnd.nextInt(11); k > 0; k--) sb.append((char) ('0' + rnd.nextInt(10))); }
            }
            if (rnd.nextInt(4) == 0) sb.append(" BC");
            if (rnd.nextInt(30) == 0) sb.setCharAt(rnd.nextInt(sb.length()), "x -:.T0".charAt(rnd.nextInt(7)));
            String t = sb.toString();
            eq("parse random [" + t + "]", refParse(t), newParse(t));
        }

        // ---- the instants
        String[] zones = {"UTC", "Europe/London", "Europe/Paris", "America/New_York", "Australia/Lord_Howe", "Asia/Kolkata", "Asia/Tokyo", "Pacific/Apia"};
        TimeZone.setDefault(TimeZone.getTimeZone("Europe/Paris"));
        int[][] edge = {
            {2024, 3, 31, 2, 30, 0}, {2024, 10, 27, 2, 30, 0}, {2024, 3, 10, 2, 30, 0}, {2024, 11, 3, 1, 30, 0}, {1582, 10, 4, 0, 0, 0},
            {1582, 10, 10, 12, 0, 0}, {1582, 10, 15, 0, 0, 0}, {1583, 2, 28, 23, 59, 59}, {1900, 1, 1, 0, 0, 0}, {1969, 12, 31, 23, 59, 59},
            {2024, 2, 30, 0, 0, 0}, {2023, 2, 29, 0, 0, 0}, {1900, 2, 29, 0, 0, 0}, {2000, 2, 29, 0, 0, 0}, {2024, 1, 1, 24, 0, 0}, {2024, 1, 1, 0, 60, 0},
            {2024, 0, 10, 0, 0, 0}, {2024, 13, 10, 0, 0, 0}, {2024, 1, 0, 0, 0, 0}, {2024, 1, 29, 0, 0, 0}, {-43, 3, 15, 10, 0, 0}, {0, 1, 1, 0, 0, 0},
            {1, 1, 1, 0, 0, 0}, {9999, 12, 31, 23, 59, 59}, {12345, 6, 7, 8, 9, 10}, {2011, 12, 30, 12, 0, 0}, {2011, 12, 29, 12, 0, 0},
        };
        int n = 0;
        for (int i = 0; i < 60000; i++) {
            Temporal.Fields f = new Temporal.Fields();
            if (i < edge.length * zones.length) {
                int[] e = edge[i % edge.length];
                f.year = e[0]; f.month = e[1]; f.day = e[2]; f.hour = e[3]; f.minute = e[4]; f.second = e[5];
            } else {
                f.year = rnd.nextInt(10) == 0 ? rnd.nextInt(400) - 200 : 1580 + rnd.nextInt(600);
                f.month = 1 + rnd.nextInt(12) + (rnd.nextInt(40) == 0 ? 1 : 0);
                f.day = 1 + rnd.nextInt(rnd.nextInt(4) == 0 ? 31 : 28);
                f.hour = rnd.nextInt(24) + (rnd.nextInt(60) == 0 ? 1 : 0); f.minute = rnd.nextInt(60); f.second = rnd.nextInt(60);
            }
            f.hasTime = true;
            Calendar cal = rnd.nextInt(3) == 0 ? null : Calendar.getInstance(TimeZone.getTimeZone(zones[rnd.nextInt(zones.length)]));
            if (rnd.nextInt(50) == 0) TimeZone.setDefault(TimeZone.getTimeZone(zones[rnd.nextInt(zones.length)]));
            for (boolean ts : new boolean[]{true, false}) {
                Object w = refInstant(f, cal, ts), g = newInstant(f, cal, ts);
                if (!w.equals(g)) throw new AssertionError("instant " + java.util.Arrays.asList(f.year, f.month, f.day, f.hour, f.minute, f.second)
                    + " zone " + (cal == null ? TimeZone.getDefault().getID() : cal.getTimeZone().getID()) + " ts=" + ts + ": want " + w + " got " + g);
                checks++; n++;
            }
        }
        // A thread of its own has its own calendars (no state is shared).
        Thread[] th = new Thread[4];
        final Throwable[] bad = new Throwable[1];
        for (int k = 0; k < th.length; k++) {
            final int seed = k;
            th[k] = new Thread(() -> {
                try {
                    Random r = new Random(seed);
                    for (int i = 0; i < 5000; i++) {
                        Temporal.Fields f = new Temporal.Fields();
                        f.year = 1990 + r.nextInt(40); f.month = 1 + r.nextInt(12); f.day = 1 + r.nextInt(28); f.hour = r.nextInt(24);
                        Calendar cal = Calendar.getInstance(TimeZone.getTimeZone(zones[r.nextInt(zones.length)]));
                        eq("thread instant", refInstant(f, cal, true), newInstant(f, cal, true));
                    }
                } catch (Throwable t) { bad[0] = t; }
            });
            th[k].start();
        }
        for (Thread t : th) { try { t.join(); } catch (InterruptedException e) { throw new RuntimeException(e); } }
        if (bad[0] != null) throw new AssertionError("a thread failed", bad[0]);
        System.out.println("[OK] RowDecodeOracleTest: " + checks + " checks passed (" + n + " instants)");
    }

    static synchronized void eq(String l, Object w, Object g) {
        if (w == null ? g != null : !w.equals(g)) throw new AssertionError(l + ": want [" + w + "] got [" + g + "]");
        checks++;
    }
}
