package biz.smartassociates.smartwire.jdbc;

import java.sql.Date;
import java.sql.Time;
import java.sql.Timestamp;
import java.util.Calendar;
import java.util.GregorianCalendar;
import java.util.TimeZone;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * #359: date and time conversions between the NPS text form and the JDBC
 * and java.time types, with the era.
 *
 * <p>NPS writes a BC value as "0044-03-15 BC" (#357). java.sql.Date and
 * Timestamp have no era field, but their millisecond value can lie before
 * year 1: a GregorianCalendar with ERA=BC gives it. java.time uses the
 * proleptic year, where 1 BC is year 0 and 44 BC is year -43.
 *
 * <p>The java.sql types keep the field values (year, month, day, hour, ...)
 * of the server text in a time zone: the JVM default zone, or the zone of the
 * Calendar that the caller gives (JDBC Calendar overloads).
 */
final class Temporal {
    private Temporal() { }

    /** yyyy-mm-dd, then optional hh:mm:ss[.f], then optional " BC". */
    private static final Pattern TEXT = Pattern.compile(
        "^(\\d{4,})-(\\d{2})-(\\d{2})(?:[ T](\\d{2}):(\\d{2}):(\\d{2})(?:\\.(\\d{1,9}))?)?( BC)?$");

    /** The fields of one server value. year is proleptic: 1 BC is 0. */
    static final class Fields {
        int year, month, day, hour, minute, second, nano;
        boolean hasTime;
    }

    /** The fields of t, or null when t is not a date or timestamp text. */
    static Fields parse(String t) {
        // Speed (SELECT * decode): the regex cost more than the rest of a date or timestamp read.
        // The hand reader takes the exact shape the server sends. Any other text, valid or not,
        // goes to the regex below, so the accepted texts and the fields do not change.
        Fields q = parseFast(t);
        if (q != null) return q;
        Matcher m = TEXT.matcher(t);
        if (!m.matches()) return null;
        Fields f = new Fields();
        int y = Integer.parseInt(m.group(1));
        f.year = m.group(8) != null ? 1 - y : y;
        f.month = Integer.parseInt(m.group(2));
        f.day = Integer.parseInt(m.group(3));
        if (m.group(4) != null) {
            f.hasTime = true;
            f.hour = Integer.parseInt(m.group(4));
            f.minute = Integer.parseInt(m.group(5));
            f.second = Integer.parseInt(m.group(6));
            if (m.group(7) != null) f.nano = Integer.parseInt((m.group(7) + "00000000").substring(0, 9));
        }
        return f;
    }

    private static int dig(String t, int i) {
        int c = t.charAt(i) - '0';
        return c >= 0 && c <= 9 ? c : -1;
    }

    /** A two-digit number at i, or -1. */
    private static int two(String t, int i) {
        int a = dig(t, i), b = dig(t, i + 1);
        return a < 0 || b < 0 ? -1 : a * 10 + b;
    }

    /** yyyy-mm-dd[ hh:mm:ss[.f1..f9]][ BC] with a four-digit year, or null (the caller then uses the regex). */
    private static Fields parseFast(String t) {
        int n = t.length();
        if (n < 10 || t.charAt(4) != '-' || t.charAt(7) != '-') return null;
        int y0 = dig(t, 0), y1 = dig(t, 1), y2 = dig(t, 2), y3 = dig(t, 3);
        int mo = two(t, 5), d = two(t, 8);
        if ((y0 | y1 | y2 | y3 | mo | d) < 0) return null;
        Fields f = new Fields();
        int y = ((y0 * 10 + y1) * 10 + y2) * 10 + y3;
        f.month = mo; f.day = d;
        int i = 10;
        if (i < n && (t.charAt(i) == ' ' || t.charAt(i) == 'T') && n >= i + 9) {
            if (t.charAt(i + 3) != ':' || t.charAt(i + 6) != ':') return null;
            int h = two(t, i + 1), mi = two(t, i + 4), s = two(t, i + 7);
            if ((h | mi | s) < 0) return null;
            f.hasTime = true; f.hour = h; f.minute = mi; f.second = s;
            i += 9;
            if (i < n && t.charAt(i) == '.') {
                int k = 0, v = 0;
                for (i++; i < n && k < 9; i++) {
                    int c = dig(t, i);
                    if (c < 0) break;
                    v = v * 10 + c; k++;
                }
                if (k == 0) return null;
                for (int j = k; j < 9; j++) v *= 10;
                f.nano = v;
            }
        }
        boolean bc = false;
        if (i < n) {
            if (n - i == 3 && t.charAt(i) == ' ' && t.charAt(i + 1) == 'B' && t.charAt(i + 2) == 'C') bc = true;
            else return null;
        }
        f.year = bc ? 1 - y : y;
        return f;
    }

    static java.time.LocalDate localDate(Fields f) { return java.time.LocalDate.of(f.year, f.month, f.day); }

    static java.time.LocalDateTime localDateTime(Fields f) {
        return java.time.LocalDateTime.of(f.year, f.month, f.day, f.hour, f.minute, f.second, f.nano);
    }

    /**
     * The instant of the fields in zone tz. A field out of range (February 30,
     * hour 25) throws IllegalArgumentException.
     *
     * #792: NPS TIMESTAMP has no zone, so a stored value can fall in a
     * daylight-saving gap of tz (2024-03-31 02:30 in Europe/Paris). The strict
     * calendar threw on it, and the row could not be read. The fields are now
     * checked in UTC, which has no gap, and the instant comes from a lenient
     * calendar in tz. In a gap the lenient calendar shifts the time forward
     * by the gap (02:30 gives 03:30 CEST), the same as the JDK
     * Timestamp.valueOf(LocalDateTime) and pgjdbc. getObject(c,
     * LocalDateTime.class) does not use this method and stays exact.
     */
    private static long millis(int year, int month, int day, int h, int mi, int s, int ms, TimeZone tz) {
        // The strict check of the fields. A date after the calendar cutover (1582) with day 1..28 and a
        // time in range cannot fail it, so that case skips the check; any other value still gets it.
        boolean plain = year >= 1583 && month >= 1 && month <= 12 && day >= 1 && day <= 28
            && h >= 0 && h <= 23 && mi >= 0 && mi <= 59 && s >= 0 && s <= 59 && ms >= 0 && ms <= 999;
        if (!plain) set(UTC_CAL.get(), false, year, month, day, h, mi, s, ms).getTimeInMillis();
        return set(zoneCalendar(tz), true, year, month, day, h, mi, s, ms).getTimeInMillis();
    }

    // Speed (SELECT * decode): two new GregorianCalendar objects for each date or timestamp read cost
    // more than the rest of the read. A calendar is cleared by set() before each use, so one per
    // thread gives the same instants. The zone calendar is renewed when the zone changes.
    private static final TimeZone UTC = TimeZone.getTimeZone("UTC");
    private static final ThreadLocal<GregorianCalendar> UTC_CAL = ThreadLocal.withInitial(() -> new GregorianCalendar(UTC));
    private static final ThreadLocal<GregorianCalendar> ZONE_CAL = new ThreadLocal<>();

    private static GregorianCalendar zoneCalendar(TimeZone tz) {
        GregorianCalendar g = ZONE_CAL.get();
        if (g == null || !g.getTimeZone().equals(tz)) { g = new GregorianCalendar(tz); ZONE_CAL.set(g); }
        return g;
    }

    private static GregorianCalendar set(GregorianCalendar g, boolean lenient,
                                         int year, int month, int day, int h, int mi, int s, int ms) {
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

    private static TimeZone zone(Calendar cal) { return cal == null ? TimeZone.getDefault() : cal.getTimeZone(); }

    static Date date(Fields f, Calendar cal) {
        return new Date(millis(f.year, f.month, f.day, 0, 0, 0, 0, zone(cal)));
    }

    static Timestamp timestamp(Fields f, Calendar cal) {
        Timestamp ts = new Timestamp(millis(f.year, f.month, f.day, f.hour, f.minute, f.second, 0, zone(cal)));
        ts.setNanos(f.nano);
        return ts;
    }

    /** A time of day on 1970-01-01 in the zone of cal, with the milliseconds. */
    static Time time(java.time.LocalTime t, Calendar cal) {
        return new Time(millis(1970, 1, 1, t.getHour(), t.getMinute(), t.getSecond(), t.getNano() / 1_000_000, zone(cal)));
    }

    static Date date(java.time.LocalDate d) {
        return new Date(millis(d.getYear(), d.getMonthValue(), d.getDayOfMonth(), 0, 0, 0, 0, TimeZone.getDefault()));
    }

    static Timestamp timestamp(java.time.LocalDateTime d) {
        Timestamp ts = new Timestamp(millis(d.getYear(), d.getMonthValue(), d.getDayOfMonth(),
            d.getHour(), d.getMinute(), d.getSecond(), 0, TimeZone.getDefault()));
        ts.setNanos(d.getNano());
        return ts;
    }

    /** The fields of the instant ms in zone tz (proleptic year). */
    static Fields fields(long ms, TimeZone tz) {
        GregorianCalendar g = new GregorianCalendar(tz);
        g.setTimeInMillis(ms);
        Fields f = new Fields();
        int y = g.get(Calendar.YEAR);
        f.year = g.get(Calendar.ERA) == GregorianCalendar.BC ? 1 - y : y;
        f.month = g.get(Calendar.MONTH) + 1;
        f.day = g.get(Calendar.DAY_OF_MONTH);
        f.hour = g.get(Calendar.HOUR_OF_DAY);
        f.minute = g.get(Calendar.MINUTE);
        f.second = g.get(Calendar.SECOND);
        f.nano = g.get(Calendar.MILLISECOND) * 1_000_000;
        f.hasTime = true;
        return f;
    }

    /**
     * The same instant moved so that its fields in the JVM default zone are
     * the fields it has in the zone of cal. literal() renders the fields in
     * the default zone, so the server stores the fields of the cal zone.
     */
    static long rezone(long ms, Calendar cal) {
        if (cal == null) return ms;
        Fields f = fields(ms, cal.getTimeZone());
        return millis(f.year, f.month, f.day, f.hour, f.minute, f.second, f.nano / 1_000_000, TimeZone.getDefault());
    }

    /** "yyyy-mm-dd" or "yyyy-mm-dd BC": the text NPS reads. */
    static String dateText(Date d) {
        Fields f = fields(d.getTime(), TimeZone.getDefault());
        return ymd(f);
    }

    static boolean isBc(java.util.Date d) { return fields(d.getTime(), TimeZone.getDefault()).year <= 0; }

    /** "yyyy-mm-dd hh:mm:ss[.fffffffff]" with " BC" for a BC value. */
    static String timestampText(Timestamp ts) {
        Fields f = fields(ts.getTime(), TimeZone.getDefault());
        String s = String.format(java.util.Locale.ROOT, "%04d-%02d-%02d %02d:%02d:%02d", f.year <= 0 ? 1 - f.year : f.year,
            f.month, f.day, f.hour, f.minute, f.second);
        if (ts.getNanos() != 0) {
            String n = String.format(java.util.Locale.ROOT, "%09d", ts.getNanos()).replaceAll("0+$", "");
            s += "." + n;
        }
        return f.year <= 0 ? s + " BC" : s;
    }

    private static String ymd(Fields f) {
        String s = String.format(java.util.Locale.ROOT, "%04d-%02d-%02d", f.year <= 0 ? 1 - f.year : f.year, f.month, f.day);
        return f.year <= 0 ? s + " BC" : s;
    }
}
