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
        set(new GregorianCalendar(UTC), false, year, month, day, h, mi, s, ms).getTimeInMillis();
        return set(new GregorianCalendar(tz), true, year, month, day, h, mi, s, ms).getTimeInMillis();
    }

    private static final TimeZone UTC = TimeZone.getTimeZone("UTC");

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
