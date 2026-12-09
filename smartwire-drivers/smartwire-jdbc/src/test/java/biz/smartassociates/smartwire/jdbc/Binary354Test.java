package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.Arrays;

/**
 * Offline checks for #354: ST_GEOMETRY bytes (OID 2552) are not re-encoded
 * as UTF-8, getBinaryStream gives the bytes, setBytes refuses more than
 * 64000 bytes, and getBytes of a text column is its UTF-8 form. Live proof:
 * Binary354E2E.
 */
public class Binary354Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        byte[] want = {1, (byte) 0xFF, (byte) 0x80};
        FakeWire f = new FakeWire();
        f.P().T(new String[]{"G", "T"}, new int[]{2552, 25}).D("X'01FF80'", "é").C("SELECT").Z();
        try (Statement s = f.connection().createStatement(); ResultSet r = s.executeQuery("SELECT g, t")) {
            r.next();
            byte[] g = r.getBytes(1);
            expect("ST_GEOMETRY getBytes gives the bytes, not UTF-8 (got " + Arrays.toString(g) + ")", Arrays.equals(want, g));
            expect("ST_GEOMETRY getString gives hex", "01FF80".equals(r.getString(1)));
            byte[] st = new byte[3];
            expect("getBinaryStream gives the bytes", r.getBinaryStream(1).read(st) == 3 && Arrays.equals(want, st));
            expect("getObject(c, byte[].class) gives the bytes", Arrays.equals(want, r.getObject(1, byte[].class)));
            expect("a text column gives its UTF-8 bytes", Arrays.equals(new byte[]{(byte) 0xC3, (byte) 0xA9}, r.getBytes(2)));
        }
        expect("a dbos geometry cell (raw bytes) stays raw",
            Arrays.equals(want, biz.smartassociates.smartwire.jdbc.proto.WireConnection.decodeCell(2552, want, true)
                .getBytes(java.nio.charset.StandardCharsets.ISO_8859_1)));

        FakeWire b = new FakeWire();
        b.Z();
        PreparedStatement ps = b.connection().prepareStatement("INSERT INTO T VALUES (?)");
        ps.setBytes(1, new byte[64000]);
        expect("setBytes accepts 64000 bytes", true);
        try { ps.setBytes(1, new byte[64001]); fail("setBytes accepted 64001 bytes"); }
        catch (SQLException e) { expect("setBytes refuses 64001 bytes with 22001", "22001".equals(e.getSQLState())); }
        System.out.println("PASS Binary354Test: " + checks + " checks");
    }

    static void expect(String what, boolean ok) {
        if (!ok) fail(what);
        checks++;
        System.out.println("ok   " + what);
    }

    static void fail(String what) { System.out.println("FAIL " + what); System.exit(1); }
}
