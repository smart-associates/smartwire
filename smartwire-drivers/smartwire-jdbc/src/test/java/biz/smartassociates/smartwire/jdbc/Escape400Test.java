package biz.smartassociates.smartwire.jdbc;

import java.sql.*;

/** #400: JDBC escape syntax. Offline: nativeSQL, the translation, setEscapeProcessing, metadata lists. */
public class Escape400Test {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        final java.util.List<String> sent = new java.util.ArrayList<>();
        Connection c = new SmartWireConnection(new SmartWireConnection.Sender() {
            public biz.smartassociates.smartwire.jdbc.proto.WireConnection.Result send(String sql) { sent.add(sql); return null; }
            public String txTag() { return null; }
            public int tagsAfterTx() { return 0; }
            public boolean abortState() { return false; }
        });
        eq("fn UCASE", c.nativeSQL("SELECT {fn UCASE('a')}"), "SELECT UPPER('a')");
        eq("fn NOW", c.nativeSQL("SELECT {fn NOW()}"), "SELECT NOW()");
        eq("fn nested", c.nativeSQL("SELECT {fn UCASE({fn LTRIM(' a')})}"), "SELECT UPPER(LTRIM(' a'))");
        eq("fn args with commas", c.nativeSQL("SELECT {fn LOCATE('a,b', SUBSTR(x, 1, 2))}"), "SELECT POSITION('a,b' IN SUBSTR(x, 1, 2))");
        eq("fn LOG is natural", c.nativeSQL("{fn LOG(2)}"), "LN(2)");
        eq("fn unknown name as written", c.nativeSQL("{fn ISNULL(x)}"), "ISNULL(x)");
        eq("d", c.nativeSQL("SELECT {d '2020-01-02'}"), "SELECT DATE '2020-01-02'");
        eq("t", c.nativeSQL("SELECT {t '03:04:05'}"), "SELECT TIME '03:04:05'");
        eq("ts", c.nativeSQL("SELECT {ts '2024-01-02 03:04:05'}"), "SELECT TIMESTAMP '2024-01-02 03:04:05'");
        eq("oj", c.nativeSQL("SELECT 1 FROM {oj A x LEFT OUTER JOIN B y ON x.ID=y.ID}"), "SELECT 1 FROM A x LEFT OUTER JOIN B y ON x.ID=y.ID");
        eq("escape", c.nativeSQL("SELECT 'a_b' LIKE 'a!_b' {escape '!'}"), "SELECT 'a_b' LIKE 'a!_b' ESCAPE '!'");
        eq("limit", c.nativeSQL("SELECT 1 {limit 1 offset 0}"), "SELECT 1 LIMIT 1 offset 0");
        eq("call", c.nativeSQL("{call P(1)}"), "CALL P(1)");
        eq("literal untouched", c.nativeSQL("SELECT '{fn x}', \"{d}\" -- {ts\n/* {oj */ 1"), "SELECT '{fn x}', \"{d}\" -- {ts\n/* {oj */ 1");
        eq("case of keyword", c.nativeSQL("SELECT {FN ucase('a')}"), "SELECT UPPER('a')");
        refused(c, "SELECT {fn UCASE('a')");
        refused(c, "SELECT {xyz 1}");
        refused(c, "SELECT {fn UCASE('a', 'b')}");

        // #400: escape processing on by default, off after setEscapeProcessing(false).
        Statement s = c.createStatement();
        s.execute("UPDATE T SET D = {d '2020-01-02'}");
        eq("execute translates", last(sent), "UPDATE T SET D = DATE '2020-01-02'");
        s.addBatch("UPDATE T SET A = {fn UCASE(A)}");
        s.executeBatch();
        eq("addBatch translates", last(sent), "UPDATE T SET A = UPPER(A)");
        s.setEscapeProcessing(false);
        try { s.execute("SELECT {fn UCASE('a')}"); } catch (SQLException ignored) { }
        eq("escapes off: sent as typed", last(sent), "SELECT {fn UCASE('a')}");
        PreparedStatement ps = c.prepareStatement("UPDATE T SET A = {fn LCASE(?)}");
        ps.setString(1, "X");
        ps.executeUpdate();
        eq("prepared translates", last(sent), "UPDATE T SET A = LOWER('X')");

        DatabaseMetaData md = c.getMetaData();
        check("getNumericFunctions", md.getNumericFunctions().contains("POWER") && md.getNumericFunctions().contains("ABS"));
        check("getStringFunctions", md.getStringFunctions().contains("UCASE"));
        check("getTimeDateFunctions", md.getTimeDateFunctions().contains("CURDATE"));
        check("getSystemFunctions", md.getSystemFunctions().contains("IFNULL"));

        System.out.println("Escape400Test: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }
    static String last(java.util.List<String> l) { return l.isEmpty() ? null : l.get(l.size() - 1); }
    static void refused(Connection c, String sql) {
        try { c.nativeSQL(sql); check("refused " + sql, false); }
        catch (SQLException e) { check("refused " + sql + " (" + e.getSQLState() + ")", "42601".equals(e.getSQLState())); }
    }
    static void eq(String what, String got, String want) { check(what + " -> [" + got + "]", want.equals(got)); }
    static void check(String what, boolean ok) {
        if (ok) { passed++; System.out.println("  ok  " + what); } else { failed++; System.out.println("FAIL " + what); }
    }
}
