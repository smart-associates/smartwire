package biz.smartassociates.smartwire.jdbc;

import java.sql.*;

/**
 * #861: client-side usage errors carry a SQLSTATE, so a pool or an ORM can
 * classify them. 08003 closed connection, 24000 no current row or closed
 * ResultSet, 07009 column or parameter index, 42703 unknown column label,
 * HY010 closed statement, 07001 unbound parameter. Texts do not change.
 */
public class State861Test {
    static int checks;

    interface Call { void run() throws Exception; }

    static void state(String what, String want, String text, Call c) throws Exception {
        try { c.run(); throw new AssertionError(what + ": no error"); }
        catch (SQLException e) {
            if (!want.equals(e.getSQLState())) throw new AssertionError(what + ": state " + e.getSQLState() + ", want " + want);
            if (!e.getMessage().contains(text)) throw new AssertionError(what + ": text changed: " + e.getMessage());
            checks++;
        }
    }

    public static void main(String[] args) throws Exception {
        FakeWire f = new FakeWire();
        f.P().T("id").D("1").C("SELECT").Z();
        f.P().T("id").C("SELECT").Z();
        Connection c = f.connection();
        Statement s = c.createStatement();
        ResultSet rs = s.executeQuery("select id from t");
        state("no current row", "24000", "No current row", () -> rs.getInt(1));
        rs.next();
        state("index out of range", "07009", "Column index out of range: 9", () -> rs.getInt(9));
        state("unknown label", "42703", "No such column: nonexist", () -> rs.getInt("nonexist"));
        rs.close();
        state("closed ResultSet", "24000", "ResultSet is closed", () -> rs.next());
        PreparedStatement ps = c.prepareStatement("select ?");
        state("parameter index", "07009", "Parameter index out of range", () -> ps.setInt(5, 1));
        state("NUL byte", "22021", "NUL byte", () -> { ps.setString(1, "a\0b"); ps.executeQuery(); });
        Statement s2 = c.createStatement();
        s.close();
        state("closed Statement", "HY010", "Statement is closed", () -> s.executeQuery("select 1"));
        c.close();
        state("commit after close", "08003", "Connection is closed", () -> c.commit());
        state("rollback after close", "08003", "Connection is closed", () -> c.rollback());
        state("createStatement after close", "08003", "Connection is closed", () -> c.createStatement());
        state("prepareStatement after close", "08003", "Connection is closed", () -> c.prepareStatement("select ?"));
        state("old statement after close", "08003", "Connection is closed", () -> s2.executeQuery("select 1"));
        System.out.println("[OK] State861Test: " + checks + " checks");
    }
}
