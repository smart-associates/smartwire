package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Types;
import java.util.Arrays;

/**
 * #331: VARBINARY must read and write without loss.
 *
 * Before the fix, the wire layer decoded the raw bytes as text (byte 0xFF
 * became '?') and getBytes threw "not supported". These checks fail without
 * the fix: the decode check sees '?', the others see the exception.
 *
 *   java -cp target/classes:target/test-classes biz.smartassociates.smartwire.jdbc.Binary331Test
 */
public class Binary331Test {
    static int checks;

    static void check(boolean ok, String what) {
        checks++;
        if (!ok) { System.out.println("FAIL: " + what); System.exit(1); }
    }

    static byte[] all256() {
        byte[] b = new byte[256];
        for (int i = 0; i < 256; i++) b[i] = (byte) i;
        return b;
    }

    public static void main(String[] args) throws Exception {
        byte[] all = all256();

        // 1. The wire decode keeps every byte, on a UTF-8 session and on a default one.
        for (boolean utf8 : new boolean[]{true, false}) {
            String cell = WireConnection.decodeCell(2568, all, utf8);
            byte[] back = cell.getBytes(java.nio.charset.StandardCharsets.ISO_8859_1);
            check(Arrays.equals(all, back), "decodeCell keeps all 256 bytes (utf8Session=" + utf8 + ")");
        }
        // A text type keeps its old decode (the fix must not touch text).
        check("é".equals(WireConnection.decodeCell(1043, new byte[]{(byte) 0xe9}, false)), "VARCHAR still LATIN9");
        check("é".equals(WireConnection.decodeCell(1043, new byte[]{(byte) 0xc3, (byte) 0xa9}, true)), "VARCHAR still UTF-8");

        // 2. The ResultSet.
        WireConnection.Result r = new WireConnection.Result(new String[]{"V", "T", "N"}, new int[]{2568, 1043, 2568});
        r.rows.add(new String[]{WireConnection.decodeCell(2568, all, true), "abc", null});
        r.rows.add(new String[]{"", "x", "x"});
        SmartWireResultSet rs = new SmartWireResultSet(null, r);
        check(rs.next(), "row 1");
        check(Arrays.equals(all, rs.getBytes(1)), "getBytes returns the 256 bytes");
        check(Arrays.equals(all, rs.getBytes("V")), "getBytes by label");
        check(!rs.wasNull(), "wasNull false");
        Object o = rs.getObject(1);
        check(o instanceof byte[] && Arrays.equals(all, (byte[]) o), "getObject returns byte[]");
        String hex = rs.getString(1);
        check(hex.length() == 512 && hex.startsWith("000102") && hex.endsWith("FDFEFF"), "getString is uppercase hex, lossless");
        check(!hex.contains("?"), "getString has no '?'");
        check("abc".equals(rs.getString(2)), "text getString unchanged");
        check(rs.getBytes(3) == null && rs.wasNull(), "NULL binary gives null and wasNull");
        check(rs.getObject(3) == null, "getObject NULL");
        check(rs.next(), "row 2");
        check(rs.getBytes(1).length == 0, "empty binary gives an empty array");
        check("".equals(rs.getString(1)), "empty binary hex is empty");

        // 3. Metadata.
        SmartWireResultSetMetaData m = new SmartWireResultSetMetaData(r);
        check("[B".equals(m.getColumnClassName(1)) || "byte[]".equals(m.getColumnClassName(1)), "class name byte[]: " + m.getColumnClassName(1));
        check(m.getColumnType(1) == Types.VARBINARY, "type VARBINARY");
        check("java.lang.String".equals(m.getColumnClassName(2)), "text class unchanged");

        // 4. setBytes literal.
        check("x'00ff7f'".equals(SmartWirePreparedStatement.literal(new byte[]{0, (byte) 0xff, 0x7f})), "byte[] literal is x'..'");
        check("x''".equals(SmartWirePreparedStatement.literal(new byte[0])), "empty byte[] literal");
        String lit = SmartWirePreparedStatement.literal(all);
        check(lit.length() == 3 + 512 && lit.matches("x'[0-9a-f]+'"), "256-byte literal is pure hex (no quote can break out)");

        System.out.println("Binary331Test: " + checks + " checks passed");
    }
}
