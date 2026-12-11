package biz.smartassociates.smartwire.jdbc;

import java.nio.charset.StandardCharsets;
import java.sql.*;
import java.util.*;

/**
 * Live proof for #956 part 3: char_varchar_encoding on the UTF-8 session.
 * Table I956_ENC (dropped at the end) holds two rows:
 *   1: the text written through SQL (the server stores it as LATIN9);
 *   2: the UTF-8 bytes of the same text, stored with chr() as a loader of a
 *      UTF-8 file stores them.
 * Each value of the option reads both rows and a row with no table.
 * Small queries only (NPS 7.2 is fragile); every answer is read to its end.
 * Env: SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD, _DB (a scratch database).
 */
public class CharEncoding956E2E {
    static int failed, passed;
    static final String TEXT = "\u20acuro \u0160 \u017e \u0153 \u0178";
    /** Coordinator request: valid UTF-8 with a character outside LATIN9 (z with dot above). */
    static final String CAFE = "caf\u00e9 \u017c \u20ac";

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = System.getenv("SMARTWIRE_TEST_DB");
        if (hosts == null || user == null || pwd == null || db == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD, _DB"); System.exit(2); }
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "appliance " + (++n);
            String url = "jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user;
            try (Connection w = connect(url, pwd, null)) {
                exec(w, "DROP TABLE I956_ENC IF EXISTS");
                try {
                    exec(w, "CREATE TABLE I956_ENC (ID INT, V VARCHAR(40), C CHAR(14), F CHAR(5))");
                    exec(w, "INSERT INTO I956_ENC VALUES (1, '" + TEXT + "', '" + TEXT + "', 'ab')");
                    exec(w, "INSERT INTO I956_ENC VALUES (2, " + chr(TEXT) + ", 'x', " + chr("\u20ac") + ")");
                    exec(w, "INSERT INTO I956_ENC VALUES (3, " + chr(CAFE) + ", 'x', 'x')");
                    try (Statement s = w.createStatement();
                         ResultSet rs = s.executeQuery("SELECT OCTET_LENGTH(V) FROM I956_ENC ORDER BY ID")) {
                        rs.next(); int o1 = rs.getInt(1); rs.next(); int o2 = rs.getInt(1); rs.next(); int o3 = rs.getInt(1);
                        check(label, "stored bytes: row 1 " + o1 + " (LATIN9), row 2 " + o2 + " (UTF-8), row 3 " + o3 + " (UTF-8)",
                            o1 == 12 && o2 == 18 && o3 == 12);
                    }
                    // Record only: what the server does with a character outside LATIN9 in SQL text.
                    try (Statement s = w.createStatement();
                         ResultSet rs = s.executeQuery("SELECT '" + CAFE + "'::VARCHAR(40)")) {
                        rs.next();
                        System.out.println("  info " + label + " no-table literal '" + CAFE + "' -> [" + rs.getString(1) + "]");
                    } catch (SQLException e) {
                        System.out.println("  info " + label + " no-table literal '" + CAFE + "' -> " + e.getSQLState() + " " + e.getMessage());
                    }
                    for (String enc : new String[]{"latin9", "latin1", "utf8"}) {
                        String want = "utf8".equals(enc) ? CAFE : "latin1".equals(enc)
                            ? new String(CAFE.getBytes(StandardCharsets.UTF_8), StandardCharsets.ISO_8859_1)
                            : Latin9Ref.decode(CAFE.getBytes(StandardCharsets.UTF_8));
                        try (Connection c = connect(url, pwd, enc); Statement s = c.createStatement();
                             ResultSet rs = s.executeQuery("SELECT V FROM I956_ENC WHERE ID = 3")) {
                            rs.next();
                            String got = rs.getString(1);
                            check(label + " " + enc, "row 3 (UTF-8 bytes of '" + CAFE + "') -> [" + got + "] " + codes(got), want.equals(got));
                        }
                    }
                    String latin9Of2 = Latin9Ref.decode(TEXT.getBytes(StandardCharsets.UTF_8));
                    String latin1Of1 = "\u00a4uro \u00a6 \u00b8 \u00bd \u00be";
                    String latin1Of2 = new String(TEXT.getBytes(StandardCharsets.UTF_8), StandardCharsets.ISO_8859_1);
                    read(label, url, pwd, null, TEXT, TEXT + "  ", "ab   ", latin9Of2, null);
                    read(label, url, pwd, "latin9", TEXT, TEXT + "  ", "ab   ", latin9Of2, null);
                    read(label, url, pwd, "ISO-8859-15", TEXT, TEXT + "  ", "ab   ", latin9Of2, null);
                    read(label, url, pwd, "latin1", latin1Of1, latin1Of1 + "  ", "ab   ", latin1Of2, null);
                    read(label, url, pwd, "utf8", null, null, "ab   ", TEXT, "\u20ac  ");
                    read(label, url, pwd, "UTF-8", null, null, "ab   ", TEXT, "\u20ac  ");
                    transactions(label, url, pwd);
                    try (Connection bad = connect(url, pwd, "cp1252")) {
                        check(label, "char_varchar_encoding=cp1252 refused", false);
                    } catch (SQLException e) {
                        check(label, "char_varchar_encoding=cp1252 refused at connect: " + e.getSQLState() + " " + e.getMessage(),
                            "HY024".equals(e.getSQLState()) && e.getMessage().contains("char_varchar_encoding"));
                    }
                } finally { exec(w, "DROP TABLE I956_ENC IF EXISTS"); }
            } catch (Exception e) { failed++; System.out.println("FAIL " + label + ": " + e); }
        }
        System.out.println("CharEncoding956E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }

    /** One connection with the option {@code enc} (null: not set). A null row-1 expectation means 22021. */
    static void read(String label, String url, String pwd, String enc, String v1, String c1, String f1, String v2, String f2) throws SQLException {
        String tag = label + " " + (enc == null ? "(not set)" : enc);
        try (Connection c = connect(url, pwd, enc); Statement s = c.createStatement()) {
            if (v1 == null) {
                try (ResultSet rs = s.executeQuery("SELECT V, C, F FROM I956_ENC WHERE ID = 1")) {
                    rs.next();
                    check(tag, "row 1 (LATIN9 bytes) must fail, got [" + rs.getString(1) + "]", false);
                } catch (SQLDataException e) {
                    check(tag, "row 1 (LATIN9 bytes) -> " + e.getSQLState() + " " + e.getMessage(), "22021".equals(e.getSQLState()));
                }
            } else {
                try (ResultSet rs = s.executeQuery("SELECT V, C, F FROM I956_ENC WHERE ID = 1")) {
                    rs.next();
                    String gv = rs.getString(1), gc = rs.getString(2), gf = rs.getString(3);
                    check(tag, "row 1 V [" + gv + "] C [" + gc + "] F [" + gf + "]", v1.equals(gv) && c1.equals(gc) && f1.equals(gf));
                }
            }
            try (ResultSet rs = s.executeQuery("SELECT V, F FROM I956_ENC WHERE ID = 2")) {
                rs.next();
                String gv = rs.getString(1), gf = rs.getString(2);
                check(tag, "row 2 (UTF-8 bytes) V [" + gv + "] F [" + gf + "]", v2.equals(gv) && (f2 == null || f2.equals(gf)));
            }
            try (ResultSet rs = s.executeQuery("SELECT '" + TEXT + "'::VARCHAR(40), '" + TEXT + "'::CHAR(14)")) {
                rs.next();
                String g1 = rs.getString(1), g2 = rs.getString(2);
                check(tag, "no table (text row) [" + g1 + "] [" + g2 + "]", TEXT.equals(g1) && (TEXT + "  ").equals(g2));
            }
            try (ResultSet rs = s.executeQuery("SELECT 1")) {
                check(tag, "the connection runs the next statement", rs.next() && rs.getInt(1) == 1);
            }
        }
    }

    /**
     * #956 review (coordinator decision): 22021 is a read error of the driver
     * and leaves the transaction usable. Row 1 holds LATIN9 bytes, so utf8
     * refuses it. Small answers only, each read to its end.
     */
    static void transactions(String label, String url, String pwd) throws SQLException {
        String tag = label + " utf8 tx";
        try (Connection c = connect(url, pwd, "utf8")) {
            c.setAutoCommit(false);
            try (Statement s = c.createStatement()) {
                // 22021 in a transaction, then a write, the next statement and commit().
                try (ResultSet rs = s.executeQuery("SELECT V FROM I956_ENC WHERE ID = 1")) {
                    rs.next();
                    check(tag, "row 1 must fail", false);
                } catch (SQLDataException e) {
                    check(tag, "row 1 -> " + e.getSQLState(), "22021".equals(e.getSQLState()));
                }
                s.executeUpdate("INSERT INTO I956_ENC VALUES (9, 'tx', 'x', 'x')");
                try (ResultSet rs = s.executeQuery("SELECT COUNT(*) FROM I956_ENC WHERE ID = 9")) {
                    check(tag, "the next statement runs after 22021 (no 25P02)", rs.next() && rs.getInt(1) == 1);
                }
                c.commit();
                // Early close: read row 2 (good), close before row 1 (bad) of a
                // streamed set; the transaction goes on and commits.
                s.setFetchSize(1);
                try (ResultSet rs = s.executeQuery("SELECT V FROM I956_ENC WHERE ID IN (1, 2) ORDER BY ID DESC")) {
                    check(tag, "early close: the first row is row 2", rs.next() && TEXT.equals(rs.getString(1)));
                }
                s.setFetchSize(0);
                s.executeUpdate("DELETE FROM I956_ENC WHERE ID = 9");
                c.commit();
                try (ResultSet rs = s.executeQuery("SELECT COUNT(*) FROM I956_ENC WHERE ID = 9")) {
                    check(tag, "early close: the DELETE after it committed", rs.next() && rs.getInt(1) == 0);
                }
                c.commit();
                // A server error after the decode error: the server SQLSTATE wins, 25P02 follows.
                try {
                    s.execute("SELECT V FROM I956_ENC WHERE ID = 1; SELECT 1/0");
                    check(tag, "bad row then 1/0 must fail", false);
                } catch (SQLException e) {
                    check(tag, "bad row then 1/0 -> " + e.getSQLState() + " (server error wins)", !"22021".equals(e.getSQLState()));
                }
                try {
                    s.executeQuery("SELECT 1").close();
                    check(tag, "25P02 after the server error", false);
                } catch (SQLException e) {
                    check(tag, "after the server error -> " + e.getSQLState(), "25P02".equals(e.getSQLState()));
                }
                c.rollback();
                try (ResultSet rs = s.executeQuery("SELECT 1")) {
                    check(tag, "rollback() ends the failed transaction", rs.next() && rs.getInt(1) == 1);
                }
                c.commit();
            }
        }
    }

    static Connection connect(String url, String pwd, String enc) throws SQLException {
        Properties p = new Properties();
        p.setProperty("password", pwd);
        if (enc != null) p.setProperty("char_varchar_encoding", enc);
        return DriverManager.getConnection(url, p);
    }

    static String codes(String s) {
        StringBuilder b = new StringBuilder();
        for (char ch : s.toCharArray()) b.append(b.length() == 0 ? "U+" : " U+").append(String.format("%04X", (int) ch));
        return b.toString();
    }

    /** The UTF-8 bytes of s as an SQL chr() chain, so the server stores the bytes as they are. */
    static String chr(String s) {
        StringBuilder b = new StringBuilder();
        for (byte x : s.getBytes(StandardCharsets.UTF_8)) {
            if (b.length() > 0) b.append("||");
            b.append("chr(").append(x & 0xFF).append(')');
        }
        return b.toString();
    }

    /** The test's own LATIN9 table, independent of the driver code. */
    static final class Latin9Ref {
        static String decode(byte[] v) {
            String s = new String(v, StandardCharsets.ISO_8859_1);
            return s.replace('\u00a4', '\u20ac').replace('\u00a6', '\u0160').replace('\u00a8', '\u0161')
                .replace('\u00b4', '\u017d').replace('\u00b8', '\u017e').replace('\u00bc', '\u0152')
                .replace('\u00bd', '\u0153').replace('\u00be', '\u0178');
        }
    }

    static void exec(Connection c, String s) throws SQLException { try (Statement st = c.createStatement()) { st.execute(s); } }
    static void check(String h, String what, boolean ok) {
        if (ok) { passed++; System.out.println("  ok  " + h + " " + what); } else { failed++; System.out.println("FAIL " + h + " " + what); }
    }
}
