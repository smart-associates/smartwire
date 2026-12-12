package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.Objects;

/**
 * #545: NULL sorts low on NPS; the metadata result sets type their columns as
 * JDBC defines them (DATA_TYPE Integer, CASE_SENSITIVE Boolean ...).
 * getTypeInfo order and getColumnTypeName names: Meta505Test, Meta506Test.
 * Live proof: Meta545E2E.
 */
public class Meta545Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        FakeWire f = new FakeWire();
        f.T("NAME", "ATTNAME", "FORMAT_TYPE", "ATTNUM", "ATTNOTNULL", "SCHEMA", "DATABASE", "DESCRIPTION", "COLDEFAULT")
            .D("T", "ID", "INTEGER", "1", "t", "ADMIN", "SWTEST", null, null).C("SELECT").Z();
        // #1044: getTypeInfo reads the server release first; 11.2 adds the JSON rows.
        f.T("VERSION").D("Release 11.2.1.10 [Build 300]").C("SELECT").Z();
        DatabaseMetaData md = new SmartWireDatabaseMetaData(f.connection(), null);
        eq("nullsAreSortedHigh", md.nullsAreSortedHigh(), false);
        eq("nullsAreSortedLow", md.nullsAreSortedLow(), true);
        try (ResultSet rs = md.getColumns("SWTEST", null, "T", null)) {
            rs.next();
            eq("DATA_TYPE is Integer", rs.getObject("DATA_TYPE"), Types.INTEGER);
            eq("NULLABLE is Integer", rs.getObject("NULLABLE"), DatabaseMetaData.columnNoNulls);
            eq("ORDINAL_POSITION is Integer", rs.getObject("ORDINAL_POSITION"), 1);
            eq("COLUMN_SIZE is Integer", rs.getObject("COLUMN_SIZE"), 10);
            eq("TYPE_NAME is String", rs.getObject("TYPE_NAME"), "INTEGER");
            eq("rsmd DATA_TYPE", rs.getMetaData().getColumnType(rs.findColumn("DATA_TYPE")), Types.INTEGER);
        }
        try (ResultSet rs = md.getTypeInfo()) {
            while (rs.next()) {
                for (int i = 1; i <= rs.getMetaData().getColumnCount(); i++) rs.getObject(i);   // every cell converts
                eq("CASE_SENSITIVE is Boolean", rs.getObject("CASE_SENSITIVE") instanceof Boolean, true);
                eq("SEARCHABLE is Integer", rs.getObject("SEARCHABLE") instanceof Integer, true);
            }
        }
        System.out.println("[OK] Meta545Test: " + checks + " checks");
    }

    static void eq(String l, Object got, Object want) {
        if (!Objects.equals(got, want)) throw new AssertionError(l + ": got " + got + " (" + (got == null ? "" : got.getClass().getSimpleName()) + "), want " + want);
        checks++;
    }
}
