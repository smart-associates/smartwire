package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.List;

/**
 * Offline checks for #183: a PreparedStatement parameter that was never set
 * (or was cleared by clearParameters) makes execute, executeQuery,
 * executeUpdate and addBatch throw 07001, and nothing is sent. setNull still
 * sends NULL. The live proof is StatementE2E.
 */
public class UnsetParam183Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        FakeWire w = new FakeWire();
        w.C("INSERT 0 1").Z().C("INSERT 0 1").Z();
        SmartWireConnection c = w.connection();
        try (PreparedStatement ps = c.prepareStatement("INSERT INTO t VALUES (?, ?)")) {
            // 1. No parameter set: every execute path throws 07001 and sends nothing.
            unset("execute, none set", ps::execute, w, 0);
            unset("executeUpdate, none set", ps::executeUpdate, w, 0);
            unset("executeQuery, none set", ps::executeQuery, w, 0);
            unset("addBatch, none set", ps::addBatch, w, 0);
            expect("addBatch that failed added nothing", ps.executeBatch().length == 0 && w.queries().isEmpty(), w.queries().toString());

            // 2. One of two set: the message names parameter 2.
            ps.setInt(1, 1);
            try { ps.executeUpdate(); fail("one of two set: no throw"); }
            catch (SQLException e) {
                expect("one of two set: 07001", "07001".equals(e.getSQLState()), e.getSQLState());
                expect("one of two set: the message names parameter 2", e.getMessage().contains("parameter 2"), e.getMessage());
            }
            expect("one of two set: nothing sent", w.queries().isEmpty(), w.queries().toString());

            // 3. setNull is a set value: NULL is sent.
            ps.setNull(2, Types.VARCHAR);
            expect("setNull: executeUpdate returns 1", ps.executeUpdate() == 1, "");
            expect("setNull: NULL sent", w.queries().equals(List.of("INSERT INTO t VALUES ( 1, NULL)")), w.queries().toString());

            // 4. setObject(null) is also a set value (JDBC allows it as NULL).
            ps.setObject(2, null);
            expect("setObject(null): executeUpdate returns 1", ps.executeUpdate() == 1, "");

            // 5. clearParameters unsets every parameter again.
            ps.clearParameters();
            unset("execute after clearParameters", ps::execute, w, 2);
            ps.setInt(1, 5);
            unset("addBatch after clearParameters, one set", ps::addBatch, w, 2);
        }

        // 6. No placeholders: nothing to set, the statement runs.
        FakeWire z = new FakeWire();
        z.C("INSERT 0 1").Z();
        try (PreparedStatement ps = z.connection().prepareStatement("INSERT INTO t VALUES (1)")) {
            expect("no placeholders: runs", ps.executeUpdate() == 1, "");
        }

        // 7. CallableStatement {? = call p(?)}: the return value is not an IN parameter.
        FakeWire k = new FakeWire();
        k.select("P", "7").Z();
        try (CallableStatement cs = k.connection().prepareCall("{? = call p(?)}")) {
            try { cs.execute(); fail("callable: unset argument did not throw"); }
            catch (SQLException e) {
                expect("callable: unset argument throws 07001", "07001".equals(e.getSQLState()), e.getSQLState());
                expect("callable: the message names the caller's index 2", e.getMessage().contains("parameter 2"), e.getMessage());
            }
            expect("callable: nothing sent", k.queries().isEmpty(), k.queries().toString());
            cs.registerOutParameter(1, Types.INTEGER);
            cs.setInt(2, 3);
            cs.execute();
            expect("callable: runs when the argument is set", k.queries().equals(List.of("CALL p( 3)")), k.queries().toString());
        }
        System.out.println("UnsetParam183Test: " + checks + " checks passed");
    }

    interface Call { void run() throws SQLException; }

    static void unset(String what, Call call, FakeWire w, int sentBefore) {
        try { call.run(); fail(what + ": no throw"); }
        catch (SQLException e) {
            expect(what + ": 07001", "07001".equals(e.getSQLState()), e.getSQLState() + " " + e.getMessage());
            expect(what + ": the message says not set", e.getMessage().contains("not set"), e.getMessage());
        }
        expect(what + ": nothing sent", w.queries().size() == sentBefore, w.queries().toString());
    }

    static void expect(String what, boolean ok, String detail) {
        if (!ok) fail(what + ": " + detail);
        checks++;
        System.out.println("[ok] " + what);
    }
    static void fail(String what) { System.out.println("[FAIL] " + what); System.exit(1); }
}
