package biz.smartassociates.smartwire.jdbc;

import java.io.StringReader;
import java.sql.*;

/**
 * #479: setNString, setNCharacterStream and setNClob bind as setString
 * (NPS NCHAR and NVARCHAR take the same text literal); the generated-keys
 * forms of prepareStatement fail before any SQL runs. Live proof: NString479E2E.
 */
public class NString479Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        FakeWire f = new FakeWire();
        for (int i = 0; i < 6; i++) f.P().T("V").D("x").C("SELECT").Z();
        Connection c = f.connection();
        String s = "a😀bé'";
        try (PreparedStatement p = c.prepareStatement("SELECT ?")) {
            p.setNString(1, s); p.executeQuery().close();
            p.setNCharacterStream(1, new StringReader(s)); p.executeQuery().close();
            p.setNCharacterStream(1, new StringReader(s + "tail"), s.length()); p.executeQuery().close();
            p.setNClob(1, new StringReader(s)); p.executeQuery().close();
            p.setNClob(1, new StringReader(s), s.length()); p.executeQuery().close();
            p.setNString(1, null); p.executeQuery().close();
            try { p.setNCharacterStream(1, new StringReader("ab"), 5); throw new AssertionError("a short reader must be refused"); }
            catch (SQLException e) { checks++; }
        }
        String lit = "'a😀bé'''";
        java.util.List<String> q = f.queries();
        for (int i = 0; i < 5; i++) eq("query " + i, q.get(i), "SELECT " + lit);
        eq("null", q.get(5), "SELECT NULL");

        FakeWire g = new FakeWire();
        Connection d = g.connection();
        try { d.prepareStatement("INSERT INTO T VALUES (1)", Statement.RETURN_GENERATED_KEYS); throw new AssertionError("keys"); }
        catch (SQLFeatureNotSupportedException e) { checks++; }
        try { d.prepareStatement("INSERT INTO T VALUES (1)", new int[]{1}); throw new AssertionError("int[]"); }
        catch (SQLFeatureNotSupportedException e) { checks++; }
        try { d.prepareStatement("INSERT INTO T VALUES (1)", new String[]{"ID"}); throw new AssertionError("String[]"); }
        catch (SQLFeatureNotSupportedException e) { checks++; }
        d.prepareStatement("INSERT INTO T VALUES (1)", Statement.NO_GENERATED_KEYS).close();
        eq("no SQL sent", g.queries().size(), 0);
        System.out.println("[OK] NString479Test: " + checks + " checks");
    }

    static void eq(String l, Object got, Object want) {
        if (!java.util.Objects.equals(got, want)) throw new AssertionError(l + ": got " + got + ", want " + want);
        checks++;
    }
}
