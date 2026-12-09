package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;

/**
 * #674: a query with no FROM clause (a text row) gave getBytes of VARBINARY
 * as the 7 bytes of the text X'00FF' and getString of BOOLEAN as "t". The
 * table path gives 00 FF and "true". The server texts are from NPS 7.2 and 11.2.
 */
public class NoFrom674Test {
    static int failures = 0;
    static void check(boolean ok, String what) {
        System.out.println((ok ? "PASS " : "FAIL ") + what);
        if (!ok) failures++;
    }
    static byte[] b(String s) { return s.getBytes(StandardCharsets.US_ASCII); }

    public static void main(String[] args) throws Exception {
        for (boolean utf8 : new boolean[]{true, false}) {
            String vb = WireConnection.decodeCell(2568, b("X'00FF'"), utf8);
            check(Arrays.equals(new byte[]{0, (byte) 0xFF}, vb.getBytes(StandardCharsets.ISO_8859_1)), "#674 VARBINARY X'00FF' decodes to 00 FF (utf8=" + utf8 + ")");
            check("".equals(WireConnection.decodeCell(2568, b("X''"), utf8)), "#674 VARBINARY X'' is empty");
            check("true".equals(WireConnection.decodeCell(16, b("t"), utf8)), "#674 BOOLEAN t reads as true");
            check("false".equals(WireConnection.decodeCell(16, b("f"), utf8)), "#674 BOOLEAN f reads as false");
        }
        System.out.println(failures == 0 ? "NoFrom674Test: all passed" : "NoFrom674Test: " + failures + " FAILED");
        if (failures != 0) System.exit(1);
    }
}
