package biz.smartassociates.smartwire.jdbc;

import java.sql.*;

/**
 * #507: NPS sends a computed FLOAT4 NaN or infinity as nan, inf, -inf (a
 * stored value as NaN, Infinity). Both forms must read. Live proof: Float507E2E.
 */
public class Float507Test {
    public static void main(String[] args) throws Exception {
        FakeWire f = new FakeWire();
        f.P().T(new String[]{"A", "B", "C", "D", "E", "F"}, new int[]{700, 700, 700, 701, 701, 700})
            .D("nan", "inf", "-inf", "nan", "-inf", "Infinity").C("SELECT").Z();
        try (Statement s = f.connection().createStatement(); ResultSet rs = s.executeQuery("SELECT 1")) {
            rs.next();
            if (!Float.isNaN((Float) rs.getObject(1))) throw new AssertionError("nan");
            if ((Float) rs.getObject(2) != Float.POSITIVE_INFINITY) throw new AssertionError("inf");
            if ((Float) rs.getObject(3) != Float.NEGATIVE_INFINITY) throw new AssertionError("-inf");
            if (!Double.isNaN(rs.getDouble(4))) throw new AssertionError("double nan");
            if (rs.getDouble(5) != Double.NEGATIVE_INFINITY) throw new AssertionError("double -inf");
            if (rs.getFloat(6) != Float.POSITIVE_INFINITY) throw new AssertionError("Infinity");
            if (rs.getDouble(1) == rs.getDouble(1)) throw new AssertionError("getDouble of float4 nan");
        }
        FakeWire g = new FakeWire();
        g.P().T(new String[]{"A"}, new int[]{700}).D("infx").C("SELECT").Z();
        try (Statement s = g.connection().createStatement(); ResultSet rs = s.executeQuery("SELECT 1")) {
            rs.next();
            try { rs.getFloat(1); throw new AssertionError("infx must not read"); }
            catch (SQLException e) { if (!"22018".equals(e.getSQLState())) throw e; }
        }
        System.out.println("[OK] Float507Test");
    }
}
