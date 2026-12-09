package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.Objects;

/**
 * #544: a string literal or NULL column (OID 705) is VARCHAR with the length
 * of its longest value, never OTHER; INTERVAL keeps OTHER (JDBC has no
 * interval type) but has a size. Live proof: Types544E2E.
 */
public class Types544Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        FakeWire f = new FakeWire();
        f.P().T(new String[]{"ID", "L", "Z", "IV"}, new int[]{23, 705, 705, 1186})
            .D("1", "lit", null, "1 day").D("2", "é€", null, "2 days").C("SELECT").Z();
        try (Statement s = f.connection().createStatement(); ResultSet rs = s.executeQuery("SELECT id, 'lit' AS l, NULL AS z, iv FROM T")) {
            ResultSetMetaData m = rs.getMetaData();
            eq("L type", m.getColumnType(2), Types.VARCHAR);
            eq("L name", m.getColumnTypeName(2), "CHARACTER VARYING");
            eq("L precision", m.getPrecision(2), 3);
            eq("L display", m.getColumnDisplaySize(2), 3);
            eq("L class", m.getColumnClassName(2), "java.lang.String");
            eq("Z type", m.getColumnType(3), Types.VARCHAR);
            eq("Z precision (no value)", m.getPrecision(3), 0);
            eq("IV display", m.getColumnDisplaySize(4) > 0, true);
            rs.next();
            eq("L value", rs.getObject(2), "lit");
        }
        System.out.println("[OK] Types544Test: " + checks + " checks");
    }

    static void eq(String l, Object got, Object want) {
        if (!Objects.equals(got, want)) throw new AssertionError(l + ": got " + got + ", want " + want);
        checks++;
    }
}
