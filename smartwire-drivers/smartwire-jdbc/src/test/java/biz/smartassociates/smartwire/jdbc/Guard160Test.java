package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.io.*;
import java.lang.reflect.Field;
import java.net.ServerSocket;
import java.net.Socket;
import java.sql.*;

/**
 * Offline checks for #160: an OutOfMemoryError or a RuntimeException inside
 * the wire read closes the connection and reaches the caller as a
 * SQLException with SQLSTATE 08006, never as an unchecked exception. Each
 * check fails if the guard in SmartWireConnection.wireSender is removed.
 */
public class Guard160Test {
    private static int checks;

    public static void main(String[] args) throws Exception {
        guard("OutOfMemoryError", () -> { throw new OutOfMemoryError("Java heap space (test)"); }, "Java heap");
        guard("RuntimeException", () -> { throw new IllegalStateException("decoder bug (test)"); }, "internal error");
        System.out.println("Guard160Test: " + checks + " checks passed");
    }

    interface Boom { void go(); }

    static void guard(String what, Boom boom, String wantText) throws Exception {
        try (ServerSocket srv = new ServerSocket(0); Socket client = new Socket("127.0.0.1", srv.getLocalPort());
             Socket server = srv.accept()) {
            WireConnection w = new WireConnection();
            set(w, "sock", client);
            set(w, "out", new BufferedOutputStream(client.getOutputStream()));
            set(w, "in", new InputStream() {
                @Override public int read() { boom.go(); return -1; }
                @Override public int read(byte[] b, int o, int l) { boom.go(); return -1; }
            });
            SmartWireConnection.Sender sender = SmartWireConnection.wireSender(w);
            try { sender.send("SELECT 1"); fail(what + ": no exception"); }
            catch (SmartWireConnection.InternalWireError e) {
                expect(what + ": InternalWireError names the cause", e.getMessage().contains(wantText), e.getMessage());
            } catch (Throwable t) { fail(what + ": got " + t + ", want InternalWireError"); }
            expect(what + ": the wire is closed", !w.isOpen(), "still open");

            // Through a Statement: SQLSTATE 08006, the connection reports closed.
            WireConnection w2 = new WireConnection();
            try (Socket c2 = new Socket("127.0.0.1", srv.getLocalPort()); Socket s2 = srv.accept()) {
                set(w2, "sock", c2);
                set(w2, "out", new BufferedOutputStream(c2.getOutputStream()));
                set(w2, "in", new InputStream() {
                    @Override public int read() { boom.go(); return -1; }
                    @Override public int read(byte[] b, int o, int l) { boom.go(); return -1; }
                });
                SmartWireConnection conn = new SmartWireConnection(SmartWireConnection.wireSender(w2));
                try (Statement st = conn.createStatement()) {
                    st.executeQuery("SELECT 1");
                    fail(what + ": statement did not throw");
                } catch (SQLException e) {
                    expect(what + ": statement SQLSTATE 08006", "08006".equals(e.getSQLState()), e.getSQLState() + " " + e.getMessage());
                } catch (Throwable t) { fail(what + ": statement leaked " + t); }
            }
        }
    }

    static void set(Object o, String f, Object v) throws Exception {
        Field fl = WireConnection.class.getDeclaredField(f); fl.setAccessible(true); fl.set(o, v);
    }
    static void expect(String what, boolean ok, String detail) { if (!ok) fail(what + ": " + detail); checks++; System.out.println("[ok] " + what); }
    static void fail(String what) { System.out.println("[FAIL] " + what); System.exit(1); }
}
