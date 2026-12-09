package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.Arrays;

/**
 * Offline checks for #792 part 1: getObject of an ST_GEOMETRY column (OID
 * 2552) gives byte[], the same bytes as getBytes, and the result-set
 * metadata agrees (VARBINARY, class "[B", type name ST_GEOMETRY), as
 * DatabaseMetaData.getColumns already reports VARBINARY for ST_GEOMETRY.
 * Before the fix getObject gave a String with one character per byte.
 */
public class Geometry792Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        byte[] want = {1, 1, 0, 0, 0, 0, 0, 0, 0, 0, (byte) 0xF0, 0x3F};
        FakeWire f = new FakeWire();
        f.P().T(new String[]{"G"}, new int[]{2552}).D("X'01010000000000000000F03F'").C("SELECT").Z();
        try (Statement s = f.connection().createStatement(); ResultSet r = s.executeQuery("SELECT g")) {
            r.next();
            Object o = r.getObject(1);
            expect("getObject of ST_GEOMETRY is byte[] (got " + (o == null ? null : o.getClass().getName()) + ")", o instanceof byte[]);
            expect("getObject gives the same bytes as getBytes", Arrays.equals(r.getBytes(1), (byte[]) o));
            expect("getObject gives the stored bytes", Arrays.equals(want, (byte[]) o));
            ResultSetMetaData m = r.getMetaData();
            expect("getColumnType is VARBINARY (got " + m.getColumnType(1) + ")", m.getColumnType(1) == Types.VARBINARY);
            expect("getColumnClassName is [B (got " + m.getColumnClassName(1) + ")", "[B".equals(m.getColumnClassName(1)));
            expect("getColumnTypeName is ST_GEOMETRY (got " + m.getColumnTypeName(1) + ")", "ST_GEOMETRY".equals(m.getColumnTypeName(1)));
        }
        System.out.println("PASS Geometry792Test: " + checks + " checks");
    }

    static void expect(String what, boolean ok) {
        if (!ok) { System.out.println("FAIL " + what); System.exit(1); }
        checks++;
        System.out.println("ok   " + what);
    }
}
