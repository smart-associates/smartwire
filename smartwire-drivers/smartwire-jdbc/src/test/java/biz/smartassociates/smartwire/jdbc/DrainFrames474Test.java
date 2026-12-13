package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;
import java.sql.*;

/**
 * Offline checks: the drains read the external-table frames by their layouts.
 * 1. drainToReady (after an 'E'): late 'u' (acked, no file) and 'U' (blocks kept nowhere).
 * 2. drainAfterOom (after an OutOfMemoryError): 'x' with a non-zero field, 'e' log
 *    file, late 'l' (gets the error frame, no file), 'u' and 'U'.
 * Each case ends with a query that reads its own answer: the session is in step.
 */
public class DrainFrames474Test {
    static int checks;
    static final String BIG = "x".repeat(800);
    static final byte[] ERR_FRAME = {0, 0, 0, 2, 0, 2, 'E', 'R', 0, 2, 'O', 'R'};

    public static void main(String[] args) throws Exception {
        try {
            afterError();
            afterOom();
        } finally { WireConnection.readNHookForTests = null; }
        System.out.println("PASS DrainFrames474Test: " + checks + " checks");
    }

    static void afterError() throws Exception {
        FakeWire f = new FakeWire();
        f.P().E("boom").u("/nonexistent/drain474.csv").U("a,b\n", "c,d\n").Z().select("A", "42").Z();
        SmartWireConnection c = f.connection();
        try (Statement s = c.createStatement()) {
            try { s.execute("SELECT boom"); fail("no error"); }
            catch (SQLException e) { expect("error drain: the statement fails (" + e.getSQLState() + ")", e.getMessage().contains("boom")); }
            expect("error drain: the connection stays open", !c.isClosed());
            expect("error drain: the late 'u' got the 4-byte ack", endsWithAck(f.sentBytes()));
            try (ResultSet r = s.executeQuery("SELECT 42")) { r.next(); expect("error drain: the next query reads its own answer", r.getInt(1) == 42); }
        }
    }

    static void afterOom() throws Exception {
        for (String frame : new String[]{"x", "e", "l", "u", "U"}) {
            FakeWire f = new FakeWire();
            f.P().T("A").D(BIG);
            switch (frame) {
                case "x": f.raw(new byte[]{(byte) 0x78, -1, -1, -1, -1, 0, 0, 1, 0}); break;   // field 256: no length
                case "e": f.e("/tmp/dir", "log.nzlog", 1, "log text"); break;
                case "l": f.l("/nonexistent/drain474.csv", 1024); break;
                case "u": f.u("/nonexistent/drain474.csv"); break;
                default: f.U("a,b\n"); break;
            }
            f.C("SELECT").Z().select("A", "42").Z();
            SmartWireConnection c = f.connection();
            WireConnection.readNHookForTests = oneShot(700);
            try (Statement s = c.createStatement()) {
                try { s.executeQuery("SELECT big"); fail("no error"); }
                catch (SQLException e) { expect("oom drain '" + frame + "': 53200 (" + e.getSQLState() + ")", "53200".equals(e.getSQLState())); }
                expect("oom drain '" + frame + "': the connection stays open", !c.isClosed());
                if (frame.equals("l")) expect("oom drain 'l': the error frame went up", contains(f.sentBytes(), ERR_FRAME));
                try (ResultSet r = s.executeQuery("SELECT 42")) { r.next(); expect("oom drain '" + frame + "': the next query reads its own answer", r.getInt(1) == 42); }
            }
            WireConnection.readNHookForTests = null;
        }
    }

    static java.util.function.IntConsumer oneShot(int min) {
        final boolean[] fired = {false};
        return n -> { if (n >= min && !fired[0]) { fired[0] = true; throw new OutOfMemoryError("test: Java heap space"); } };
    }

    /** The client wrote its SQL (which ends in one NUL), then the 4-byte ack: five zero bytes. */
    static boolean endsWithAck(byte[] b) {
        if (b.length < 5) return false;
        for (int i = b.length - 5; i < b.length; i++) if (b[i] != 0) return false;
        return true;
    }

    static boolean contains(byte[] hay, byte[] needle) {
        outer:
        for (int i = 0; i + needle.length <= hay.length; i++) {
            for (int j = 0; j < needle.length; j++) if (hay[i + j] != needle[j]) continue outer;
            return true;
        }
        return false;
    }

    static void expect(String what, boolean ok) {
        if (!ok) fail(what);
        checks++;
        System.out.println("ok   " + what);
    }

    static void fail(String what) { System.out.println("FAIL " + what); System.exit(1); }
}
