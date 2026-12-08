package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/** Live proof for #404. Env as Props348E2E. Table SW404_T, dropped at the end. */
public class Meta404E2E {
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
                s.execute("CREATE TABLE SW404_T (A INTEGER NOT NULL, B INTEGER NOT NULL, C INTEGER, CONSTRAINT SW404_PK PRIMARY KEY (A, B), CONSTRAINT SW404_UQ UNIQUE (C)) DISTRIBUTE ON (A)");
                try {
                    DatabaseMetaData md = c.getMetaData();
                    StringBuilder seen = new StringBuilder();
                    try (ResultSet rs = md.getIndexInfo("SWTEST", null, "SW404_T", false, false)) {
                        while (rs.next()) seen.append(rs.getString("INDEX_NAME")).append(':').append(rs.getString("COLUMN_NAME"))
                            .append(':').append(rs.getInt("ORDINAL_POSITION")).append(':').append(rs.getBoolean("NON_UNIQUE")).append(' ');
                    }
                    System.out.println("  index rows: " + seen);
                    check(l, "getIndexInfo returns the primary key columns", seen.toString().contains("SW404_PK:A:1:false") && seen.toString().contains("SW404_PK:B:2:false"));
                    try (ResultSet rs = md.getFunctions(null, null, "%")) { check(l, "getFunctions empty", !rs.next()); }
                    try (ResultSet rs = md.getClientInfoProperties()) { check(l, "getClientInfoProperties empty", !rs.next()); }
                    try (ResultSet rs = md.getBestRowIdentifier(null, null, "SW404_T", 0, true)) { check(l, "getBestRowIdentifier empty", !rs.next()); }
                    try (ResultSet rs = md.getVersionColumns(null, null, "SW404_T")) { check(l, "getVersionColumns empty", !rs.next()); }
                    try (ResultSet rs = md.getTablePrivileges(null, null, "SW404_T")) { check(l, "getTablePrivileges empty", !rs.next()); }
                    try (ResultSet rs = md.getPseudoColumns(null, null, "SW404_T", "%")) { check(l, "getPseudoColumns empty", !rs.next()); }
                    try (ResultSet rs = md.getSuperTables(null, null, "SW404_T")) { check(l, "getSuperTables empty", !rs.next()); }
                    check(l, "getSQLKeywords not empty", md.getSQLKeywords().contains("DISTRIBUTE"));
                    try (PreparedStatement ps = c.prepareStatement("SELECT A FROM SW404_T")) {
                        check(l, "ps.getMetaData before execute is null", ps.getMetaData() == null);
                    }
                } finally { s.execute("DROP TABLE SW404_T"); }
            }
        }
        System.out.println("Meta404E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }
    static void check(String h, String what, boolean ok) {
        if (ok) { passed++; System.out.println("  ok  " + h + " " + what); } else { failed++; System.out.println("FAIL " + h + " " + what); }
    }
}
