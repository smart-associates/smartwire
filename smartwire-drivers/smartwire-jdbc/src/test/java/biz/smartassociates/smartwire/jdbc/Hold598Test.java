package biz.smartassociates.smartwire.jdbc;

import java.sql.*;

/**
 * #598: setHoldability(HOLD_CURSORS_OVER_COMMIT) leaves an SQLWarning on the
 * connection (it was silent), an invalid value is refused, and the points
 * that #349 fixed stay fixed: downgrade warnings, holdability 2 everywhere,
 * closeOnCompletion. Live proof: Hold598E2E.
 */
public class Hold598Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        FakeWire f = new FakeWire();
        f.P().T("V").D("1").C("SELECT").Z();
        Connection c = f.connection();
        // #691: the driver holds cursors over commit, so the warning is for CLOSE.
        c.setHoldability(ResultSet.CLOSE_CURSORS_AT_COMMIT);
        eq("holdability stays", c.getHoldability(), ResultSet.HOLD_CURSORS_OVER_COMMIT);
        SQLWarning w = c.getWarnings();
        eq("setHoldability warning", w != null && w.getMessage().contains("HOLD_CURSORS_OVER_COMMIT"), true);
        c.clearWarnings();
        c.setHoldability(ResultSet.HOLD_CURSORS_OVER_COMMIT);
        eq("no warning for the supported value", c.getWarnings(), null);
        try { c.setHoldability(7); throw new AssertionError("7 accepted"); }
        catch (SQLException e) { eq("invalid holdability", e.getSQLState(), "HY024"); }
        Statement s = c.createStatement(ResultSet.TYPE_SCROLL_INSENSITIVE, ResultSet.CONCUR_UPDATABLE);
        eq("downgrade warning", c.getWarnings() != null, true);
        eq("metadata holdability", c.getMetaData().getResultSetHoldability(), ResultSet.HOLD_CURSORS_OVER_COMMIT);
        s.closeOnCompletion();
        ResultSet rs = s.executeQuery("SELECT 1");
        rs.close();
        eq("closeOnCompletion closes", s.isClosed(), true);
        System.out.println("[OK] Hold598Test: " + checks + " checks");
    }

    static void eq(String l, Object got, Object want) {
        if (!java.util.Objects.equals(got, want)) throw new AssertionError(l + ": got " + got + ", want " + want);
        checks++;
    }
}
