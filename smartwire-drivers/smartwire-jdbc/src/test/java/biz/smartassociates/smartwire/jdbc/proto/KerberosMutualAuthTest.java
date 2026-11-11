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
        testPasswordCodeRefusedWhenKerberosRequested();
        testGssLoop();
        testSendauthApRep();
        testSspiMutual();
        testKerberosProperty();
        authTraceShape107();
        nullPassword119();
        // #107: announce ODBC, so a Kerberos user gets sendauth (code 2),
        // whose AP-REP proves the server; type 3 gets GSS without one.
        check(WireConnection.ANNOUNCED_CLIENT_TYPE == 2, "#107 the driver announces client type 2 (ODBC)");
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
        for (String how : new String[]{"principal", "keytab", "helper", "kerberos"}) {
            try (FakeNps f = new FakeNps(0)) {
                WireConnection wc = new WireConnection();
                if (how.equals("principal")) wc.krb5Principal = "user@REALM";
                else if (how.equals("keytab")) wc.krb5Keytab = "/tmp/none.keytab";
                else if (how.equals("helper")) wc.winSsoHelper = "true";
                else wc.kerberos = true;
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

    // ---- #57 ---------------------------------------------------------------

    /** With Kerberos requested, codes 3, 5 and 6 are refused and nothing
     *  (no password, no salted hash) is written after the auth code. */
    private static void testPasswordCodeRefusedWhenKerberosRequested() throws Exception {
        for (int code : new int[]{3, 5, 6}) {
            for (String how : new String[]{"principal", "keytab", "helper", "kerberos"}) {
                try (FakeNps f = new FakeNps(code, true)) {
                    WireConnection wc = new WireConnection();
                    if (how.equals("principal")) wc.krb5Principal = "user@REALM";
                    else if (how.equals("keytab")) wc.krb5Keytab = "/tmp/none.keytab";
                    else if (how.equals("helper")) wc.winSsoHelper = "true";
                    else wc.kerberos = true;
                    String msg = connectMessage(wc, f);
                    byte[] sent = f.captured();
                    check(msg.contains("refusing to send the password"), "#57 code " + code + " " + how + ": refused, got: " + msg);
                    check(sent.length == 0, "#57 code " + code + " " + how + ": client sent " + sent.length + " bytes after the auth code");
                }
            }
        }
        try (FakeNps f = new FakeNps(3, true)) {   // control: no Kerberos, the password is sent
            WireConnection wc = new WireConnection();
            String msg = connectMessage(wc, f);
            String sent = new String(f.captured(), java.nio.charset.StandardCharsets.US_ASCII);
            check(sent.contains("pw"), "#57 control: password sent without Kerberos, got " + sent.length() + " bytes, msg: " + msg);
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
        return gss(established, mutual, server, false);
    }

    private static String gss(boolean established, boolean mutual, byte[] server, boolean kerberosRequired) {
        WireConnection wc = wire(server);
        wc.kerberos = kerberosRequired;
        try {
            wc.gssLoop(new KerberosAuth.GssApiResult(new byte[]{1}, ctx(established, mutual, false), new Subject()));
            return wc.krbCompleted ? "OK" : "returned-without-completing";
        } catch (IOException e) {
            check(!wc.krbCompleted, "krbCompleted must stay false after a refusal");
            return e.getMessage();
        }
    }

    private static void testGssLoop() {
        // No AP-REP from the server (NPS 11.2 behaviour): the server cannot
        // be verified. Default: warn and continue. kerberos=true: refuse.
        check(gss(false, true, R_OK).equals("OK"), "AUTH_OK without AP-REP, default: warn and continue");
        String m = gss(false, true, R_OK, true);
        check(m.contains("without an AP-REP"), "AUTH_OK without AP-REP, kerberos=true: refused, got: " + m);
        // The server sent its AP-REP (NPS 7.2): it must verify and be mutual.
        byte[] withRound = {'R', 0, 0, 0, 8, 0, 0, 0, 2, 9, 9, 'R', 0, 0, 0, 0};
        check(gss(true, true, withRound).equals("OK"), "continue round then AUTH_OK accepted");
        m = gss(true, false, withRound);
        check(m.contains("not mutually authenticated"), "continue round, non-mutual: refused, got: " + m);
        m = gss(false, true, withRound);
        check(m.contains("not complete"), "continue round, incomplete context: refused, got: " + m);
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

    // ---- SSPI helper: DONE MUTUAL / DONE NOMUTUAL ----------------------------

    /** A fake helper: a shell script that prints one line and exits. */
    private static SspiHelperClient fakeHelper(String line) throws Exception {
        java.nio.file.Path dir = java.nio.file.Files.createTempDirectory("sw42");
        java.nio.file.Path sh = dir.resolve("helper.sh");
        java.nio.file.Files.writeString(sh, "#!/bin/sh\necho '" + line + "'\n");
        sh.toFile().setExecutable(true);
        try {
            return SspiHelperClient.start(sh, "netezza/host");
        } finally {
            sh.toFile().delete();
            dir.toFile().delete();
        }
    }

    private static String sspiVerdict(String line) throws Exception {
        SspiHelperClient h = fakeHelper(line);
        try {
            KerberosAuth.requireMutual(new KerberosAuth.GssApiResult(new byte[]{1}, h));
            KerberosAuth.requireMutual(new KerberosAuth.ApReqResult(new byte[]{1}, h));
            return "OK";
        } catch (IOException e) {
            return e.getMessage();
        } finally {
            h.close();
        }
    }

    private static void testSspiMutual() throws Exception {
        if (System.getProperty("os.name", "").toLowerCase().contains("windows")) return; // sh scripts
        check(sspiVerdict("DONE MUTUAL dG9r").equals("OK"), "DONE MUTUAL <tok> accepted");
        check(sspiVerdict("DONE MUTUAL").equals("OK"), "DONE MUTUAL (no token) accepted");
        String m = sspiVerdict("DONE NOMUTUAL dG9r");
        check(m.contains("did not report mutual"), "DONE NOMUTUAL refused, got: " + m);
        m = sspiVerdict("DONE NOMUTUAL");
        check(m.contains("did not report mutual"), "DONE NOMUTUAL (no token) refused, got: " + m);
        m = sspiVerdict("DONE dG9r");
        check(m.contains("did not report mutual"), "legacy DONE without marker is not trusted, got: " + m);
        m = sspiVerdict("TOKEN dG9r");
        check(m.contains("not complete"), "TOKEN (not complete) refused, got: " + m);
        // the token is still decoded after the marker
        SspiHelperClient h = fakeHelper("DONE MUTUAL dG9r");
        check(new String(h.currentToken()).equals("tok"), "token after the MUTUAL marker decodes");
        h.close();
    }

    private static void testKerberosProperty() throws Exception {
        java.util.Properties none = new java.util.Properties();
        check(!biz.smartassociates.smartwire.jdbc.SmartWireDriver
            .parse("jdbc:smartwire://h:5480/DB", none).kerberos, "kerberos defaults to false");
        check(biz.smartassociates.smartwire.jdbc.SmartWireDriver
            .parse("jdbc:smartwire://h:5480/DB?kerberos=true", none).kerberos, "kerberos=true parsed");
        check(!biz.smartassociates.smartwire.jdbc.SmartWireDriver
            .parse("jdbc:smartwire://h:5480/DB?kerberos=false", none).kerberos, "kerberos=false parsed");
        boolean threw = false;
        try { biz.smartassociates.smartwire.jdbc.SmartWireDriver.parse("jdbc:smartwire://h:5480/DB?kerberos=maybe", none); }
        catch (IllegalArgumentException e) { threw = true; }
        check(threw, "kerberos=maybe is refused");
    }

    /** #107: the opt-in trace describes the framing only. */
    static void authTraceShape107() {
        byte[] t = {0x60, 0x10, 0x06, 0x09, 0x2a, (byte)0x86, 0x48, (byte)0x86, (byte)0xf7, 0x12, 0x01, 0x02, 0x02,
                    0x01, 0x00, 0x6e, 0x30, (byte)0xa2, 0x07, 0x03, 0x05, 0x00, 0x20, 0x00, 0x00, 0x00};
        String d = WireConnection.tokenShape(t);
        check(d.contains("outer tag 0x60") && d.contains("mech OID 2a864886f712010202") && d.contains("token id 0100")
              && d.contains("inner tag 0x6e") && d.contains("ap-options 20000000"), "#107 token shape: " + d);
        check(WireConnection.tokenShape(new byte[0]).equals("empty"), "#107 empty token");
        check(WireConnection.tokenShape(new byte[]{0x6e}).contains("outer tag 0x6e"), "#107 bare one-byte token does not throw");
    }

    /** #119: a password auth code with no password is a clear error, and
     *  nothing is sent after the server's request. */
    static void nullPassword119() throws Exception {
        for (int code : new int[]{3, 5, 6}) {
            try (FakeNps f = new FakeNps(code, true)) {
                WireConnection wc = new WireConnection();
                String msg;
                try { wc.connect("127.0.0.1", f.port(), "DB", "alice", null, 0); msg = ""; }
                catch (Exception e) { msg = String.valueOf(e.getMessage()); }
                finally { if (wc.sock != null) try { wc.sock.close(); } catch (IOException ignored) { } }
                check(msg.contains("requires a password for user alice") && msg.contains("auth code " + code),
                    "#119 code " + code + " with no password gives a clear error: " + msg);
                check(f.captured().length == 0, "#119 code " + code + ": nothing is sent after the request");
            }
        }
    }
}
