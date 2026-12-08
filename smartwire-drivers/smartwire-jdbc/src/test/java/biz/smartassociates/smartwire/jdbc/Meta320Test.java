package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.sql.ResultSetMetaData;

/**
 * #320: OID 18 (the single-byte "char") with typmod -1 has precision 1.
 * VARBINARY(n) has display size n: the server sends raw bytes (measured
 * live on both appliances), not 2n hex digits.
 */
public class Meta320Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        for (int header : new int[]{16, 12}) {
            int[] mods = {-1, 13 + header, -1, 7 + header};
            ResultSetMetaData m = new SmartWireResultSetMetaData(new WireConnection.Result(
                new String[]{"Q", "B", "T", "C"}, new int[]{18, 2568, 25, 1042}, mods, header));
            String h = "header " + header + ": ";
            expect(h + "OID 18 typmod -1: precision 1", m.getPrecision(1) == 1, "" + m.getPrecision(1));
            expect(h + "OID 18 typmod -1: display size 1", m.getColumnDisplaySize(1) == 1, "" + m.getColumnDisplaySize(1));
            expect(h + "VARBINARY(13): precision 13", m.getPrecision(2) == 13, "" + m.getPrecision(2));
            expect(h + "VARBINARY(13): display size 13 (raw bytes, not hex)", m.getColumnDisplaySize(2) == 13, "" + m.getColumnDisplaySize(2));
            expect(h + "TEXT with no modifier stays 0", m.getPrecision(3) == 0, "" + m.getPrecision(3));
            expect(h + "CHAR(7) stays 7", m.getPrecision(4) == 7, "" + m.getPrecision(4));
        }
        System.out.println("[OK] Meta320Test: " + checks + " checks passed");
    }

    static void expect(String what, boolean ok, String got) {
        checks++;
        if (!ok) { System.out.println("FAIL " + what + ": " + got); System.exit(1); }
        System.out.println("  ok  " + what);
    }
}
