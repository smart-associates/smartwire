package biz.smartassociates.smartwire.jdbc.proto;

import java.math.BigDecimal;
import java.math.BigInteger;
import java.util.Locale;
import java.util.Random;

/**
 * Decode-speed pass, the wire half: the date, time, timestamp and NUMERIC
 * texts, and the in-place text decoders, must equal the texts of the code
 * before the pass. That code (String.format, BigInteger) is copied below as
 * the oracle and run over boundary values and a random sample, negative
 * inputs included. Plain main(), no appliance.
 */
public class RowDecodeFmtTest {
    static int checks;

    // ---- the code before the pass ------------------------------------------
    static long date2j(int y, int m, int d) {
        int m12 = (m - 14) / 12;
        return (1461L * (y + 4800 + m12)) / 4 + (367L * (m - 2 - 12 * m12)) / 12 - (3L * ((y + 4900 + m12) / 100)) / 4 + d - 32075;
    }

    static int[] j2date(long jd) {
        long l = jd + 68569, n = (4 * l) / 146097; l -= (146097 * n + 3) / 4;
        long i = (4000 * (l + 1)) / 1461001; l += 31 - (1461 * i) / 4;
        long j = (80 * l) / 2447, day = l - (2447 * j) / 80; l = j / 11;
        long month = (j + 2) - 12 * l, year = 100 * (n - 49) + i + l;
        return new int[]{(int) year, (int) month, (int) day};
    }

    static String refDate(long days) {
        int[] ymd = j2date(days + date2j(2000, 1, 1));
        return ymd[0] > 0 ? String.format(Locale.ROOT, "%04d-%02d-%02d", ymd[0], ymd[1], ymd[2])
                          : String.format(Locale.ROOT, "%04d-%02d-%02d BC", 1 - ymd[0], ymd[1], ymd[2]);
    }

    static String refTime(long micros) {
        long s = micros / 1_000_000L, frac = micros % 1_000_000L;
        String t = String.format(Locale.ROOT, "%02d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60);
        return frac != 0 ? t + String.format(Locale.ROOT, ".%06d", frac).replaceAll("0+$", "") : t;
    }

    static String refTimestamp(long us) {
        long days = us / 86_400_000_000L, rem = us % 86_400_000_000L;
        if (rem < 0) { rem += 86_400_000_000L; days--; }
        String d = refDate(days);
        boolean bc = d.endsWith(" BC");
        if (bc) d = d.substring(0, d.length() - 3);
        return d + " " + refTime(rem) + (bc ? " BC" : "");
    }

    static String refNumeric(byte[] rec, int p, int size) {
        int prec = (size >> 8) & 0x7F, scale = size & 0xFF;
        int words = prec <= 9 ? 1 : prec <= 18 ? 2 : 4;
        byte[] be = new byte[words * 4];
        for (int w = 0; w < words; w++) {
            int v = (rec[p + w * 4] & 0xFF) | ((rec[p + w * 4 + 1] & 0xFF) << 8) | ((rec[p + w * 4 + 2] & 0xFF) << 16) | ((rec[p + w * 4 + 3] & 0xFF) << 24);
            be[w * 4] = (byte) (v >>> 24); be[w * 4 + 1] = (byte) (v >>> 16); be[w * 4 + 2] = (byte) (v >>> 8); be[w * 4 + 3] = (byte) v;
        }
        return new BigDecimal(new BigInteger(be), scale).toPlainString();
    }

    public static void main(String[] a) throws Exception {
        Random rnd = new Random(1117);

        // ---- dates: every day of 0001-01-01 BC .. 9999 in steps, plus the boundaries
        long first = -800_000, last = 3_700_000;
        for (long d = first; d <= last; d += 7) eq("date " + d, refDate(d), WireConnection.fmtDate(d));
        for (long d : new long[]{0, -1, 1, -730_119, -730_120, -730_485, -730_486, 365, 366, -36_525, 2_921_939, 2_922_000, 11_000_000, -2_000_000})
            eq("date " + d, refDate(d), WireConnection.fmtDate(d));
        for (int i = 0; i < 20000; i++) { long d = rnd.nextInt(6_000_000) - 2_500_000; eq("date " + d, refDate(d), WireConnection.fmtDate(d)); }

        // ---- times: whole seconds, fractions with and without trailing zeros, the day end, a negative input
        long[] t = {0, 1, 10, 100, 1000, 10_000, 100_000, 999_999, 1_000_000, 1_500_000, 59_999_999, 3_600_000_000L, 86_399_999_999L, 86_400_000_000L,
            -1, -1_000_000, -1_500_000, -86_400_000_000L, 360_000_000_000L, 100L * 3600 * 1_000_000};
        for (long m : t) eq("time " + m, refTime(m), WireConnection.fmtTime(m));
        for (int i = 0; i < 50000; i++) {
            long m = (long) (rnd.nextDouble() * 86_400_000_000L);
            if (i % 3 == 0) m = m / 1000 * 1000;
            if (i % 5 == 0) m = m / 1_000_000 * 1_000_000;
            eq("time " + m, refTime(m), WireConnection.fmtTime(m));
        }

        // ---- timestamps: before and after 2000, BC, microseconds
        long[] ts = {0, -1, 1, 86_400_000_000L - 1, -86_400_000_000L, -86_400_000_000L - 1, -63_113_904_000_000_000L, -126_000_000_000_000_000L,
            -26_000_000_000_000_000L, 5_000_000_000_000_000L, 283_000_000_000_000_000L};
        for (long m : ts) eq("timestamp " + m, refTimestamp(m), WireConnection.fmtTimestamp(m));
        for (int i = 0; i < 50000; i++) {
            long m = (long) ((rnd.nextDouble() - 0.5) * 2 * 3.0e17);
            if (i % 4 == 0) m = m / 1_000_000 * 1_000_000;
            eq("timestamp " + m, refTimestamp(m), WireConnection.fmtTimestamp(m));
        }

        // ---- numeric: one, two and four words, both signs, every scale
        int[][] shapes = {{4, 0}, {4, 2}, {9, 0}, {9, 9}, {9, 4}, {18, 0}, {18, 4}, {18, 18}, {10, 3}, {19, 0}, {30, 10}, {38, 0}, {38, 38}, {38, 10}};
        for (int[] sh : shapes) {
            int size = (sh[0] << 8) | sh[1];
            int words = sh[0] <= 9 ? 1 : sh[0] <= 18 ? 2 : 4;
            BigInteger max = BigInteger.TEN.pow(sh[0]).subtract(BigInteger.ONE);
            for (int i = 0; i < 3000; i++) {
                BigInteger v;
                switch (i) {
                    case 0: v = BigInteger.ZERO; break;
                    case 1: v = BigInteger.ONE; break;
                    case 2: v = BigInteger.ONE.negate(); break;
                    case 3: v = max; break;
                    case 4: v = max.negate(); break;
                    default: v = new BigInteger(Math.max(1, rnd.nextInt(max.bitLength() + 1)), rnd).mod(max.add(BigInteger.ONE));
                              if (rnd.nextBoolean()) v = v.negate();
                }
                byte[] be = v.toByteArray();
                byte[] full = new byte[words * 4];
                java.util.Arrays.fill(full, (byte) (v.signum() < 0 ? 0xFF : 0));
                System.arraycopy(be, 0, full, full.length - be.length, be.length);
                byte[] rec = new byte[3 + words * 4];   // an odd offset: no alignment is assumed
                for (int w = 0; w < words; w++)
                    for (int k = 0; k < 4; k++) rec[3 + w * 4 + k] = full[w * 4 + 3 - k];
                eq("numeric " + sh[0] + "," + sh[1] + " " + v, refNumeric(rec, 3, size), WireConnection.numericText(rec, 3, size));
                eq("numeric value " + v, new BigDecimal(v, sh[1]).toPlainString(), WireConnection.numericText(rec, 3, size));
            }
        }
        // A 64-bit value whose low word has the top bit set must not sign-extend into the high word.
        // Most significant word first: word 0 = 0x00000001, word 1 = 0xFFFFFFFF -> 8589934591.
        byte[] w2 = {1, 0, 0, 0, (byte) 0xFF, (byte) 0xFF, (byte) 0xFF, (byte) 0xFF};
        eq("numeric 2^33-1", "8589934591", WireConnection.numericText(w2, 0, 18 << 8));
        eq("numeric 2^33-1 as the old code", refNumeric(w2, 0, 18 << 8), WireConnection.numericText(w2, 0, 18 << 8));

        // ---- the in-place text decoders equal the array ones
        byte[] mixed = {'a', (byte) 0xA4, 'b', (byte) 0xA6, (byte) 0xB8, (byte) 0xBD, 'z', (byte) 0xE9};
        byte[] big = new byte[mixed.length + 6];
        System.arraycopy(mixed, 0, big, 3, mixed.length);
        big[0] = (byte) 0xFF; big[1] = (byte) 0xFE; big[2] = (byte) 0x80; big[big.length - 1] = (byte) 0xFF;
        eq("latin9 in place", Latin9.decode(mixed), Latin9.decode(big, 3, mixed.length));
        byte[] ascii = "plain ascii".getBytes("US-ASCII");
        byte[] aw = new byte[ascii.length + 4];
        System.arraycopy(ascii, 0, aw, 2, ascii.length); aw[0] = (byte) 0xC3; aw[aw.length - 1] = (byte) 0xC3;
        eq("latin9 ascii in place", "plain ascii", Latin9.decode(aw, 2, ascii.length));
        eq("latin9 empty in place", "", Latin9.decode(aw, 2, 0));
        byte[] u8 = "héllo € 😀".getBytes("UTF-8");
        byte[] uw = new byte[u8.length + 4];
        System.arraycopy(u8, 0, uw, 2, u8.length); uw[0] = (byte) 0xFF; uw[uw.length - 1] = (byte) 0xFF;
        eq("utf8 in place", "héllo € 😀", Latin9.utf8(uw, 2, u8.length));
        eq("utf8 ascii in place", "plain ascii", Latin9.utf8(aw, 2, ascii.length));
        // A bad byte INSIDE the window must still throw (#996), and a bad byte OUTSIDE it must not.
        byte[] bad = {'a', (byte) 0xFF, 'b'};
        try { Latin9.utf8(bad, 0, 3); throw new AssertionError("a bad UTF-8 byte must throw"); }
        catch (java.nio.charset.CharacterCodingException expected) { checks++; }
        eq("utf8 window ends before the bad byte", "a", Latin9.utf8(bad, 0, 1));
        System.out.println("[OK] RowDecodeFmtTest: " + checks + " checks passed");
    }

    static void eq(String l, Object w, Object g) {
        if (!w.equals(g)) throw new AssertionError(l + ": want [" + w + "] got [" + g + "]");
        checks++;
    }
}
