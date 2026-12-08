package biz.smartassociates.smartwire.jdbc;

import java.sql.DatabaseMetaData;
import java.sql.ResultSet;

/**
 * #504: getTables REMARKS and getColumns REMARKS and COLUMN_DEF come from the
 * catalog (DESCRIPTION, COLDEFAULT). Before the fix they were always NULL.
 * The fake server answers in the column order that the driver asks for.
 * Live proof: Meta504E2E.
 */
public class Meta504Test {
    public static void main(String[] args) throws Exception {
        FakeWire f = new FakeWire();
        f.T("DATABASE", "SCHEMA", "TABLENAME", "DESCRIPTION", "OBJTYPE").D("SWTEST", "ADMIN", "SW504_T", "table remark", "TABLE").C("SELECT").Z();
        f.T("DATABASE", "SCHEMA", "VIEWNAME", "DESCRIPTION").D("SWTEST", "ADMIN", "SW504_V", "view remark").C("SELECT").Z();
        DatabaseMetaData md = new SmartWireDatabaseMetaData(f.connection(), null);
        try (ResultSet rs = md.getTables("SWTEST", null, "SW504_%", new String[]{"TABLE", "VIEW"})) {
            rs.next(); eq("table REMARKS", rs.getString("REMARKS"), "table remark");
            rs.next(); eq("view REMARKS", rs.getString("REMARKS"), "view remark");
        }
        String q = String.join("\n", f.queries());
        if (!q.contains("description")) throw new AssertionError("getTables does not read DESCRIPTION: " + q);

        f = new FakeWire();
        f.T("NAME", "ATTNAME", "FORMAT_TYPE", "ATTNUM", "ATTNOTNULL", "SCHEMA", "DATABASE", "DESCRIPTION", "COLDEFAULT")
            .D("SW504_T", "ID", "INTEGER", "1", "t", "ADMIN", "SWTEST", null, "7")
            .D("SW504_T", "V1", "CHARACTER VARYING(20)", "2", "f", "ADMIN", "SWTEST", "col remark", "'zz'::\"NVARCHAR\"")
            .C("SELECT").Z();
        md = new SmartWireDatabaseMetaData(f.connection(), null);
        try (ResultSet rs = md.getColumns("SWTEST", null, "SW504_T", null)) {
            rs.next();
            eq("ID REMARKS", rs.getString("REMARKS"), null);
            eq("ID COLUMN_DEF", rs.getString("COLUMN_DEF"), "7");
            rs.next();
            eq("V1 REMARKS", rs.getString("REMARKS"), "col remark");
            eq("V1 COLUMN_DEF", rs.getString("COLUMN_DEF"), "'zz'::\"NVARCHAR\"");
        }
        q = String.join("\n", f.queries());
        if (!q.contains("description") || !q.contains("coldefault")) throw new AssertionError("getColumns query: " + q);
        System.out.println("[OK] Meta504Test");
    }

    static void eq(String l, String got, String want) {
        if (!java.util.Objects.equals(got, want)) throw new AssertionError(l + ": got " + got + ", want " + want);
    }
}
