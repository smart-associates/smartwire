package biz.smartassociates.smartwire.jdbc;

import java.sql.*;

/**
 * #765: the catalog sends ATTNOTNULL as a BOOLEAN column (OID 16). Since #674
 * the driver gives a BOOLEAN text cell as "true"/"false", not "t"/"f". The
 * nullability checks compared with "t" only, so a NOT NULL column read as
 * nullable in ResultSetMetaData.isNullable and in getColumns NULLABLE.
 * Live proof: Meta506E2E.
 */
public class Nullable765Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        // 1. ResultSetMetaData.isNullable with a BOOLEAN ATTNOTNULL column.
        FakeWire f = new FakeWire();
        f.P().T(new String[]{"ID", "V1"}, new int[]{23, 1043}).D("1", "a").C("SELECT").Z();
        f.P().T(new String[]{"ATTNAME", "ATTNOTNULL", "TYPE", "SCHEMA", "DATABASE"}, new int[]{19, 16, 1043, 19, 19})
            .D("ID", "t", "TABLE", "ADMIN", "SWTEST").D("V1", "f", "TABLE", "ADMIN", "SWTEST").C("SELECT").Z();
        try (Statement s = f.connection().createStatement(); ResultSet rs = s.executeQuery("SELECT ID, V1 FROM T765 ORDER BY ID")) {
            ResultSetMetaData m = rs.getMetaData();
            eq("isNullable NOT NULL column", m.isNullable(1), ResultSetMetaData.columnNoNulls);
            eq("isNullable nullable column", m.isNullable(2), ResultSetMetaData.columnNullable);
        }

        // 2. getColumns NULLABLE and IS_NULLABLE with a BOOLEAN ATTNOTNULL column.
        FakeWire g = new FakeWire();
        g.T(new String[]{"NAME", "ATTNAME", "FORMAT_TYPE", "ATTNUM", "ATTNOTNULL", "SCHEMA", "DATABASE", "DESCRIPTION", "COLDEFAULT"},
                new int[]{19, 19, 1043, 21, 16, 19, 19, 1043, 1043})
            .D("T765", "ID", "INTEGER", "1", "t", "ADMIN", "SWTEST", null, null)
            .D("T765", "V1", "CHARACTER VARYING(20)", "2", "f", "ADMIN", "SWTEST", null, null)
            .C("SELECT").Z();
        DatabaseMetaData md = new SmartWireDatabaseMetaData(g.connection(), null);
        try (ResultSet rs = md.getColumns("SWTEST", null, "T765", null)) {
            rs.next();
            eq("getColumns NULLABLE NOT NULL", rs.getInt("NULLABLE"), DatabaseMetaData.columnNoNulls);
            eq("getColumns IS_NULLABLE NOT NULL", rs.getString("IS_NULLABLE"), "NO");
            rs.next();
            eq("getColumns NULLABLE nullable", rs.getInt("NULLABLE"), DatabaseMetaData.columnNullable);
            eq("getColumns IS_NULLABLE nullable", rs.getString("IS_NULLABLE"), "YES");
        }
        System.out.println("Nullable765Test OK (" + checks + " checks)");
    }

    static void eq(String what, Object got, Object want) {
        checks++;
        if (!java.util.Objects.equals(got, want)) throw new AssertionError(what + ": got " + got + ", want " + want);
    }
}
