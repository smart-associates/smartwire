package biz.smartassociates.smartwire.jdbc;

import java.nio.charset.StandardCharsets;
import java.sql.*;

/**
 * #691: ApplicationName was unknown to getClientInfo and setClientInfo,
 * getColumnPrivileges threw, and the driver reported CLOSE_CURSORS_AT_COMMIT
 * although a result set stays readable after commit (it is in memory).
 */
public class ClientInfo691Test {
    static int checks;
    static void eq(String l, Object got, Object want) {
        if (!java.util.Objects.equals(got, want)) throw new AssertionError(l + ": got " + got + ", want " + want);
        checks++;
    }

    public static void main(String[] a) throws Exception {
        FakeWire f = new FakeWire();
        f.C("SET VARIABLE").Z();                                   // answer to setClientInfo
        f.P().T("V").D("1").D("2").C("SELECT").Z();                // the query
        Connection c = f.connection();
        eq("no name before a set", c.getClientInfo("ApplicationName"), null);
        c.setClientInfo("ApplicationName", "SWFY_APP");
        eq("getClientInfo(name)", c.getClientInfo("ApplicationName"), "SWFY_APP");
        eq("getClientInfo()", c.getClientInfo().getProperty("ApplicationName"), "SWFY_APP");
        String sent = new String(f.sentBytes(), StandardCharsets.UTF_8);
        eq("the SET went to the server", sent.contains("SET CLIENT_APPLICATION_NAME TO 'SWFY_APP'"), true);
        try { c.setClientInfo("ApplicationName", "caf\u00e9"); throw new AssertionError("bad value accepted"); }
        catch (SQLClientInfoException e) { checks++; }
        try { c.setClientInfo("Other", "x"); throw new AssertionError("unknown name accepted"); }
        catch (SQLClientInfoException e) { eq("unknown name", e.getSQLState(), "HY024"); }

        DatabaseMetaData md = c.getMetaData();
        try (ResultSet r = md.getClientInfoProperties()) {
            eq("client info row", r.next() && "ApplicationName".equals(r.getString("NAME")), true);
        }
        try (ResultSet r = md.getColumnPrivileges(null, null, "T", "%")) {
            eq("getColumnPrivileges columns", r.getMetaData().getColumnCount(), 8);
            eq("getColumnPrivileges empty", r.next(), false);
        }

        eq("connection holdability", c.getHoldability(), ResultSet.HOLD_CURSORS_OVER_COMMIT);
        eq("metadata holdability", md.getResultSetHoldability(), ResultSet.HOLD_CURSORS_OVER_COMMIT);
        eq("supports HOLD", md.supportsResultSetHoldability(ResultSet.HOLD_CURSORS_OVER_COMMIT), true);
        eq("supports CLOSE", md.supportsResultSetHoldability(ResultSet.CLOSE_CURSORS_AT_COMMIT), false);
        c.clearWarnings();
        c.setHoldability(ResultSet.HOLD_CURSORS_OVER_COMMIT);
        eq("no warning for HOLD", c.getWarnings(), null);
        Statement s = c.createStatement();
        eq("statement holdability", s.getResultSetHoldability(), ResultSet.HOLD_CURSORS_OVER_COMMIT);
        ResultSet rs = s.executeQuery("SELECT V");
        eq("rs holdability", rs.getHoldability(), ResultSet.HOLD_CURSORS_OVER_COMMIT);
        eq("row 1", rs.next(), true);
        System.out.println("[OK] ClientInfo691Test: " + checks + " checks passed");
    }
}
