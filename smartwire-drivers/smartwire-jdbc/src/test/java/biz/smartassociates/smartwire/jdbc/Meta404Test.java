package biz.smartassociates.smartwire.jdbc;

import java.sql.*;

/**
 * #404: getIndexInfo returns the key constraints of the catalog, the
 * methods that were unsupported return empty result sets with the JDBC
 * columns, getSQLKeywords lists the NPS words, and
 * PreparedStatement.getMetaData() before execute returns null.
 * Live proof: Meta404E2E.
 */
public class Meta404Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        // getIndexInfo: a primary key (2 columns) and a unique constraint
        FakeWire f = new FakeWire();
        f.T("RELATION", "ATTNAME", "CONSEQ", "CONSTRAINTNAME", "DATABASE", "SCHEMA", "CONTYPE")
            .D("T", "A", "1", "T_PK", "SWTEST", "ADMIN", "p").D("T", "B", "2", "T_PK", "SWTEST", "ADMIN", "p")
            .D("T", "C", "1", "T_UQ", "SWTEST", "ADMIN", "u").C("SELECT").Z();
        DatabaseMetaData md = new SmartWireDatabaseMetaData(f.connection(), null);
        try (ResultSet rs = md.getIndexInfo("SWTEST", "ADMIN", "T", false, false)) {
            ok("getIndexInfo columns", rs.getMetaData().getColumnCount() == 13 && "INDEX_NAME".equals(rs.getMetaData().getColumnName(6)));
            int n = 0;
            StringBuilder seen = new StringBuilder();
            while (rs.next()) {
                n++;
                seen.append(rs.getString("INDEX_NAME")).append(':').append(rs.getString("COLUMN_NAME")).append(':')
                    .append(rs.getInt("ORDINAL_POSITION")).append(' ');
                ok("row " + n + " is not NON_UNIQUE", !rs.getBoolean("NON_UNIQUE"));
                ok("row " + n + " TYPE is tableIndexOther", rs.getInt("TYPE") == DatabaseMetaData.tableIndexOther);
            }
            ok("getIndexInfo rows for a key table: " + seen, n == 3 && seen.toString().equals("T_PK:A:1 T_PK:B:2 T_UQ:C:1 "));
        }
        ok("the index query reads the key catalog", f.queries().get(0).contains("_v_relation_keydata")
            && f.queries().get(0).contains("relation='T'") && f.queries().get(0).contains("IN ('p','u')"));

        // empty result sets with the JDBC columns
        FakeWire g = new FakeWire();
        DatabaseMetaData m = new SmartWireDatabaseMetaData(g.connection(), null);
        empty("getFunctions", m.getFunctions(null, null, "%"), "FUNCTION_NAME", 6);
        empty("getFunctionColumns", m.getFunctionColumns(null, null, "%", "%"), "COLUMN_NAME", 17);
        // #691: getClientInfoProperties lists ApplicationName now (ClientInfo691Test), so it is not empty.
        empty("getColumnPrivileges", m.getColumnPrivileges(null, null, "T", "%"), "COLUMN_NAME", 8);
        empty("getBestRowIdentifier", m.getBestRowIdentifier(null, null, "T", DatabaseMetaData.bestRowSession, true), "COLUMN_NAME", 8);
        empty("getVersionColumns", m.getVersionColumns(null, null, "T"), "COLUMN_NAME", 8);
        // #423: getTablePrivileges reads the grants now (Privs423Test), so it is no longer empty.
        empty("getPseudoColumns", m.getPseudoColumns(null, null, "T", "%"), "COLUMN_USAGE", 12);
        empty("getSuperTables", m.getSuperTables(null, null, "T"), "SUPERTABLE_NAME", 4);
        empty("getSuperTypes", m.getSuperTypes(null, null, "T"), "SUPERTYPE_NAME", 6);
        ok("no query was sent for the empty answers", g.queries().isEmpty());

        String kw = m.getSQLKeywords();
        ok("getSQLKeywords lists NPS words: " + kw, kw.contains("DISTRIBUTE") && kw.contains("LIMIT") && kw.contains("GENSTATS")
            && !kw.contains(" ") && !kw.startsWith(",") && !kw.endsWith(","));

        // PreparedStatement.getMetaData before execute
        FakeWire h = new FakeWire();
        h.select("A", "1").Z();
        try (PreparedStatement ps = h.connection().prepareStatement("SELECT 1")) {
            ok("getMetaData before execute is null, not an exception", ps.getMetaData() == null);
            ps.executeQuery();
            ResultSetMetaData md2 = ps.getMetaData();
            ok("getMetaData after execute has the column", md2 != null && md2.getColumnCount() == 1);
        }
        System.out.println("Meta404Test: " + checks + " checks passed");
    }

    static void empty(String what, ResultSet rs, String col, int count) throws SQLException {
        ok(what + " is empty with the JDBC columns", !rs.next() && rs.getMetaData().getColumnCount() == count
            && col.equals(rs.getMetaData().getColumnName(count == 4 && col.equals("NAME") ? 1 : indexOf(rs, col))));
    }
    static int indexOf(ResultSet rs, String col) throws SQLException { return rs.findColumn(col); }
    static void ok(String what, boolean ok) {
        if (!ok) { System.out.println("[FAIL] " + what); System.exit(1); }
        checks++;
        System.out.println("[ok] " + what);
    }
}
