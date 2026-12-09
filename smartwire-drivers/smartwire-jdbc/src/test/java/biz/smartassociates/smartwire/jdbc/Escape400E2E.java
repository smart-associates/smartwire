package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/**
 * Live proof for #400. Env as Meta404E2E. Table SW400_T, dropped at the end.
 * It runs every {fn} name that DatabaseMetaData lists, so a listed name that
 * NPS cannot run fails here.
 */
public class Escape400E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        Map<String, String> calls = new LinkedHashMap<>();
        String num = "0.5", str = "' ab '", ts = "{ts '2020-01-05 03:04:05'}";
        for (String f : Escapes.NUMERIC.keySet()) calls.put(f, args(Escapes.NUMERIC.get(f), num, "2"));
        for (String f : Escapes.STRING.keySet()) calls.put(f, args(Escapes.STRING.get(f), f.equals("CHAR") || f.equals("SPACE") ? "65" : str, "2"));
        for (String f : Escapes.TIMEDATE.keySet()) calls.put(f, args(Escapes.TIMEDATE.get(f), ts, "2"));
        for (String f : Escapes.SYSTEM.keySet()) calls.put(f, args(Escapes.SYSTEM.get(f), "NULL", "2"));
        int n = 0;
        for (String h : hosts.split(",")) {
            String l = "appliance " + (++n);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/SWTEST?user=" + user, p);
                 Statement s = c.createStatement()) {
                eq(l, s, "SELECT {fn UCASE('a')}", "A");
                eq(l, s, "SELECT {d '2020-01-02'}", "2020-01-02");
                eq(l, s, "SELECT {t '03:04:05'}", "03:04:05");
                eq(l, s, "SELECT {ts '2024-01-02 03:04:05'}", "2024-01-02 03:04:05");
                // #765: since #674 getString of a BOOLEAN gives "true"/"false" on both
                // paths, not the raw "t". The negative cases prove that NPS honours
                // the escape character: '!_' matches only a literal underscore.
                eq(l, s, "SELECT 'a_b' LIKE 'a!_b' {escape '!'}", "true");
                eq(l, s, "SELECT 'axb' LIKE 'a!_b' {escape '!'}", "false");
                eq(l, s, "SELECT 'a%b' LIKE 'a!%b' {escape '!'}", "true");
                eq(l, s, "SELECT 'axyb' LIKE 'a!%b' {escape '!'}", "false");
                eq(l, s, "SELECT '{fn x}'", "{fn x}");
                eq(l, s, "SELECT {fn DAYOFWEEK({d '2020-01-05'})}", "1");   // a Sunday
                eq(l, s, "SELECT {fn LOG({fn EXP(1)})}", "1");
                eq(l, s, "SELECT {fn LENGTH('ab  ')}", "2");
                eq(l, s, "SELECT {fn LOCATE('c', 'abc')}", "3");
                eq(l, s, "SELECT {fn IFNULL(NULL, 7)}", "7");
                for (Map.Entry<String, String> e : calls.entrySet()) {
                    String q = "SELECT {fn " + e.getKey() + e.getValue() + "}";
                    try (ResultSet rs = s.executeQuery(q)) { rs.next(); check(l, q + " = " + rs.getString(1), true); }
                    catch (SQLException x) { check(l, q + ": " + x.getMessage(), false); }
                }
                s.execute("CREATE TABLE SW400_T (ID INTEGER) DISTRIBUTE ON (ID)");
                try {
                    s.execute("INSERT INTO SW400_T VALUES (1)");
                    s.execute("INSERT INTO SW400_T VALUES (2)");
                    eq(l, s, "SELECT COUNT(*) FROM {oj SW400_T x LEFT OUTER JOIN SW400_T y ON x.ID = y.ID + 1}", "2");
                    eq(l, s, "SELECT ID FROM SW400_T ORDER BY ID {limit 1 offset 1}", "2");
                } finally { s.execute("DROP TABLE SW400_T"); }
                try (PreparedStatement ps = c.prepareStatement("SELECT {fn LCASE(?)}")) {
                    ps.setString(1, "AB");
                    try (ResultSet rs = ps.executeQuery()) { rs.next(); check(l, "prepared {fn LCASE(?)} = ab", "ab".equals(rs.getString(1))); }
                }
                // #510: bound values keep their argument order in LOCATE.
                try (PreparedStatement ps = c.prepareStatement("SELECT {fn LOCATE(?, ?)}")) {
                    ps.setString(1, "b"); ps.setString(2, "abc");
                    try (ResultSet rs = ps.executeQuery()) { rs.next(); check(l, "prepared {fn LOCATE(?, ?)} = 2", rs.getInt(1) == 2); }
                }
                check(l, "nativeSQL", "SELECT NOW()".equals(c.nativeSQL("SELECT {fn NOW()}")));
                s.setEscapeProcessing(false);
                try { s.executeQuery("SELECT {fn UCASE('a')}"); check(l, "escapes off: server refuses the brace", false); }
                catch (SQLException x) { check(l, "escapes off: server refuses the brace", true); }
            }
        }
        System.out.println("Escape400E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }
    /** The argument list for the smallest supported argument count. */
    static String args(String[] forms, String a1, String a2) {
        for (int k = 0; k < forms.length; k++) if (forms[k] != null)
            return k == 0 ? "()" : k == 1 ? "(" + a1 + ")" : k == 2 ? "(" + a1 + ", " + a2 + ")" : "(" + a1 + ", " + a2 + ", 1)";
        throw new IllegalStateException();
    }
    static void eq(String h, Statement s, String q, String want) {
        try (ResultSet rs = s.executeQuery(q)) { rs.next(); String got = rs.getString(1); check(h, q + " = " + got, want.equals(got)); }
        catch (SQLException x) { check(h, q + ": " + x.getMessage(), false); }
    }
    static void check(String h, String what, boolean ok) {
        if (ok) { passed++; System.out.println("  ok  " + h + " " + what); } else { failed++; System.out.println("FAIL " + h + " " + what); }
    }
}
