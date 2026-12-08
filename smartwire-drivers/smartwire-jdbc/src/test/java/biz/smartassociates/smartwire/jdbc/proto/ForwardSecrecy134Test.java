package biz.smartassociates.smartwire.jdbc.proto;

import java.io.*;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.*;

/**
 * Offline checks for #134 phase 2 (and amendments 1 and 2): after the TLS
 * handshake, a session without forward secrecy logs one WARNING; with
 * requireForwardSecrecy=true it is refused before the USER frame, and the
 * socket is closed (the fake server reads EOF). A cleartext session is
 * refused with the option; "prefer unsecured" then asks for TLS; "only
 * unsecured" is refused before any network I/O. A fake NPS with a real TLS
 * server offers TLS_RSA (as NPS 7.2 does) or ECDHE (as NPS 11.2 does).
 */
public class ForwardSecrecy134Test {
    static int checks;
    static final String RSA = "TLS_RSA_WITH_AES_256_CBC_SHA256";
    static final String ECDHE = "TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384";
    static javax.net.ssl.SSLContext serverCtx;
    /** Fake cipher list value: answer the ClientHello with handshake_failure (#216). */
    static final String NO_COMMON_SUITE = "no-common-suite";
    static final List<String> warnings = Collections.synchronizedList(new ArrayList<>());

    /**
     * Remove entries from jdk.tls.disabledAlgorithms in this test JVM, keep
     * every other entry. Call it before any TLS class loads. Upstream JDKs
     * (Temurin) disable TLS_RSA_*; RHEL OpenJDK replaces the list with the
     * crypto policy, which does not. The fake servers that act as NPS 7.2
     * need TLS_RSA, so the test sets the list itself on every JDK.
     */
    static void allowInThisJvm(String... allow) {
        String d = java.security.Security.getProperty("jdk.tls.disabledAlgorithms");
        if (d == null) return;
        Set<String> drop = new HashSet<>(Arrays.asList(allow));
        StringBuilder keep = new StringBuilder();
        for (String e : d.split(",")) {
            String t = e.trim();
            if (t.isEmpty() || drop.contains(t)) continue;
            if (keep.length() > 0) keep.append(", ");
            keep.append(t);
        }
        java.security.Security.setProperty("jdk.tls.disabledAlgorithms", keep.toString());
    }

    public static void main(String[] args) throws Exception {
        allowInThisJvm("TLS_RSA_*");
        serverCtx = serverContext();
        java.util.logging.Logger log = java.util.logging.Logger.getLogger("biz.smartassociates.smartwire.jdbc");
        log.addHandler(new java.util.logging.Handler() {
            @Override public void publish(java.util.logging.LogRecord r) {
                // #352: the unverified-TLS warning now uses this logger too; this test counts the forward-secrecy ones.
                if (r.getLevel() == java.util.logging.Level.WARNING && !r.getMessage().contains("NOT verifying")) warnings.add(r.getMessage());
            }
            @Override public void flush() { }
            @Override public void close() { }
        });

        // 1. The rule itself.
        expect("rule: TLS 1.3 is forward secret", WireConnection.forwardSecrecyGap("TLSv1.3", "TLS_AES_256_GCM_SHA384") == null, "");
        expect("rule: TLS 1.2 ECDHE is forward secret", WireConnection.forwardSecrecyGap("TLSv1.2", ECDHE) == null, "");
        expect("rule: TLS 1.2 DHE is forward secret", WireConnection.forwardSecrecyGap("TLSv1.2", "TLS_DHE_RSA_WITH_AES_256_GCM_SHA384") == null, "");
        expect("rule: TLS 1.2 RSA key exchange is not", WireConnection.forwardSecrecyGap("TLSv1.2", RSA) != null, "");
        expect("rule: static ECDH is not", WireConnection.forwardSecrecyGap("TLSv1.2", "TLS_ECDH_RSA_WITH_AES_256_GCM_SHA384") != null, "");

        // 2. RSA key exchange, default: connects, one WARNING naming protocol and cipher.
        try (Fake f = new Fake('S', "TLSv1.2", RSA)) {
            warnings.clear();
            String m = connect(f, false, 2);
            expect("RSA, default: not refused", !m.contains("forward secrecy"), m);
            expect("RSA, default: the USER frame went out over TLS", f.afterTls.contains(Wire.HSV2_USER), f.afterTls.toString());
            expect("RSA, default: exactly one WARNING", warnings.size() == 1, warnings.toString());
            expect("RSA, default: the WARNING names TLSv1.2 and the cipher",
                warnings.size() == 1 && warnings.get(0).contains("TLSv1.2 " + RSA) && warnings.get(0).contains("requireForwardSecrecy=true"), warnings.toString());
        }

        // 3. RSA key exchange, requireForwardSecrecy: refused before USER, socket closed.
        try (Fake f = new Fake('S', "TLSv1.2", RSA)) {
            warnings.clear();
            String m = connect(f, true, 2);
            // Review #209: the client offers only forward-secret suites, so an RSA-only server fails the handshake.
            expect("RSA only, option: refused, the server accepts no forward-secret suite",
                m.contains("TLS session has no forward secrecy: the server accepts none of the forward-secret cipher suites")
                    && m.contains("closed before authentication"), m);
            expect("RSA, option: no frame after the TLS handshake (no login byte)", f.afterTls.isEmpty(), f.afterTls.toString());
            expect("RSA, option: the server reads EOF", f.awaitEof(), "");
            expect("RSA, option: no WARNING (the error says it)", warnings.isEmpty(), warnings.toString());
        }

        // 4. ECDHE: no WARNING; the option connects.
        for (boolean opt : new boolean[]{false, true}) {
            try (Fake f = new Fake('S', "TLSv1.2", ECDHE)) {
                warnings.clear();
                String m = connect(f, opt, 2);
                expect("ECDHE, option " + opt + ": not refused", !m.contains("forward secrecy") && !m.contains("needs a TLS"), m);
                expect("ECDHE, option " + opt + ": USER went out over TLS", f.afterTls.contains(Wire.HSV2_USER), f.afterTls.toString());
                expect("ECDHE, option " + opt + ": no WARNING", warnings.isEmpty(), warnings.toString());
            }
        }

        // 5. TLS 1.3: no WARNING.
        try (Fake f = new Fake('S', "TLSv1.3", "TLS_AES_256_GCM_SHA384")) {
            warnings.clear();
            String m = connect(f, true, 2);
            expect("TLS 1.3, option: not refused", !m.contains("forward secrecy"), m);
            expect("TLS 1.3, option: USER went out over TLS", f.afterTls.contains(Wire.HSV2_USER), f.afterTls.toString());
            expect("TLS 1.3: no WARNING", warnings.isEmpty(), warnings.toString());
        }

        // 5b. Review #209 L9: a server that prefers TLS_RSA but also supports ECDHE.
        String[] both = {RSA, ECDHE};
        try (Fake f = new Fake('S', "TLSv1.2", both)) {
            warnings.clear();
            connect(f, false, 2);
            expect("prefers RSA, default: RSA is negotiated (with the WARNING)", RSA.equals(f.negotiated) && warnings.size() == 1,
                f.negotiated + " " + warnings);
        }
        try (Fake f = new Fake('S', "TLSv1.2", both)) {
            warnings.clear();
            String m = connect(f, true, 2);
            expect("prefers RSA, option: the client offers only forward-secret suites, so ECDHE is negotiated",
                ECDHE.equals(f.negotiated), f.negotiated + " " + m);
            expect("prefers RSA, option: connects (USER over TLS)", f.afterTls.contains(Wire.HSV2_USER), m);
            expect("prefers RSA, option: no WARNING", warnings.isEmpty(), warnings.toString());
        }

        // 6. Amendment 1: a server that declines TLS ('N').
        try (Fake f = new Fake('N', null, (String) null)) {
            String m = connect(f, true, 2);
            expect("declines TLS, option: refused", m.contains(WireConnection.FS_NEEDS_TLS), m);
            expect("declines TLS, option: no USER frame (no login byte)", !f.opcodes.contains(Wire.HSV2_USER), f.opcodes.toString());
            expect("declines TLS, option: the server reads EOF", f.awaitEof(), "");
        }
        try (Fake f = new Fake('N', null, (String) null)) {
            String m = connect(f, false, 0);
            expect("declines TLS, no option: unchanged, the handshake reaches USER in cleartext",
                f.awaitOpcode(Wire.HSV2_USER) && !m.contains("needs a TLS"), m + " " + f.opcodes);
        }

        // 7. Amendment 2: "prefer unsecured" (0) asks for TLS with the option.
        try (Fake f = new Fake('S', "TLSv1.2", ECDHE)) {
            String m = connect(f, true, 0);
            expect("level 0, option: the driver asks for level 2", f.level == Wire.SEC_PREFER_SECURED, String.valueOf(f.level));
            expect("level 0, option: connects over TLS", f.afterTls.contains(Wire.HSV2_USER), m);
        }
        try (Fake f = new Fake('S', "TLSv1.2", ECDHE)) {
            connect(f, false, 0);
            expect("level 0, no option: the level stays 0", f.level == Wire.SEC_PREFER_UNSECURED, String.valueOf(f.level));
        }
        try (Fake f = new Fake('N', null, (String) null)) {
            String m = connect(f, true, 0);
            expect("level 0, option, server declines: refused", m.contains(WireConnection.FS_NEEDS_TLS), m);
            expect("level 0, option, server declines: the server reads EOF", f.awaitEof(), "");
        }
        // "only unsecured" (1): refused before any network I/O.
        try (Fake f = new Fake('N', null, (String) null)) {
            String m = connect(f, true, 1);
            expect("level 1, option: refused", m.contains("securityLevel=1 (only unsecured) never asks for TLS"), m);
            Thread.sleep(200);
            expect("level 1, option: no connection was opened", !f.accepted, "");
        }
        System.out.println("ForwardSecrecy134Test: " + checks + " checks passed");
        System.exit(0);
    }

    /** Connect with the given option and level; "" when connect() returned. */
    static String connect(Fake f, boolean option, int level) throws Exception {
        WireConnection w = new WireConnection();
        w.requireForwardSecrecy = option;
        try {
            w.connect("127.0.0.1", f.port(), "DB", "user", "pw", level);
            return "";
        } catch (Exception e) {
            return String.valueOf(e.getMessage());
        } finally {
            f.done.await(5, java.util.concurrent.TimeUnit.SECONDS);
            w.close();
        }
    }

    /** A self-signed RSA key from keytool (it ships with every JDK). */
    static javax.net.ssl.SSLContext serverContext() throws Exception {
        Path dir = Files.createTempDirectory("fs134");
        Path ks = dir.resolve("k.p12");
        Process p = new ProcessBuilder(Path.of(System.getProperty("java.home"), "bin", "keytool").toString(),
            "-genkeypair", "-alias", "fake", "-keyalg", "RSA", "-keysize", "2048", "-dname", "CN=fake-nps",
            "-validity", "2", "-storetype", "PKCS12", "-keystore", ks.toString(), "-storepass", "fake-store", "-keypass", "fake-store")
            .redirectErrorStream(true).start();
        String out = new String(p.getInputStream().readAllBytes());
        if (p.waitFor() != 0) throw new IllegalStateException("keytool failed: " + out);
        java.security.KeyStore k = java.security.KeyStore.getInstance("PKCS12");
        try (InputStream in = Files.newInputStream(ks)) { k.load(in, "fake-store".toCharArray()); }
        javax.net.ssl.KeyManagerFactory kmf = javax.net.ssl.KeyManagerFactory.getInstance(javax.net.ssl.KeyManagerFactory.getDefaultAlgorithm());
        kmf.init(k, "fake-store".toCharArray());
        javax.net.ssl.SSLContext ctx = javax.net.ssl.SSLContext.getInstance("TLS");
        ctx.init(kmf.getKeyManagers(), null, null);
        Files.delete(ks);
        Files.delete(dir);
        return ctx;
    }

    static void expect(String what, boolean ok, String detail) {
        if (!ok) fail(what + ": " + detail);
        checks++;
        System.out.println("[ok] " + what);
    }
    static void fail(String what) { System.out.println("[FAIL] " + what); System.exit(1); }

    /** A fake NPS handshake: 'N' to each frame, 'S' or 'N' to SSL_NEGOTIATE,
     *  a real TLS server after SSL_CONNECT, AUTH_OK after CLIENT_DONE, then close. */
    static final class Fake implements AutoCloseable {
        final ServerSocket srv = new ServerSocket(0, 5, java.net.InetAddress.getLoopbackAddress());
        final List<Integer> opcodes = Collections.synchronizedList(new ArrayList<>());
        final List<Integer> afterTls = Collections.synchronizedList(new ArrayList<>());
        final java.util.concurrent.CountDownLatch done = new java.util.concurrent.CountDownLatch(1);
        volatile boolean accepted, eof;
        volatile int level = -1;

        volatile String negotiated;

        Fake(char answer, String protocol, String cipher) throws IOException {
            this(answer, protocol, cipher == null ? null : new String[]{cipher});
        }

        /** Several suites, in the server's order of preference. */
        Fake(char answer, String protocol, String[] ciphers) throws IOException {
            Thread t = new Thread(() -> {
                try (Socket s = srv.accept()) {
                    accepted = true;
                    s.setSoTimeout(5000);
                    DataInputStream in = new DataInputStream(s.getInputStream());
                    OutputStream out = s.getOutputStream();
                    boolean tls = false;
                    while (true) {
                        int len;
                        try { len = in.readInt(); } catch (EOFException e) { eof = true; return; }
                        catch (IOException e) { eof = !(e instanceof java.net.SocketTimeoutException); return; }
                        byte[] body = in.readNBytes(len - 4);
                        int op = ((body[0] & 0xFF) << 8) | (body[1] & 0xFF);
                        opcodes.add(op);
                        if (tls) afterTls.add(op);
                        if (op == Wire.HSV2_SSL_NEGOTIATE) {
                            level = ((body[2] & 0xFF) << 24) | ((body[3] & 0xFF) << 16) | ((body[4] & 0xFF) << 8) | (body[5] & 0xFF);
                            out.write(answer); out.flush();
                        } else if (op == Wire.HSV2_SSL_CONNECT && ciphers != null && NO_COMMON_SUITE.equals(ciphers[0])) {
                            // #216: as NPS 7.x when the client offers no static-RSA
                            // suite: read the ClientHello record, answer with the
                            // fatal handshake_failure alert (40), and stop.
                            byte[] hdr = in.readNBytes(5);
                            in.readNBytes(((hdr[3] & 0xFF) << 8) | (hdr[4] & 0xFF));
                            out.write(new byte[]{21, 3, 3, 0, 2, 2, 40});
                            out.flush();
                            tls = true;
                        } else if (op == Wire.HSV2_SSL_CONNECT) {
                            javax.net.ssl.SSLSocket ssl = (javax.net.ssl.SSLSocket) serverCtx.getSocketFactory()
                                .createSocket(s, null, s.getPort(), false);
                            ssl.setUseClientMode(false);
                            ssl.setEnabledProtocols(new String[]{protocol});
                            ssl.setEnabledCipherSuites(ciphers);
                            javax.net.ssl.SSLParameters sp = ssl.getSSLParameters();
                            sp.setUseCipherSuitesOrder(true);   // the server's preference wins
                            ssl.setSSLParameters(sp);
                            ssl.startHandshake();
                            negotiated = ssl.getSession().getCipherSuite();
                            in = new DataInputStream(ssl.getInputStream());
                            out = ssl.getOutputStream();
                            tls = true;
                        } else if (op == 1000) {
                            out.write('R'); out.write(new byte[]{0, 0, 0, 0}); out.flush();
                            return;   // close: the client then fails with EOF, never hangs
                        } else { out.write('N'); out.flush(); }
                    }
                } catch (IOException e) {
                    eof = true;   // the client closed (an SSL read sees the close as an exception)
                } finally {
                    done.countDown();
                }
            });
            t.setDaemon(true);
            t.start();
        }

        int port() { return srv.getLocalPort(); }

        boolean awaitEof() throws InterruptedException {
            done.await(5, java.util.concurrent.TimeUnit.SECONDS);
            return eof;
        }

        boolean awaitOpcode(int op) throws InterruptedException {
            done.await(5, java.util.concurrent.TimeUnit.SECONDS);
            return opcodes.contains(op);
        }

        @Override public void close() throws IOException { srv.close(); }
    }
}
