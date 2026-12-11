package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/**
 * #505: getColumns TYPE_NAME has no size; getTypeInfo lists every type that
 * getColumns reports, in DATA_TYPE order, with CREATE_PARAMS; getTables and
 * getTableTypes show external tables. Live proof: Meta505E2E.
 */
public class Meta505Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        FakeWire f = new FakeWire();
        // #1044: getTypeInfo reads the server release first (the JSON types).
        f.T("VERSION").D("Release 11.2.1.10 [Build 300]").C("SELECT").Z();
        f.T("NAME", "ATTNAME", "FORMAT_TYPE", "ATTNUM", "ATTNOTNULL", "SCHEMA", "DATABASE", "DESCRIPTION", "COLDEFAULT")
            .D("T", "N1", "NUMERIC(18,4)", "1", "f", "ADMIN", "SWTEST", null, null)
            .D("T", "V1", "CHARACTER VARYING(20)", "2", "f", "ADMIN", "SWTEST", null, null)
            .D("T", "VB", "BINARY VARYING(8)", "3", "f", "ADMIN", "SWTEST", null, null)
            .D("T", "TZ", "TIME WITH TIME ZONE", "4", "f", "ADMIN", "SWTEST", null, null)
            .D("T", "IV", "INTERVAL", "5", "f", "ADMIN", "SWTEST", null, null)
            .C("SELECT").Z();
        DatabaseMetaData md = new SmartWireDatabaseMetaData(f.connection(), null);
        Set<String> typeInfo = new HashSet<>();
        int last = Integer.MIN_VALUE;
        try (ResultSet rs = md.getTypeInfo()) {
            while (rs.next()) {
                typeInfo.add(rs.getString("TYPE_NAME"));
                int dt = rs.getInt("DATA_TYPE");
                eq("getTypeInfo ordered by DATA_TYPE at " + rs.getString(1), dt >= last, true);
                last = dt;
                if (rs.getString(1).equals("NUMERIC")) {
                    eq("NUMERIC CREATE_PARAMS", rs.getString("CREATE_PARAMS"), "precision,scale");
                    eq("NUMERIC MAXIMUM_SCALE", rs.getInt("MAXIMUM_SCALE"), 38);
                }
                if (rs.getString(1).equals("CHARACTER VARYING")) eq("VARCHAR CREATE_PARAMS", rs.getString("CREATE_PARAMS"), "length");
            }
        }
        try (ResultSet rs = md.getColumns("SWTEST", null, "T", null)) {
            String[] want = {"NUMERIC", "CHARACTER VARYING", "BINARY VARYING", "TIME WITH TIME ZONE", "INTERVAL"};
            for (String w : want) {
                rs.next();
                eq("TYPE_NAME " + rs.getString("COLUMN_NAME"), rs.getString("TYPE_NAME"), w);
                eq("getTypeInfo has " + w, typeInfo.contains(w), true);
            }
        }

        List<String> tt = new ArrayList<>();
        try (ResultSet rs = md.getTableTypes()) { while (rs.next()) tt.add(rs.getString(1)); }
        eq("getTableTypes", tt, Arrays.asList("EXTERNAL TABLE", "TABLE", "VIEW"));

        FakeWire g = new FakeWire();
        g.T("DATABASE", "SCHEMA", "TABLENAME", "DESCRIPTION", "OBJTYPE")
            .D("SWTEST", "ADMIN", "SW505_E", null, "EXTERNAL TABLE").D("SWTEST", "ADMIN", "SW505_T", null, "TABLE").C("SELECT").Z();
        g.T("DATABASE", "SCHEMA", "VIEWNAME", "DESCRIPTION").C("SELECT").Z();
        md = new SmartWireDatabaseMetaData(g.connection(), null);
        List<String> got = new ArrayList<>();
        try (ResultSet rs = md.getTables("SWTEST", null, "SW505_%", null)) {
            while (rs.next()) got.add(rs.getString("TABLE_NAME") + ":" + rs.getString("TABLE_TYPE"));
        }
        eq("getTables with an external table", got, Arrays.asList("SW505_E:EXTERNAL TABLE", "SW505_T:TABLE"));
        String q = String.join("\n", g.queries());
        eq("query asks for both kinds", q.contains("objtype IN ('TABLE', 'EXTERNAL TABLE')"), true);

        FakeWire h = new FakeWire();
        h.T("DATABASE", "SCHEMA", "TABLENAME", "DESCRIPTION", "OBJTYPE").C("SELECT").Z();
        new SmartWireDatabaseMetaData(h.connection(), null).getTables("SWTEST", null, "%", new String[]{"EXTERNAL TABLE"}).close();
        eq("EXTERNAL TABLE only", String.join("\n", h.queries()).contains("objtype='EXTERNAL TABLE'"), true);
        System.out.println("[OK] Meta505Test: " + checks + " checks");
    }

    static void eq(String l, Object got, Object want) {
        if (!Objects.equals(got, want)) throw new AssertionError(l + ": got " + got + ", want " + want);
        checks++;
    }
}
