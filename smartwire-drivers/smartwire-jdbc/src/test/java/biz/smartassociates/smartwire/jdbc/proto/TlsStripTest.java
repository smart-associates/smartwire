package biz.smartassociates.smartwire.jdbc.proto;

import java.io.IOException;
import java.util.List;

/**
 * Regression test for #39: a cleartext 'N' reply to SSL_NEGOTIATE must be
 * fatal when the caller asked for certificate verification (sslVerify=ca/full
 * or sslRootCert), as it already was for securityLevel 3. The check that
 * nothing follows the refused TLS (no USER frame, so no password frame) is
 * the point: an on-path attacker must not strip TLS from a pinned setup.
 *
 * A loopback fake appliance (FakeNps) answers 'N'. Plain main() test.
 *
 * Run:
 *   java -cp target/classes:target/test-classes biz.smartassociates.smartwire.jdbc.proto.TlsStripTest
 */
public class TlsStripTest {

    private static int checks = 0;

    private static void check(boolean cond, String msg) {
        checks++;
        if (!cond) throw new AssertionError("FAILED: " + msg);
    }

    public static void main(String[] args) throws Exception {
        testNStripIsFatalWhenVerifyRequested();
        System.out.println("[OK] TlsStripTest: " + checks + " checks passed");
    }

    /** Connect and return the failure message ("" if connect() returned). */
    private static String connectMessage(WireConnection wc, FakeNps f) throws Exception {
        try {
            wc.connect("127.0.0.1", f.port(), "DB", "user", "pw", 0);
            return "";
        } catch (Exception e) {
            return String.valueOf(e.getMessage());
        } finally {
            if (wc.sock != null) try { wc.sock.close(); } catch (IOException ignored) { }
        }
    }

    // ---- #39 ---------------------------------------------------------------

    private static void testNStripIsFatalWhenVerifyRequested() throws Exception {
        for (String mode : new String[]{"ca", "full", "root"}) {
            try (FakeNps f = new FakeNps(3)) {
                WireConnection wc = new WireConnection();
                // #463: the driver now checks the file before the dial, so it must exist.
                if (mode.equals("root")) {
                    java.nio.file.Path pin = java.nio.file.Files.createTempFile("pin", ".pem");
                    pin.toFile().deleteOnExit();
                    wc.sslRootCert = pin.toString();
                }
                else wc.sslVerify = mode;
                String msg = connectMessage(wc, f);
                check(msg.contains("TLS is required"), mode + ": 'N' must be fatal, got: " + msg);
                List<Integer> ops = f.seen();
                check(!ops.contains(3) && !ops.contains(1000),
                    mode + ": no USER or CLIENT_DONE frame may follow the refused TLS, saw " + ops);
            }
        }
        // securityLevel 3 stays fatal (existing behaviour).
        try (FakeNps f = new FakeNps(3)) {
            WireConnection wc = new WireConnection();
            String msg;
            try { wc.connect("127.0.0.1", f.port(), "DB", "user", "pw", 3); msg = ""; }
            catch (Exception e) { msg = String.valueOf(e.getMessage()); }
            finally { if (wc.sock != null) wc.sock.close(); }
            check(msg.contains("TLS is required"), "securityLevel=3: 'N' must be fatal, got: " + msg);
        }
        // Control: no verification asked, 'N' is accepted and the handshake goes on.
        try (FakeNps f = new FakeNps(3)) {
            WireConnection wc = new WireConnection();
            String msg = connectMessage(wc, f);
            check(!msg.contains("TLS is required"), "control: 'N' without verify must not be refused for TLS: " + msg);
            check(f.seen().contains(3), "control: the handshake must reach the USER frame");
        }
    }
}
