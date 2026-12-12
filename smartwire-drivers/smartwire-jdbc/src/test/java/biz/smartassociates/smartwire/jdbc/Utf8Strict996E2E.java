package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.Properties;

/**
 * Live proof for #996: the strict UTF-8 decode of NCHAR, NVARCHAR and text
 * rows keeps valid data unchanged. Both NPS releases refuse to store bytes
 * that are not UTF-8 in NVARCHAR, so the refusal path is proven offline
 * (Utf8Strict996Test). Table I996_NV (dropped at the end) holds two rows of
 * NVARCHAR and NCHAR values. The checks also read a row with no table and
 * the COMMENT of the table through getTables (a catalog row), so a server
 * text that is not UTF-8 there would show as 22021 here.
 * Small queries only (NPS 7.2 is fragile); every answer is read to its end.
 * Env: SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD, _DB (a scratch database).
 */
public class Utf8Strict996E2E {
    static int failed, passed;
    static final String TEXT = "€uro Š ž œ Ÿ";
    static final String CAFE = "café ż €";

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = System.getenv("SMARTWIRE_TEST_DB");
        if (hosts == null || user == null || pwd == null || db == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD, _DB"); System.exit(2); }
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "appliance " + (++n);
            Properties p = new Properties();
            p.setProperty("user", user);
            p.setProperty("password", pwd);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db, p)) {
                exec(c, "DROP TABLE I996_NV IF EXISTS");
                try {
                    exec(c, "CREATE TABLE I996_NV (ID INT, NV NVARCHAR(40), NC NCHAR(14))");
                    exec(c, "INSERT INTO I996_NV VALUES (1, '" + TEXT + "', '" + TEXT + "')");
                    exec(c, "INSERT INTO I996_NV VALUES (2, '" + CAFE + "', '" + CAFE + "')");
                    exec(c, "COMMENT ON TABLE I996_NV IS '" + TEXT + "'");
                    try (Statement s = c.createStatement(); ResultSet rs = s.executeQuery("SELECT NV, NC FROM I996_NV ORDER BY ID")) {
                        rs.next();
                        check(label, "table NVARCHAR row 1 [" + rs.getString(1) + "]", TEXT.equals(rs.getString(1)));
                        check(label, "table NCHAR(14) row 1 [" + rs.getString(2) + "]", (TEXT + "  ").equals(rs.getString(2)));
                        rs.next();
                        check(label, "table NVARCHAR row 2 [" + rs.getString(1) + "]", CAFE.equals(rs.getString(1)));
                        check(label, "table NCHAR(14) row 2 [" + rs.getString(2) + "]", (CAFE + "      ").equals(rs.getString(2)));
                        check(label, "no more rows", !rs.next());
                    }
                    // A streamed read (fetch size 1) of the same rows.
                    try (Statement s = c.createStatement()) {
                        s.setFetchSize(1);
                        int rows = 0;
                        try (ResultSet rs = s.executeQuery("SELECT NV FROM I996_NV ORDER BY ID")) {
                            while (rs.next()) { rows++; check(label, "streamed NVARCHAR row " + rows, (rows == 1 ? TEXT : CAFE).equals(rs.getString(1))); }
                        }
                        check(label, "streamed: 2 rows", rows == 2);
                    }
                    // A row with no table: the server sends text-format UTF-8.
                    try (Statement s = c.createStatement(); ResultSet rs = s.executeQuery("SELECT '" + TEXT + "'::NVARCHAR(40), '" + CAFE + "'::NVARCHAR(40)")) {
                        rs.next();
                        check(label, "no table NVARCHAR [" + rs.getString(1) + "]", TEXT.equals(rs.getString(1)));
                        check(label, "no table NVARCHAR [" + rs.getString(2) + "]", CAFE.equals(rs.getString(2)));
                    }
                    // A catalog row: the COMMENT comes back through getTables REMARKS.
                    try (ResultSet rs = c.getMetaData().getTables(null, null, "I996_NV", null)) {
                        check(label, "getTables finds I996_NV", rs.next());
                        check(label, "getTables REMARKS [" + rs.getString("REMARKS") + "]", TEXT.equals(rs.getString("REMARKS")));
                    }
                    // Record only: the server refuses invalid UTF-8 in NVARCHAR.
                    try { exec(c, "INSERT INTO I996_NV VALUES (3, chr(164)||'uro', 'x')");
                        try (Statement s = c.createStatement(); ResultSet rs = s.executeQuery("SELECT NV FROM I996_NV WHERE ID = 3")) {
                            System.out.println("  info " + label + " chr(164) in NVARCHAR stored; read -> " + (rs.next() ? "[" + rs.getString(1) + "]" : "no row"));
                        } catch (SQLException e) { System.out.println("  info " + label + " chr(164) in NVARCHAR stored; read -> " + e.getSQLState() + " " + e.getMessage()); }
                    } catch (SQLException e) { System.out.println("  info " + label + " chr(164) in NVARCHAR refused: " + e.getSQLState() + " " + e.getMessage()); }
                    check(label, "the connection stays usable", c.isValid(5));
                } finally { exec(c, "DROP TABLE I996_NV IF EXISTS"); }
            } catch (SQLException e) {
                check(label, "run: " + e.getSQLState() + " " + e.getMessage(), false);
            }
        }
        System.out.println("Utf8Strict996E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed == 0 ? 0 : 1);
    }

    static void exec(Connection c, String sql) throws SQLException {
        try (Statement s = c.createStatement()) { s.execute(sql); }
    }

    static void check(String label, String what, boolean ok) {
        System.out.println((ok ? "  PASS " : "  FAIL ") + label + ": " + what);
        if (ok) passed++; else failed++;
    }
}
