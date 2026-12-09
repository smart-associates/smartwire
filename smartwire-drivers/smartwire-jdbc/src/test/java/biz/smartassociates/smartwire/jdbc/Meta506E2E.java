package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/**
 * Live proof for #506: ResultSetMetaData of SELECT * FROM a table names the
 * table, schema and catalog, says writable and the nullability, and uses the
 * getColumns type names. Env as Escape400E2E. Objects SW506_T and SW506_V,
 * dropped at the end.
 */
public class Meta506E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        int n = 0;
        for (String h : hosts.split(",")) {
            String l = "appliance " + (++n);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/SWTEST?user=" + user, p);
                 Statement s = c.createStatement()) {
                try { s.execute("DROP VIEW SW506_V"); } catch (SQLException ignore) { /* absent */ }
                try { s.execute("DROP TABLE SW506_T"); } catch (SQLException ignore) { /* absent */ }
                s.execute("CREATE TABLE SW506_T (ID INTEGER NOT NULL, V1 VARCHAR(20), N1 NUMERIC(18,4), R REAL,"
                    + " D DOUBLE PRECISION, C1 CHAR(5), IV INTERVAL, B BOOLEAN, S SMALLINT, G BIGINT, PRIMARY KEY(ID))");
                try {
                    s.execute("CREATE VIEW SW506_V AS SELECT ID FROM SW506_T");
                    s.execute("INSERT INTO SW506_T VALUES (1, 'a', 1.5, 1.5, 2.5, 'x', '1 day', true, 1, 2)");
                    String schema = c.getSchema();
                    Map<String, String> colType = new HashMap<>();
                    Map<String, Integer> colSize = new HashMap<>();
                    try (ResultSet rs = c.getMetaData().getColumns("SWTEST", null, "SW506_T", null)) {
                        while (rs.next()) { colType.put(rs.getString("COLUMN_NAME"), rs.getString("TYPE_NAME")); colSize.put(rs.getString("COLUMN_NAME"), rs.getInt("COLUMN_SIZE")); }
                    }
                    try (ResultSet rs = s.executeQuery("SELECT * FROM SW506_T ORDER BY ID")) {
                        ResultSetMetaData m = rs.getMetaData();
                        for (int i = 1; i <= m.getColumnCount(); i++) {
                            String col = m.getColumnName(i);
                            check(l, col + " table/schema/catalog " + m.getTableName(i) + "/" + m.getSchemaName(i) + "/" + m.getCatalogName(i),
                                "SW506_T".equals(m.getTableName(i)) && schema.equals(m.getSchemaName(i)) && "SWTEST".equals(m.getCatalogName(i)));
                            check(l, col + " writable", !m.isReadOnly(i) && m.isWritable(i));
                            int want = col.equals("ID") ? ResultSetMetaData.columnNoNulls : ResultSetMetaData.columnNullable;
                            check(l, col + " isNullable " + m.isNullable(i), m.isNullable(i) == want);
                            String gc = colType.get(col);
                            // #505 removes the size from TYPE_NAME; before it, compare the base name.
                            check(l, col + " type name " + m.getColumnTypeName(i) + " ~ " + gc,
                                gc != null && (gc.equals(m.getColumnTypeName(i)) || gc.startsWith(m.getColumnTypeName(i) + "(")));
                            if (!col.equals("IV") && !col.equals("N1") && !col.equals("V1") && !col.equals("C1"))
                                check(l, col + " precision " + m.getPrecision(i) + " = COLUMN_SIZE " + colSize.get(col), m.getPrecision(i) == colSize.get(col));
                        }
                        int iv = rs.findColumn("IV");
                        check(l, "INTERVAL display size " + m.getColumnDisplaySize(iv), m.getColumnDisplaySize(iv) > 0);
                    }
                    try (PreparedStatement ps = c.prepareStatement("SELECT ID, V1 FROM SW506_T WHERE ID = ?")) {
                        ps.setInt(1, 1);
                        try (ResultSet rs = ps.executeQuery()) {
                            ResultSetMetaData m = rs.getMetaData();
                            check(l, "prepared: table " + m.getTableName(2), "SW506_T".equals(m.getTableName(2)) && m.isWritable(2));
                        }
                    }
                    try (ResultSet rs = s.executeQuery("SELECT ID FROM SW506_V")) {
                        ResultSetMetaData m = rs.getMetaData();
                        check(l, "view: read-only", m.isReadOnly(1) && "SW506_V".equals(m.getTableName(1)));
                    }
                    try (ResultSet rs = s.executeQuery("SELECT ID + 1 AS ID FROM SW506_T")) {
                        ResultSetMetaData m = rs.getMetaData();
                        check(l, "expression: no table, read-only", "".equals(m.getTableName(1)) && m.isReadOnly(1));
                    }
                    // In a transaction the lookup must not disturb the transaction.
                    c.setAutoCommit(false);
                    try (ResultSet rs = s.executeQuery("SELECT * FROM SW506_T")) {
                        check(l, "in a transaction: table", "SW506_T".equals(rs.getMetaData().getTableName(1)));
                    }
                    s.execute("INSERT INTO SW506_T (ID) VALUES (2)");
                    c.commit();
                    c.setAutoCommit(true);
                } finally {
                    try { s.execute("DROP VIEW SW506_V"); } catch (SQLException ignore) { /* absent */ }
                    s.execute("DROP TABLE SW506_T");
                }
            }
        }
        System.out.println("Meta506E2E: " + passed + " passed, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }

    static void check(String l, String what, boolean ok) {
        System.out.println((ok ? "  ok  " : "  FAIL ") + l + " " + what);
        if (ok) passed++; else failed++;
    }
}
