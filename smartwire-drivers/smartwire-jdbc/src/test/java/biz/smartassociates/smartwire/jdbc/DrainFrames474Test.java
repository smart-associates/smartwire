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
    static final String NOFILE = noFile();
    static String noFile() {
        try {
            java.nio.file.Path d = java.nio.file.Files.createTempDirectory(java.nio.file.Paths.get(System.getenv().getOrDefault("TMPDIR", "/tmp")), "drain474");
            d.toFile().deleteOnExit();
            return d.resolve("never.csv").toString();
        } catch (java.io.IOException e) { throw new RuntimeException(e); }
    }
    static final byte[] ERR_FRAME = {0, 0, 0, 2, 0, 2, 'E', 'R', 0, 2, 'O', 'R'};

    public static void main(String[] args) throws Exception {
        try {
            afterError();
            afterOom();
            keepsExistingFile();
            errorStatusAndBigLog();
            stalledMidFrame();
            trickle();
        } finally { WireConnection.readNHookForTests = null; }
        System.out.println("PASS DrainFrames474Test: " + checks + " checks");
    }

    static void afterError() throws Exception {
        FakeWire f = new FakeWire();
        f.P().E("boom").u(NOFILE).U("a,b\n", "c,d\n").Z().select("A", "42").Z();
        SmartWireConnection c = f.connection();
        try (Statement s = c.createStatement()) {
            try { s.execute("SELECT boom"); fail("no error"); }
            catch (SQLException e) { expect("error drain: the statement fails (" + e.getSQLState() + ")", e.getMessage().contains("boom")); }
            expect("error drain: the connection stays open", !c.isClosed());
            expect("error drain: the late 'u' got the 4-byte ack", endsWithAck(f.sentBytes()));
            expect("error drain: the late 'u' made no file", !new java.io.File(NOFILE).exists());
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
                case "l": f.l(NOFILE, 1024); break;
                case "u": f.u(NOFILE); break;
                default: f.U("a,b\n"); break;
            }
            f.C("SELECT").Z().select("A", "42").Z();
            SmartWireConnection c = f.connection();
            WireConnection.readNHookForTests = oneShot(700);
            try (Statement s = c.createStatement()) {
                try { s.executeQuery("SELECT big"); fail("no error"); }
                catch (SQLException e) { expect("oom drain '" + frame + "': 53200 (" + e.getSQLState() + ")", "53200".equals(e.getSQLState())); }
                expect("oom drain '" + frame + "': the connection stays open", !c.isClosed());
                if (frame.equals("u")) expect("oom drain 'u': the ack went up", endsWithAck(f.sentBytes()));
                expect("oom drain '" + frame + "': no file exists", !new java.io.File(NOFILE).exists());
                if (frame.equals("l")) expect("oom drain 'l': the error frame went up", contains(f.sentBytes(), ERR_FRAME));
                try (ResultSet r = s.executeQuery("SELECT 42")) { r.next(); expect("oom drain '" + frame + "': the next query reads its own answer", r.getInt(1) == 42); }
            }
            WireConnection.readNHookForTests = null;
        }
    }

    /**
     * With unloadOverwrite=true, an unload that opens the named file empties it.
     * A late 'u' in a drain must leave an existing file as it is (this fails when
     * skipUnloadInit is swapped for extUnloadInit: the file would be truncated).
     */
    static void keepsExistingFile() throws Exception {
        for (boolean oom : new boolean[]{false, true}) {
            java.io.File keep = new java.io.File(new java.io.File(NOFILE).getParentFile(), "keep.csv");
            java.nio.file.Files.write(keep.toPath(), "KEEP".getBytes());
            FakeWire f = new FakeWire();
            f.P();
            if (oom) f.T("A").D(BIG); else f.E("boom");
            f.u(keep.getPath()).U("a\n");
            if (oom) f.C("SELECT");
            f.Z().select("A", "42").Z();
            WireConnection w = f.wire();
            w.unloadOverwrite = true;
            SmartWireConnection c = new SmartWireConnection(SmartWireConnection.wireSender(w));
            if (oom) WireConnection.readNHookForTests = oneShot(700);
            try (Statement s = c.createStatement()) {
                try { s.execute("SELECT x"); fail("no error"); } catch (SQLException e) { checks++; }
                try (ResultSet r = s.executeQuery("SELECT 42")) { r.next(); expect("keep file " + (oom ? "after OOM" : "after error") + ": next query", r.getInt(1) == 42); }
            }
            WireConnection.readNHookForTests = null;
            expect("keep file " + (oom ? "after OOM" : "after error") + ": the existing file is unchanged",
                new String(java.nio.file.Files.readAllBytes(keep.toPath())).equals("KEEP"));
            keep.delete();
        }
    }

    /** The ERROR status of 'U' (two int16-framed strings) and an 'e' log block of 20000 bytes (more than the 8 KiB skip buffer). */
    static void errorStatusAndBigLog() throws Exception {
        String bigLog = "L".repeat(20000);
        for (String frame : new String[]{"Uerr", "biglog"}) {
            for (boolean oom : new boolean[]{false, true}) {
                FakeWire f = new FakeWire();
                f.P();
                if (oom) f.T("A").D(BIG); else f.E("boom");
                if (frame.equals("Uerr")) f.u(NOFILE).Uerr("a\n", "disk full", "obj"); else f.e("/tmp/dir", "log.nzlog", 1, bigLog);
                if (oom) f.C("SELECT");
                f.Z().select("A", "42").Z();
                SmartWireConnection c = f.connection();
                if (oom) WireConnection.readNHookForTests = oneShot(700);
                String what = frame + (oom ? " after OOM" : " after error");
                try (Statement s = c.createStatement()) {
                    try { s.execute("SELECT x"); fail("no error"); } catch (SQLException e) { checks++; }
                    expect(what + ": the connection stays open", !c.isClosed());
                    try (ResultSet r = s.executeQuery("SELECT 42")) { r.next(); expect(what + ": the next query reads its own answer", r.getInt(1) == 42); }
                }
                WireConnection.readNHookForTests = null;
            }
        }
    }

    /** A server that sends the 'u' preamble one byte per 100 ms: each read is in time, the total is not. The drain must end at the deadline. */
    static void trickle() throws Exception {
        FakeWire head = new FakeWire();
        head.P().T("A").D(BIG);
        byte[] first = head.serverBytes();
        FakeWire frame = new FakeWire();
        frame.u(NOFILE).C("SELECT").Z();
        byte[] slow = frame.serverBytes();
        long saved = SmartWireConnection.drainDeadlineMs;
        SmartWireConnection.drainDeadlineMs = 1000;
        try (java.net.ServerSocket srv = new java.net.ServerSocket(0, 1, java.net.InetAddress.getLoopbackAddress());
             java.net.Socket client = new java.net.Socket(java.net.InetAddress.getLoopbackAddress(), srv.getLocalPort());
             java.net.Socket server = srv.accept()) {
            server.getOutputStream().write(first);
            server.getOutputStream().flush();
            Thread t = new Thread(() -> {
                try { for (byte b : slow) { server.getOutputStream().write(b); server.getOutputStream().flush(); Thread.sleep(100); } }
                catch (Exception ignore) { }
            });
            t.setDaemon(true); t.start();
            WireConnection w = new WireConnection();
            FakeWire.set(w, "sock", client);
            FakeWire.set(w, "out", new java.io.BufferedOutputStream(client.getOutputStream()));
            FakeWire.set(w, "in", new java.io.BufferedInputStream(client.getInputStream()));
            SmartWireConnection c = new SmartWireConnection(SmartWireConnection.wireSender(w));
            WireConnection.readNHookForTests = oneShot(700);
            long t0 = System.nanoTime();
            try (Statement s = c.createStatement()) {
                try { s.executeQuery("SELECT big"); fail("no error"); }
                catch (SQLException e) {
                    long ms = (System.nanoTime() - t0) / 1_000_000L;
                    expect("trickle: 08006 at the deadline, not after the slow frame (" + e.getSQLState() + ", " + ms + " ms)", "08006".equals(e.getSQLState()) && ms < 2200);
                }
            }
            expect("trickle: the connection is closed", c.isClosed());
        } finally {
            SmartWireConnection.drainDeadlineMs = saved;
            WireConnection.readNHookForTests = null;
        }
    }

    /** The server stops in the middle of a 'U' frame: the drain ends with the deadline error and the driver closes. */
    static void stalledMidFrame() throws Exception {
        FakeWire script = new FakeWire();
        script.P().T("A").D(BIG).u(NOFILE);
        // 'U' header and a DATA block that promises 100 bytes and sends 3
        java.io.ByteArrayOutputStream tail = new java.io.ByteArrayOutputStream();
        java.io.DataOutputStream d = new java.io.DataOutputStream(tail);
        d.write('U'); d.writeInt(-1); d.writeInt(0); d.writeInt(1); d.writeInt(100); d.write(new byte[3]);
        script.raw(tail.toByteArray());
        byte[] bytes = script.serverBytes();
        long saved = SmartWireConnection.drainDeadlineMs;
        SmartWireConnection.drainDeadlineMs = 1000;
        try (java.net.ServerSocket srv = new java.net.ServerSocket(0, 1, java.net.InetAddress.getLoopbackAddress());
             java.net.Socket client = new java.net.Socket(java.net.InetAddress.getLoopbackAddress(), srv.getLocalPort());
             java.net.Socket server = srv.accept()) {
            server.getOutputStream().write(bytes);
            server.getOutputStream().flush();
            WireConnection w = new WireConnection();
            FakeWire.set(w, "sock", client);
            FakeWire.set(w, "out", new java.io.BufferedOutputStream(client.getOutputStream()));
            FakeWire.set(w, "in", new java.io.BufferedInputStream(client.getInputStream()));
            SmartWireConnection c = new SmartWireConnection(SmartWireConnection.wireSender(w));
            WireConnection.readNHookForTests = oneShot(700);
            long t0 = System.nanoTime();
            try (Statement s = c.createStatement()) {
                try { s.executeQuery("SELECT big"); fail("no error"); }
                catch (SQLException e) {
                    long ms = (System.nanoTime() - t0) / 1_000_000L;
                    expect("stalled 'U': 08006 after about 1 s (" + e.getSQLState() + ", " + ms + " ms)", "08006".equals(e.getSQLState()) && ms < 5000);
                }
            }
            expect("stalled 'U': the connection is closed", c.isClosed());
        } finally {
            SmartWireConnection.drainDeadlineMs = saved;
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
