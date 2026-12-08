package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.sql.*;
import java.util.Optional;
import java.util.Properties;

/**
 * Live proof for #282 (and #249): NPS answers the COMMIT of a transaction
 * that the server aborted with the tag COMMIT and the NOTICE "transaction is
 * aborted, COMMIT ignored; now accepting queries". The driver must throw
 * 40000, not report a commit.
 *
 * The failing statement goes straight to the wire, past the driver's own
 * transaction tracking, so the driver does not know that the transaction
 * failed (as a server-side abort it did not see). Then commit(),
 * setAutoCommit(true), SQL COMMIT and COMMIT WORK each must throw 40000, and
 * the row of the transaction must be absent.
 *
 *   SMARTWIRE_TEST_HOSTS     comma-separated appliances
 *   SMARTWIRE_TEST_USER      NPS user
 *   SMARTWIRE_TEST_PASSWORD  password
 *   SMARTWIRE_TEST_DB        a database where the user may CREATE TABLE (default SWTEST)
 *
 * Table SW282_T, dropped at the end.
 * Exit: 0 all passed, 1 a check failed, 2 a variable is missing.
 */
public class Commit282E2E {
    static int failed, passed;

    interface Commit { void run(Connection c) throws SQLException; }

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) {
            System.out.println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD");
            System.exit(2);
        }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "appliance " + (++n);   // never a lab host name in the output
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user, p)) {
                exec(c, "DROP TABLE SW282_T IF EXISTS");
                exec(c, "CREATE TABLE SW282_T (id INT)");
                try {
                    String[] names = {"commit()", "setAutoCommit(true)", "SQL COMMIT", "SQL COMMIT WORK"};
                    Commit[] calls = {Connection::commit, x -> x.setAutoCommit(true),
                        x -> exec(x, "COMMIT"), x -> exec(x, "COMMIT WORK")};
                    for (int i = 0; i < calls.length; i++) run(label, c, i + 1, names[i], calls[i]);
                    // Control: a healthy transaction still commits.
                    c.setAutoCommit(false);
                    exec(c, "INSERT INTO SW282_T VALUES (100)");
                    c.commit();
                    c.setAutoCommit(true);
                    ok(label, "control: a healthy transaction commits", count(c, 100) == 1, "row missing");
                } finally {
                    if (!c.getAutoCommit()) { try { c.rollback(); } catch (SQLException e) { /* best effort */ } c.setAutoCommit(true); }
                    exec(c, "DROP TABLE SW282_T IF EXISTS");
                }
            } catch (Exception e) {
                fail(label, "connection or unexpected error: " + e);
                e.printStackTrace(System.out);
            }
        }
        System.out.println("Commit282E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }

    static void run(String h, Connection c, int id, String name, Commit commit) throws Exception {
        c.setAutoCommit(false);
        exec(c, "INSERT INTO SW282_T VALUES (" + id + ")");
        // Past the driver: the server aborts the transaction, the driver does not see it.
        WireConnection w = wire(c);
        try { w.query("SELECT 1/0"); fail(h, name + ": the hidden failing statement did not fail"); }
        catch (java.io.IOException expected) { /* the server aborted the transaction */ }
        try {
            commit.run(c);
            fail(h, name + ": the COMMIT of the aborted transaction returned as a success");
        } catch (SQLException e) {
            ok(h, name + " throws 40000 with the notice", "40000".equals(e.getSQLState())
                && e.getMessage().contains("COMMIT ignored"), e.getSQLState() + " " + e.getMessage());
        }
        if (!c.getAutoCommit()) {
            if (((SmartWireConnection) c).inTransaction()) c.rollback();
            c.setAutoCommit(true);
        }
        ok(h, name + ": the row of the aborted transaction is absent", count(c, id) == 0, "row present");
        ok(h, name + ": the session works", count(c, -1) == 0, "");
    }

    static WireConnection wire(Connection c) throws Exception {
        java.lang.reflect.Field f = SmartWireConnection.class.getDeclaredField("wire");
        f.setAccessible(true);
        return (WireConnection) f.get(c);
    }

    static int count(Connection c, int id) throws SQLException {
        try (Statement s = c.createStatement(); ResultSet r = s.executeQuery("SELECT COUNT(*) FROM SW282_T WHERE id = " + id)) {
            r.next();
            return r.getInt(1);
        }
    }

    static void exec(Connection c, String sql) throws SQLException { try (Statement s = c.createStatement()) { s.execute(sql); } }

    static void ok(String h, String what, boolean good, String detail) {
        if (good) { passed++; System.out.println("  [ok]   [" + h + "] " + what); }
        else fail(h, what + ": " + detail);
    }

    static void fail(String h, String what) { failed++; System.out.println("  [FAIL] [" + h + "] " + what); }
}
