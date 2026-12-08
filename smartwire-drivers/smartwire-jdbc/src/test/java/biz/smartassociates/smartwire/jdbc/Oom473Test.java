package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;
import java.sql.*;

/**
 * Offline check for #473: an OutOfMemoryError while a row arrives no longer
 * closes the socket mid-result. The driver reads the rest of the answer to
 * 'Z' without keeping it, the caller gets SQLSTATE 53200, and the next query
 * on the connection works. Live proof: Oom473E2E (NPS 11.2 only, #188).
 */
public class Oom473Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        String big = "x".repeat(800);
        FakeWire f = new FakeWire();
        f.P().T("A").D("1").D(big).D("3").C("SELECT").Z()
         .select("A", "42").Z();
        Connection c = f.connection();
        final boolean[] fired = {false};
        WireConnection.readNHookForTests = n -> {
            if (n >= 700 && !fired[0]) { fired[0] = true; throw new OutOfMemoryError("test: Java heap space"); }
        };
        try (Statement s = c.createStatement()) {
            try { s.executeQuery("SELECT big"); fail("no error"); }
            catch (SQLException e) {
                expect("an OutOfMemoryError gives 53200 (" + e.getSQLState() + ": " + e.getMessage() + ")", "53200".equals(e.getSQLState()));
            }
            expect("the connection stays open", !c.isClosed());
            try (ResultSet r = s.executeQuery("SELECT 42")) {
                r.next();
                expect("the next query reads its own answer", r.getInt(1) == 42);
            }
        } finally {
            WireConnection.readNHookForTests = null;
        }
        System.out.println("PASS Oom473Test: " + checks + " checks");
    }

    static void expect(String what, boolean ok) {
        if (!ok) fail(what);
        checks++;
        System.out.println("ok   " + what);
    }

    static void fail(String what) { System.out.println("FAIL " + what); System.exit(1); }
}
