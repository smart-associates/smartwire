package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/**
 * Live proof for #347: getTables, getColumns and getPrimaryKeys keep the
 * table SW347_CASE apart from the quoted lower-case table "sw347_case".
 * Env: SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
 * SMARTWIRE_TEST_DB (default SWTEST). Both tables are dropped at the end.
 */
public class Meta347E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "appliance " + (++n);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user, p)) {
                drop(c);
                try {
                    exec(c, "CREATE TABLE SW347_CASE (UPPER_ONLY INT NOT NULL, PRIMARY KEY (UPPER_ONLY))");
                    exec(c, "CREATE TABLE \"sw347_case\" (lower_only INT, lower_two INT NOT NULL, PRIMARY KEY (lower_two))");
                    DatabaseMetaData md = c.getMetaData();
                    expect(label, "getTables SW347_CASE", List.of("SW347_CASE"), names(md.getTables(db, null, "SW347_CASE", null), "TABLE_NAME"));
                    expect(label, "getTables sw347_case", List.of("sw347_case"), names(md.getTables(db, null, "sw347_case", null), "TABLE_NAME"));
                    expect(label, "getColumns SW347_CASE", List.of("SW347_CASE.UPPER_ONLY"), cols(md.getColumns(db, null, "SW347_CASE", null)));
                    expect(label, "getColumns sw347_case", List.of("sw347_case.LOWER_ONLY", "sw347_case.LOWER_TWO"), cols(md.getColumns(db, null, "sw347_case", null)));
                    expect(label, "getPrimaryKeys SW347_CASE", List.of("SW347_CASE.UPPER_ONLY"), cols(md.getPrimaryKeys(db, null, "SW347_CASE")));
                    expect(label, "getPrimaryKeys sw347_case", List.of("sw347_case.LOWER_TWO"), cols(md.getPrimaryKeys(db, null, "sw347_case")));
                    expect(label, "getTables SW347\\_CAS% (pattern, escape)", List.of("SW347_CASE"), names(md.getTables(db, null, "SW347\\_CAS%", null), "TABLE_NAME"));
                } finally { drop(c); }
            } catch (Exception e) { failed++; System.out.println("FAIL " + label + ": " + e); }
        }
        System.out.println("Meta347E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }

    static void drop(Connection c) throws SQLException {
        exec(c, "DROP TABLE SW347_CASE IF EXISTS");
        exec(c, "DROP TABLE \"sw347_case\" IF EXISTS");
    }
    static void exec(Connection c, String s) throws SQLException { try (Statement st = c.createStatement()) { st.execute(s); } }
    static List<String> names(ResultSet rs, String col) throws SQLException {
        List<String> l = new ArrayList<>(); while (rs.next()) l.add(rs.getString(col)); rs.close(); Collections.sort(l); return l;
    }
    static List<String> cols(ResultSet rs) throws SQLException {
        List<String> l = new ArrayList<>(); while (rs.next()) l.add(rs.getString("TABLE_NAME") + "." + rs.getString("COLUMN_NAME")); rs.close(); Collections.sort(l); return l;
    }
    static void expect(String h, String what, List<String> want, List<String> got) {
        if (want.equals(got)) { passed++; System.out.println("  ok  " + h + " " + what + " -> " + got); }
        else { failed++; System.out.println("FAIL " + h + " " + what + ": want " + want + " got " + got); }
    }
}
