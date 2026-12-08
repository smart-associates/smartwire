package biz.smartassociates.smartwire.jdbc.proto;

/**
 * #357: the binary (dbos) decoder prints INTERVAL, DATE, TIMESTAMP and
 * NCHAR as the server prints them. Before the fix a negative interval lost
 * its sign, a BC date printed "0000-01-01" or "-043-03-15" (read back as an
 * AD date), and NCHAR(n) padded to n/4. Expected texts: the server's own
 * ::VARCHAR text on NPS 7.2 and 11.2 (issue #357). Live proof: Decode357E2E.
 */
public class Decode357Test {
    static int checks;
    static final long S = 1_000_000L, DAY = 86_400L * S;

    public static void main(String[] a) {
        eq("interval -04:05:06", "-04:05:06", WireConnection.fmtInterval(-(4 * 3600 + 5 * 60 + 6) * S, 0));
        eq("interval -0.5 s", "-00:00:00.5", WireConnection.fmtInterval(-S / 2, 0));
        eq("interval -1 day -02:00", "-1 day -02:00:00", WireConnection.fmtInterval(-DAY - 2 * 3600 * S, 0));
        eq("interval 04:05:06", "04:05:06", WireConnection.fmtInterval((4 * 3600 + 5 * 60 + 6) * S, 0));
        eq("interval 0", "00:00:00", WireConnection.fmtInterval(0, 0));
        // days since 2000-01-01
        eq("date 2000-01-01", "2000-01-01", WireConnection.fmtDate(0));
        eq("date 0001-01-01 AD", "0001-01-01", WireConnection.fmtDate(d(1, 1, 1)));
        eq("date 0001-12-31 BC", "0001-12-31 BC", WireConnection.fmtDate(d(0, 12, 31)));
        eq("date 0001-01-01 BC", "0001-01-01 BC", WireConnection.fmtDate(d(0, 1, 1)));
        eq("date 0044-03-15 BC", "0044-03-15 BC", WireConnection.fmtDate(d(-43, 3, 15)));
        eq("timestamp 0044-03-15 10:00 BC", "0044-03-15 10:00:00 BC",
            WireConnection.fmtTimestamp(d(-43, 3, 15) * DAY + 10 * 3600 * S));
        eq("timestamp 1999-12-31 23:59:59.5", "1999-12-31 23:59:59.5", WireConnection.fmtTimestamp(-S / 2));
        eq("nchar(10) abc", "abc       ", WireConnection.padNchar("abc", 10));
        eq("nchar(10) empty", "          ", WireConnection.padNchar("", 10));
        eq("nchar(40) ab", 40, WireConnection.padNchar("ab", 40).length());
        String emoji = new String(Character.toChars(0x1F600));   // one character, two UTF-16 units
        eq("nchar(5) emoji+a pads to 5 code points", emoji + "a   ", WireConnection.padNchar(emoji + "a", 5));
        String p = WireConnection.padNchar(emoji, 3);
        eq("nchar(3) emoji has 3 code points", 3, p.codePointCount(0, p.length()));
        System.out.println("[OK] Decode357Test: " + checks + " checks passed");
    }

    /** Days from 2000-01-01 to the proleptic Gregorian date (astronomical year). */
    static long d(int y, int m, int dd) {
        return java.time.LocalDate.of(y, m, dd).toEpochDay() - java.time.LocalDate.of(2000, 1, 1).toEpochDay();
    }

    static void eq(String l, Object w, Object g) {
        if (!w.equals(g)) throw new AssertionError(l + ": want [" + w + "] got [" + g + "]");
        checks++;
    }
}
