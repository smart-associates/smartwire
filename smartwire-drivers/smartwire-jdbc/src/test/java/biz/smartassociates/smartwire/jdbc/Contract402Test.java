package biz.smartassociates.smartwire.jdbc;

import java.sql.*;

/**
 * Offline checks for #402: isLast on an empty or closed result set, the
 * close of a connection with its objects, PreparedStatement.executeQuery(String)
 * and executeUpdate(String), and negative fetch sizes. Live proof: Contract402E2E.
 */
public class Contract402Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        // 1. isLast
        FakeWire a = new FakeWire();
        a.select("A", "1").Z().P().T("A").C("SELECT").Z().P().T("A").D("1").D("2").C("SELECT").Z();
        try (Statement s = a.connection().createStatement()) {
            ResultSet r1 = s.executeQuery("SELECT 1");
            r1.next();
            expect("isLast on the one row of a one-row result", r1.isLast());
            ResultSet e = s.executeQuery("SELECT 1 WHERE 1=0");
            expect("isLast is false on an empty result (before first)", !e.isLast());
            e.next();
            expect("isLast is false on an empty result (after next)", !e.isLast());
            ResultSet r = s.executeQuery("SELECT 1 UNION ALL SELECT 2");
            r.next();
            expect("isLast is false on row 1 of 2", !r.isLast());
            r.next();
            expect("isLast is true on row 2 of 2", r.isLast());
            r.close();
            try { r.isLast(); fail("isLast on a closed result set did not throw"); }
            catch (SQLException ex) { expect("isLast on a closed result set throws", true); }
            expect("an empty result is false also after close", closedEmptyThrows(e));
            // 4. fetch size
            try { s.setFetchSize(-1); fail("Statement.setFetchSize(-1) accepted"); }
            catch (SQLException ex) { expect("Statement.setFetchSize(-1) throws", true); }
            s.setFetchSize(10);
            expect("Statement.getFetchSize returns the hint", s.getFetchSize() == 10);
        }
        FakeWire f = new FakeWire();
        f.P().T("A").D("1").D("2").C("SELECT").Z();
        try (Statement s = f.connection().createStatement()) {
            ResultSet r = s.executeQuery("SELECT 1 UNION ALL SELECT 2");
            try { r.setFetchSize(-1); fail("ResultSet.setFetchSize(-1) accepted"); }
            catch (SQLException ex) { expect("ResultSet.setFetchSize(-1) throws", true); }
            r.setFetchSize(7);
            expect("ResultSet.getFetchSize returns the hint, not the row count", r.getFetchSize() == 7);
        }

        // 2. Connection.close closes statements and result sets
        FakeWire c = new FakeWire();
        c.P().T("A").D("1").D("2").C("SELECT").Z();
        Connection conn = c.connection();
        Statement st = conn.createStatement();
        PreparedStatement ps = conn.prepareStatement("SELECT 1");
        ResultSet rs = st.executeQuery("SELECT 1 UNION ALL SELECT 2");
        rs.next();
        Statement closedByUser = conn.createStatement();
        closedByUser.close();
        conn.close();
        expect("conn.close closes the statement", st.isClosed());
        expect("conn.close closes the prepared statement", ps.isClosed());
        expect("conn.close closes the result set", rs.isClosed());
        try { rs.next(); fail("next() after the connection close worked"); }
        catch (SQLException ex) { expect("rs.next() after the connection close throws", true); }
        try { rs.getInt(1); fail("getInt after the connection close worked"); }
        catch (SQLException ex) { expect("rs.getInt after the connection close throws", true); }

        // 3. PreparedStatement.executeQuery(String) and executeUpdate(String)
        FakeWire d = new FakeWire();
        d.select("A", "1").Z();
        try (PreparedStatement p = d.connection().prepareStatement("SELECT 1")) {
            try { p.executeQuery("SELECT 2"); fail("executeQuery(String) ran"); }
            catch (SQLException ex) { expect("PreparedStatement.executeQuery(String) throws", true); }
            try { p.executeUpdate("UPDATE t SET a = 1"); fail("executeUpdate(String) ran"); }
            catch (SQLException ex) { expect("PreparedStatement.executeUpdate(String) throws", true); }
            try { p.execute("UPDATE t SET a = 1"); fail("execute(String) ran"); }
            catch (SQLException ex) { expect("PreparedStatement.execute(String) throws", true); }
            expect("no text was sent to the server", d.queries().isEmpty());
            try (ResultSet q = p.executeQuery()) { q.next(); expect("executeQuery() still runs the prepared SQL", q.getInt(1) == 1); }
            expect("the prepared SQL was sent", d.queries().size() == 1 && d.queries().get(0).equals("SELECT 1"));
        }
        System.out.println("Contract402Test: " + checks + " checks passed");
    }

    static boolean closedEmptyThrows(ResultSet e) throws SQLException {
        e.close();
        try { e.isLast(); return false; } catch (SQLException ex) { return true; }
    }
    static void fail(String what) { System.out.println("[FAIL] " + what); System.exit(1); }
    static void expect(String what, boolean ok) {
        if (!ok) { System.out.println("[FAIL] " + what); System.exit(1); }
        checks++;
        System.out.println("[ok] " + what);
    }
}
