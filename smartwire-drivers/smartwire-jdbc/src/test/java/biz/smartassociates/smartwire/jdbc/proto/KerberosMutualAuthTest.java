package biz.smartassociates.smartwire.jdbc.proto;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.lang.reflect.Proxy;
import javax.security.auth.Subject;
import org.ietf.jgss.GSSContext;
import org.ietf.jgss.GSSException;

/**
 * Regression tests for #42: Kerberos must fail unless the server proved its
 * identity. Covers a bad AP-REP (sendauth), a GSS context that is incomplete
 * or not mutual at AUTH_OK, and a bare AUTH_OK with no exchange when Kerberos
 * was requested.
 *
 * No KDC or ticket exists offline, so the GSS context is a
 * java.lang.reflect.Proxy over GSSContext, and a loopback fake appliance
 * (FakeNps) sends the bare AUTH_OK. Plain main() test.
 *
 * Run:
 *   java -cp target/classes:target/test-classes biz.smartassociates.smartwire.jdbc.proto.KerberosMutualAuthTest
 */
public class KerberosMutualAuthTest {

    private static int checks = 0;

    private static void check(boolean cond, String msg) {
        checks++;
        if (!cond) throw new AssertionError("FAILED: " + msg);
    }

    public static void main(String[] args) throws Exception {
        testBareAuthOkIsFatalWhenKerberosRequested();
        testGssLoop();
        testSendauthApRep();
        System.out.println("[OK] KerberosMutualAuthTest: " + checks + " checks passed");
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

    // ---- #42 ---------------------------------------------------------------

    private static void testBareAuthOkIsFatalWhenKerberosRequested() throws Exception {
        for (String how : new String[]{"principal", "keytab", "helper"}) {
            try (FakeNps f = new FakeNps(0)) {
                WireConnection wc = new WireConnection();
                if (how.equals("principal")) wc.krb5Principal = "user@REALM";
                else if (how.equals("keytab")) wc.krb5Keytab = "/tmp/none.keytab";
                else wc.winSsoHelper = "true";
                String msg = connectMessage(wc, f);
                check(msg.contains("without a Kerberos exchange"), how + ": bare AUTH_OK must be fatal, got: " + msg);
            }
        }
        try (FakeNps f = new FakeNps(0)) {   // control: Kerberos not requested
            WireConnection wc = new WireConnection();
            String msg = connectMessage(wc, f);
            check(!msg.contains("without a Kerberos exchange"), "control: plain AUTH_OK is not refused: " + msg);
        }
    }

    private static GSSContext ctx(boolean established, boolean mutual, boolean failStep) {
        return (GSSContext) Proxy.newProxyInstance(GSSContext.class.getClassLoader(),
            new Class<?>[]{GSSContext.class}, (p, m, a) -> {
                switch (m.getName()) {
                    case "isEstablished": return established;
                    case "getMutualAuthState": return mutual;
                    case "initSecContext":
                        if (failStep) throw new GSSException(GSSException.DEFECTIVE_TOKEN, -1, "bad AP-REP");
                        return null;
                    default: throw new UnsupportedOperationException(m.getName());
                }
            });
    }

    private static WireConnection wire(byte[] serverBytes) {
        WireConnection wc = new WireConnection();
        wc.in = new ByteArrayInputStream(serverBytes);
        wc.out = new ByteArrayOutputStream();
        return wc;
    }

    private static final byte[] R_OK = {'R', 0, 0, 0, 0};

    private static String gss(boolean established, boolean mutual, byte[] server) {
        WireConnection wc = wire(server);
        try {
            wc.gssLoop(new KerberosAuth.GssApiResult(new byte[]{1}, ctx(established, mutual, false), new Subject()));
            return wc.krbCompleted ? "OK" : "returned-without-completing";
        } catch (IOException e) {
            check(!wc.krbCompleted, "krbCompleted must stay false after a refusal");
            return e.getMessage();
        }
    }

    private static void testGssLoop() {
        check(gss(true, true, R_OK).equals("OK"), "complete + mutual context: AUTH_OK accepted");
        String m = gss(false, true, R_OK);
        check(m.contains("not complete"), "incomplete context: AUTH_OK refused, got: " + m);
        m = gss(true, false, R_OK);
        check(m.contains("not mutually authenticated"), "non-mutual context: AUTH_OK refused, got: " + m);
        // one CONTINUE round (token of 2 bytes) before AUTH_OK
        byte[] withRound = {'R', 0, 0, 0, 8, 0, 0, 0, 2, 9, 9, 'R', 0, 0, 0, 0};
        check(gss(true, true, withRound).equals("OK"), "continue round then AUTH_OK accepted");
        m = gss(true, false, withRound);
        check(m.contains("not mutually authenticated"), "continue round, non-mutual: refused, got: " + m);
    }

    private static void testSendauthApRep() {
        byte[] apRep = {0x6f, 0, 0, 0};
        // AP-REP verification failure is fatal (was a stderr warning).
        WireConnection wc = new WireConnection();
        try {
            wc.finishKrb5(new KerberosAuth.ApReqResult(new byte[]{1}, ctx(true, true, true), new Subject()), apRep);
            check(false, "bad AP-REP must throw");
        } catch (IOException e) {
            check(e.getMessage().contains("verification failed"), "bad AP-REP message: " + e.getMessage());
            check(!wc.krbCompleted, "bad AP-REP must not complete Kerberos");
        }
        // AP-REP accepted but context not mutual: fatal.
        wc = new WireConnection();
        try {
            wc.finishKrb5(new KerberosAuth.ApReqResult(new byte[]{1}, ctx(true, false, false), new Subject()), apRep);
            check(false, "non-mutual context must throw");
        } catch (IOException e) {
            check(e.getMessage().contains("not mutually authenticated"), "non-mutual message: " + e.getMessage());
        }
        // Good path.
        wc = new WireConnection();
        try {
            wc.finishKrb5(new KerberosAuth.ApReqResult(new byte[]{1}, ctx(true, true, false), new Subject()), apRep);
        } catch (IOException e) {
            check(false, "complete mutual context must pass: " + e);
        }
        check(wc.krbCompleted, "good AP-REP completes Kerberos");
    }
}
