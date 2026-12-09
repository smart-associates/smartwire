package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;
import java.io.Reader;
import java.sql.*;

/**
 * #688: ResultSet.getNString, getNCharacterStream and getNClob threw
 * SQLFeatureNotSupportedException with SQLSTATE null, so Hibernate
 * @Nationalized reads failed. They must give what getString gives.
 */
public class NChar688Test {
    static int checks;
    static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError("FAIL " + what);
        checks++;
    }

    public static void main(String[] a) throws Exception {
        WireConnection.Result r = new WireConnection.Result(new String[]{"X", "N"}, new int[]{2530, 2530});
        r.rows.add(new String[]{"日本abc", null});
        SmartWireResultSet rs = new SmartWireResultSet(null, r);
        check(rs.next(), "row");
        check("日本abc".equals(rs.getNString(1)) && "日本abc".equals(rs.getNString("X")), "getNString = getString");
        try (Reader rd = rs.getNCharacterStream(1)) {
            StringBuilder sb = new StringBuilder(); int c;
            while ((c = rd.read()) >= 0) sb.append((char) c);
            check("日本abc".equals(sb.toString()), "getNCharacterStream reads the text");
        }
        NClob nc = rs.getNClob("X");
        check(nc != null && "日本abc".equals(nc.getSubString(1, (int) nc.length())), "getNClob holds the text");
        check(rs.getNString(2) == null && rs.wasNull() && rs.getNClob(2) == null && rs.getNCharacterStream(2) == null, "NULL gives null");
        try { rs.updateNString(1, "x"); check(false, "update must refuse"); }
        catch (SQLFeatureNotSupportedException e) { check("0A000".equals(e.getSQLState()), "refusal SQLSTATE 0A000, got " + e.getSQLState()); }
        System.out.println("[OK] NChar688Test: " + checks + " checks passed");
    }
}
