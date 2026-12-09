package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;
import java.io.*;
import java.net.*;
import java.sql.*;

/**
 * Offline checks for #473: an OutOfMemoryError while a result arrives.
 * 1. In a row body: the driver drains to 'Z', 53200, the connection stays open.
 * 2. A COMMIT after the point of the error: the drain reads its tag, so no
 *    transaction stays open, and the error names it.
 * 3. In a header read (4 bytes): the position is unknown, the driver closes (08006).
 * 4. In a later chunk of a long notice: the drain skips the whole rest.
 * 5. A second OutOfMemoryError in the drain: the driver closes.
 * 6. A server that stops sending: the drain deadline passes, the driver closes.
 * Live proof: Oom473E2E (NPS 11.2 only, #188).
 */
public class Oom473Test {
    static int checks;
    static final String BIG = "x".repeat(800);

    public static void main(String[] args) throws Exception {
        try {
            body();
            commitAfter();
            header();
            notice();
            secondOom();
            deadline();
        } finally {
            WireConnection.readNHookForTests = null;
        }
        System.out.println("PASS Oom473Test: " + checks + " checks");
    }

    /** The hook throws once, for the first read of at least min bytes. */
    static void once(int min) {
        final boolean[] fired = {false};
        WireConnection.readNHookForTests = n -> {
            if (n >= min && !fired[0]) { fired[0] = true; throw new OutOfMemoryError("test: Java heap space"); }
        };
    }

    static void body() throws Exception {
        FakeWire f = new FakeWire();
        f.P().T("A").D("1").D(BIG).D("3").C("SELECT").Z().select("A", "42").Z();
        Connection c = f.connection();
        once(700);
        try (Statement s = c.createStatement()) {
            try { s.executeQuery("SELECT big"); fail("no error"); }
            catch (SQLException e) { expect("row body: 53200 (" + e.getSQLState() + ")", "53200".equals(e.getSQLState())); }
            expect("row body: the connection stays open", !c.isClosed());
            try (ResultSet r = s.executeQuery("SELECT 42")) { r.next(); expect("row body: the next query reads its own answer", r.getInt(1) == 42); }
        }
    }

    static void commitAfter() throws Exception {
        FakeWire f = new FakeWire();
        f.P().C("BEGIN").Z()
         .P().T("A").D(BIG).C("SELECT").C("COMMIT").Z()
         .select("A", "42").Z();
        SmartWireConnection c = f.connection();
        c.setAutoCommit(false);
        once(700);
        try (Statement s = c.createStatement()) {
            try { s.execute("SELECT big; COMMIT"); fail("no error"); }
            catch (SQLException e) {
                expect("COMMIT after the error: 53200 (" + e.getSQLState() + ")", "53200".equals(e.getSQLState()));
                expect("COMMIT after the error: the error names it: " + e.getMessage(), e.getMessage().contains("COMMIT"));
            }
            expect("COMMIT after the error: no transaction stays open", !c.inTransaction() && !c.transactionFailed());
        }
    }

    static void header() throws Exception {
        FakeWire f = new FakeWire();
        f.P().T("A").D("1").C("SELECT").Z();
        Connection c = f.connection();
        once(4);   // the first read of 4 bytes is the marker of the first message
        try (Statement s = c.createStatement()) {
            try { s.executeQuery("SELECT 1"); fail("no error"); }
            catch (SQLException e) { expect("header read: 08006 (" + e.getSQLState() + ")", "08006".equals(e.getSQLState())); }
            expect("header read: the connection is closed", c.isClosed());
        }
    }

    static void notice() throws Exception {
        int keep = WireConnection.MAX_NOTICE_BYTES - 64, mb = 1 << 20;
        byte[] body = new byte[keep + 2 * mb + 1000];
        java.util.Arrays.fill(body, (byte) 'n');
        body[body.length - 1] = 0;
        FakeWire f = new FakeWire();
        f.P().msg('N', body).C("SET VARIABLE").Z().select("A", "42").Z();
        Connection c = f.connection();
        final int[] chunks = {0};
        WireConnection.readNHookForTests = n -> {
            if (n == mb && ++chunks[0] == 2) throw new OutOfMemoryError("test: Java heap space");
        };
        try (Statement s = c.createStatement()) {
            try { s.execute("SET x"); fail("no error"); }
            catch (SQLException e) { expect("notice chunk: 53200 (" + e.getSQLState() + ")", "53200".equals(e.getSQLState())); }
            WireConnection.readNHookForTests = null;
            try (ResultSet r = s.executeQuery("SELECT 42")) { r.next(); expect("notice chunk: the next query reads its own answer", r.getInt(1) == 42); }
        }
    }

    static void secondOom() throws Exception {
        // A second OutOfMemoryError in the drain (at the 'C' tag "SELECT", 7 bytes): the driver closes.
        FakeWire f = new FakeWire();
        f.P().T("A").D(BIG).C("SELECT").Z();
        Connection c = f.connection();
        final boolean[] first = {false};
        WireConnection.readNHookForTests = n -> {
            if (n >= 700 && !first[0]) { first[0] = true; throw new OutOfMemoryError("test: first"); }
            if (first[0] && n == 7) throw new OutOfMemoryError("test: second, in the drain");
        };
        try (Statement s = c.createStatement()) {
            try { s.executeQuery("SELECT big"); fail("no error"); }
            catch (SQLException e) { expect("second OutOfMemoryError: 08006 (" + e.getSQLState() + ")", "08006".equals(e.getSQLState())); }
            expect("second OutOfMemoryError: the connection is closed", c.isClosed());
        }
        WireConnection.readNHookForTests = null;
        // A drain that meets EOF (the script ends before 'Z'): the driver closes.
        FakeWire g = new FakeWire();
        g.P().T("A").D(BIG);
        Connection c2 = g.connection();
        once(700);
        try (Statement s = c2.createStatement()) {
            try { s.executeQuery("SELECT big"); fail("no error"); }
            catch (SQLException e) { expect("failed drain (EOF): 08006 (" + e.getSQLState() + ")", "08006".equals(e.getSQLState())); }
            expect("failed drain (EOF): the connection is closed", c2.isClosed());
        }
    }

    static void deadline() throws Exception {
        FakeWire script = new FakeWire();
        script.P().T("A").D(BIG);   // then nothing: the server neither ends nor closes
        byte[] bytes = script.serverBytes();
        long saved = SmartWireConnection.drainDeadlineMs;
        SmartWireConnection.drainDeadlineMs = 1000;
        try (ServerSocket srv = new ServerSocket(0, 1, InetAddress.getLoopbackAddress());
             Socket client = new Socket(InetAddress.getLoopbackAddress(), srv.getLocalPort());
             Socket server = srv.accept()) {
            server.getOutputStream().write(bytes);
            server.getOutputStream().flush();
            WireConnection w = new WireConnection();
            FakeWire.set(w, "sock", client);
            FakeWire.set(w, "out", new BufferedOutputStream(client.getOutputStream()));
            FakeWire.set(w, "in", new BufferedInputStream(client.getInputStream()));
            SmartWireConnection c = new SmartWireConnection(SmartWireConnection.wireSender(w));
            once(700);
            long t0 = System.nanoTime();
            try (Statement s = c.createStatement()) {
                try { s.executeQuery("SELECT big"); fail("no error"); }
                catch (SQLException e) {
                    long ms = (System.nanoTime() - t0) / 1_000_000L;
                    expect("drain deadline: 08006 after about 1 s (" + e.getSQLState() + ", " + ms + " ms)", "08006".equals(e.getSQLState()) && ms < 5000);
                }
            }
            expect("drain deadline: the connection is closed", c.isClosed());
        } finally {
            SmartWireConnection.drainDeadlineMs = saved;
        }
    }

    static void expect(String what, boolean ok) {
        if (!ok) fail(what);
        checks++;
        System.out.println("ok   " + what);
    }

    static void fail(String what) { System.out.println("FAIL " + what); System.exit(1); }
}
