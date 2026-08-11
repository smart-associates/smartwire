package biz.smartassociates.smartwire.jdbc.proto;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.IOException;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;

/**
 * Regression test for the "auth error swallowed to a frame letter" defect:
 * every "unexpected frame" check in the handshake/auth path used to print
 * only the wire frame letter ("GSS auth: expected 'R' continuation, got
 * 'E'") and threw away the server's ErrorResponse body. Live case: an
 * appliance refusing GSS auth for a user pinned to AUTH LOCAL said exactly
 * why, and the driver discarded it, costing four rounds of guessing.
 *
 * Follows this project's existing plain-main()-test convention (no JUnit
 * dependency). Uses a real loopback ServerSocket (not a mock) so the actual
 * byte-reading code in WireConnection (readByte/readN/readI32) is exercised
 * against a synthetic ErrorResponse frame — no appliance required.
 *
 * Run:
 *   java -cp target/classes:target/test-classes biz.smartassociates.smartwire.jdbc.proto.WireErrorFrameTest
 */
public class WireErrorFrameTest {

    private static int checks = 0;

    public static void main(String[] args) throws Exception {
        testExpectNSurfacesServerMessage();
        testExpectNNonErrorStillReportsFrameLetter();
        System.out.println("[OK] WireErrorFrameTest: " + checks + " checks passed");
    }

    private static void check(boolean cond, String msg) {
        checks++;
        if (!cond) throw new AssertionError("FAILED: " + msg);
    }

    /** Writes an ErrorResponse body: [int32 len][utf8 text] (no leading 'E' —
     *  the caller reads that frame byte itself before dispatching to expectN). */
    private static void writeErrorBody(java.io.OutputStream out, String msg) throws IOException {
        byte[] body = msg.getBytes(StandardCharsets.UTF_8);
        int len = body.length;
        out.write(new byte[]{
                (byte) (len >>> 24), (byte) (len >>> 16), (byte) (len >>> 8), (byte) len
        });
        out.write(body);
        out.flush();
    }

    private static void testExpectNSurfacesServerMessage() throws Exception {
        String serverMsg = "authentication method 'GSSAPI' not permitted for user; "
                + "account is pinned to AUTH LOCAL";
        try (ServerSocket srv = new ServerSocket(0)) {
            int port = srv.getLocalPort();
            Thread serverThread = new Thread(() -> {
                try (Socket s = srv.accept()) {
                    java.io.OutputStream out = s.getOutputStream();
                    out.write('E');                 // the frame byte expectN() reads first
                    writeErrorBody(out, serverMsg);
                } catch (IOException ignored) {
                }
            });
            serverThread.start();

            try (Socket client = new Socket("127.0.0.1", port)) {
                WireConnection wc = new WireConnection();
                setPrivateStreams(wc, client);
                try {
                    wc.expectN("USER");
                    check(false, "expectN should have thrown on 'E'");
                } catch (IOException e) {
                    check(e.getMessage().contains("AUTH LOCAL"),
                            "message must contain the server's own wording: " + e.getMessage());
                    check(e.getMessage().contains("authentication failed"),
                            "message must say authentication failed: " + e.getMessage());
                    check(e.getMessage().contains("'E'"),
                            "frame letter kept as secondary context: " + e.getMessage());
                    System.out.println("ok testExpectNSurfacesServerMessage: " + e.getMessage());
                }
            }
            serverThread.join();
        }
    }

    private static void testExpectNNonErrorStillReportsFrameLetter() throws Exception {
        try (ServerSocket srv = new ServerSocket(0)) {
            int port = srv.getLocalPort();
            Thread serverThread = new Thread(() -> {
                try (Socket s = srv.accept()) {
                    s.getOutputStream().write('Z');   // some other unexpected frame, no body
                    s.getOutputStream().flush();
                } catch (IOException ignored) {
                }
            });
            serverThread.start();

            try (Socket client = new Socket("127.0.0.1", port)) {
                WireConnection wc = new WireConnection();
                setPrivateStreams(wc, client);
                try {
                    wc.expectN("USER");
                    check(false, "expectN should have thrown on 'Z'");
                } catch (IOException e) {
                    check(e.getMessage().contains("expected 'N'"),
                            "non-error frame must keep the old frame-letter report: " + e.getMessage());
                    System.out.println("ok testExpectNNonErrorStillReportsFrameLetter: " + e.getMessage());
                }
            }
            serverThread.join();
        }
    }

    /** WireConnection.connect() normally sets up in/out as part of the full
     *  handshake; for this narrow test we only need expectN(), and `in`/`out`
     *  are package-private fields (this test lives in the same package), so
     *  wire the streams directly instead of dragging connect() through the
     *  whole handshake. */
    private static void setPrivateStreams(WireConnection wc, Socket sock) throws Exception {
        wc.in = new BufferedInputStream(sock.getInputStream());
        wc.out = new BufferedOutputStream(sock.getOutputStream());
    }
}
