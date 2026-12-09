package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/**
 * Live proof for #505: getColumns TYPE_NAME without size and present in
 * getTypeInfo; external tables in getTables. Env as Escape400E2E. Objects
 * SW505_T and SW505_E (no data file is read), dropped at the end.
 */
public class Meta505E2E {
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
                for (String t : new String[]{"SW505_T", "SW505_E"}) try { s.execute("DROP TABLE " + t); } catch (SQLException ignore) { /* absent */ }
                s.execute("CREATE TABLE SW505_T (ID INTEGER, N1 NUMERIC(18,4), C1 CHAR(5), V1 VARCHAR(20), NC NCHAR(4),"
                    + " TZ TIMETZ, IV INTERVAL, VB VARBINARY(8))");
                try {
                    s.execute("CREATE EXTERNAL TABLE SW505_E (X INTEGER) USING (DATAOBJECT('/tmp/sw505_none.csv') DELIMITER ',')");
                    DatabaseMetaData md = c.getMetaData();
                    Set<String> ti = new HashSet<>();
                    try (ResultSet rs = md.getTypeInfo()) { while (rs.next()) ti.add(rs.getString("TYPE_NAME")); }
                    try (ResultSet rs = md.getColumns("SWTEST", null, "SW505_T", null)) {
                        while (rs.next()) {
                            String tn = rs.getString("TYPE_NAME");
                            check(l, rs.getString("COLUMN_NAME") + " TYPE_NAME " + tn + " (size " + rs.getString("COLUMN_SIZE") + ") in getTypeInfo",
                                !tn.contains("(") && ti.contains(tn));
                        }
                    }
                    // A TYPE_NAME + "(" + COLUMN_SIZE + ")" DDL, as a tool writes it, must run.
                    try (ResultSet rs = md.getColumns("SWTEST", null, "SW505_T", "V1")) {
                        rs.next();
                        String ddl = "CREATE TABLE SW505_D (V " + rs.getString("TYPE_NAME") + "(" + rs.getInt("COLUMN_SIZE") + "))";
                        s.execute(ddl);
                        s.execute("DROP TABLE SW505_D");
                        check(l, "DDL from TYPE_NAME and COLUMN_SIZE: " + ddl, true);
                    }
                    Map<String, String> kinds = new HashMap<>();
                    try (ResultSet rs = md.getTables("SWTEST", null, "SW505_%", null)) {
                        while (rs.next()) kinds.put(rs.getString("TABLE_NAME"), rs.getString("TABLE_TYPE"));
                    }
                    check(l, "getTables: " + kinds, "EXTERNAL TABLE".equals(kinds.get("SW505_E")) && "TABLE".equals(kinds.get("SW505_T")));
                    kinds.clear();
                    try (ResultSet rs = md.getTables("SWTEST", null, "SW505_%", new String[]{"TABLE"})) {
                        while (rs.next()) kinds.put(rs.getString("TABLE_NAME"), rs.getString("TABLE_TYPE"));
                    }
                    check(l, "types {TABLE}: " + kinds, kinds.size() == 1 && kinds.containsKey("SW505_T"));
                    boolean ext = false;
                    try (ResultSet rs = md.getTableTypes()) { while (rs.next()) ext |= "EXTERNAL TABLE".equals(rs.getString(1)); }
                    check(l, "getTableTypes has EXTERNAL TABLE", ext);
                    try (ResultSet rs = md.getColumns("SWTEST", null, "SW505_E", null)) {
                        check(l, "getColumns of the external table", rs.next() && "X".equals(rs.getString("COLUMN_NAME")));
                    }
                } finally {
                    try { s.execute("DROP TABLE SW505_E"); } catch (SQLException ignore) { /* absent */ }
                    s.execute("DROP TABLE SW505_T");
                }
            }
        }
        System.out.println("Meta505E2E: " + passed + " passed, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }

    static void check(String l, String what, boolean ok) {
        System.out.println((ok ? "  ok  " : "  FAIL ") + l + " " + what);
        if (ok) passed++; else failed++;
    }
}
