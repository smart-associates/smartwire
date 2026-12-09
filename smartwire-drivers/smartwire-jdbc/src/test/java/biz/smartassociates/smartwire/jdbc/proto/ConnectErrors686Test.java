package biz.smartassociates.smartwire.jdbc.proto;

import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.sql.*;
import java.util.Properties;

/**
 * #686: a refused login lost the server text (readN(500) waited for bytes the
 * server never sent, then EOF), and every connect failure had SQLSTATE null.
 * The frames are the forms NPS 7.2 and 11.2 send: a bare NUL-terminated text
 * after 'E', then the server closes the socket.
 */
public class ConnectErrors686Test {
    static int checks;
    static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError("FAIL " + what);
        checks++;
    }

    static String read(byte[] after) throws IOException {
        WireConnection w = new WireConnection();
        w.in = new ByteArrayInputStream(after);
        return w.readHandshakeError();
    }

    static String state(Throwable e) throws Exception {
        java.lang.reflect.Method m = Class.forName("biz.smartassociates.smartwire.jdbc.SmartWireConnection")
            .getDeclaredMethod("connectSqlState", Throwable.class);
        m.setAccessible(true);
        return (String) m.invoke(null, e);
    }

    public static void main(String[] a) throws Exception {
        String pw = "Password authentication failed for user 'SWPW'";
        check(pw.equals(read((pw + "\0").getBytes(StandardCharsets.UTF_8))), "bare text with NUL");
        check(pw.equals(read(pw.getBytes(StandardCharsets.UTF_8))), "bare text, then the server closes (no NUL)");
        String db = "FATAL 1:  Database \"SWRC_NODB\" does not exist.";
        check(db.equals(read((db + "\0").getBytes(StandardCharsets.UTF_8))), "missing database text");
        ByteArrayOutputStream hdr = new ByteArrayOutputStream();
        hdr.write(new byte[]{0, 0, 0, 0}); hdr.write(new byte[]{0, 0, 0, 5}); hdr.write("boom!".getBytes(StandardCharsets.US_ASCII));
        check("boom!".equals(read(hdr.toByteArray())), "header form: pad + length");
        try { read(new byte[0]); check(false, "no text must throw"); } catch (EOFException e) { checks++; }

        check("28P01".equals(state(new WireConnection.LoginRejectedException(pw))), "wrong password is 28P01");
        check("3D000".equals(state(new WireConnection.LoginRejectedException(db))), "missing database is 3D000");
        check("28000".equals(state(new WireConnection.LoginRejectedException("user is locked"))), "other refusal is 28000");
        check("08001".equals(state(new SocketTimeoutException("Connect timed out"))), "timeout is 08001");
        check("08001".equals(state(new EOFException())), "a drop is 08001");

        // The entry point: a server that answers nothing gives 08001, not null.
        try (ServerSocket ss = new ServerSocket(0, 5, InetAddress.getLoopbackAddress())) {
            Properties p = new Properties(); p.setProperty("password", "x");
            DriverManager.setLoginTimeout(2);
            try {
                Class.forName("biz.smartassociates.smartwire.jdbc.SmartWireDriver");
                DriverManager.getConnection("jdbc:smartwire://127.0.0.1:" + ss.getLocalPort() + "/SWTEST?user=U", p);
                check(false, "a silent server must fail");
            } catch (SQLException e) {
                check("08001".equals(e.getSQLState()), "silent server SQLSTATE 08001, got " + e.getSQLState());
            } finally {
                DriverManager.setLoginTimeout(0);
            }
        }
        System.out.println("[OK] ConnectErrors686Test: " + checks + " checks passed");
    }
}
