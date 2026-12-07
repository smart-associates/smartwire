package biz.smartassociates.smartwire.jdbc.proto;

/**
 * Offline checks for #216. Upstream JDKs (Temurin) list TLS_RSA_* in
 * jdk.tls.disabledAlgorithms; NPS 7.x offers only static-RSA key exchange,
 * so the TLS handshake fails. This test disables TLS_RSA_* in its own JVM
 * on every JDK (RHEL OpenJDK does not disable it by default). A fake NPS
 * that offers only a TLS_RSA suite must be refused with an error that names
 * the fix, and get no login byte. An error with a different cause must not
 * claim the static-RSA cause. The driver must not change the JVM-wide list.
 */
public class StaticRsa216Test {
    static int checks;
    /** A fake NPS 7.x: the JDK server in this JVM cannot offer the disabled
     *  TLS_RSA suite, so the fake answers the ClientHello with the
     *  handshake_failure alert, as NPS 7.2 does live (measured). */
    static final String[] NPS7 = {ForwardSecrecy134Test.NO_COMMON_SUITE};
    static final String ECDHE = ForwardSecrecy134Test.ECDHE;
    static final String FIX = "-Djava.security.properties=";

    public static void main(String[] args) throws Exception {
        String d = java.security.Security.getProperty("jdk.tls.disabledAlgorithms");
        if (!WireConnection.disablesStaticRsa(d)) {
            java.security.Security.setProperty("jdk.tls.disabledAlgorithms", d + ", TLS_RSA_*");
        }
        String before = java.security.Security.getProperty("jdk.tls.disabledAlgorithms");
        ForwardSecrecy134Test.serverCtx = ForwardSecrecy134Test.serverContext();

        // The detector reads the list entries, not a substring.
        expect("detector: TLS_RSA_* entry", WireConnection.disablesStaticRsa("SSLv3, TLS_RSA_*, NULL"), "");
        expect("detector: no TLS_RSA entry", !WireConnection.disablesStaticRsa("SSLv3, RSA keySize < 1024, NULL"), "");
        expect("detector: null list", !WireConnection.disablesStaticRsa(null), "");

        // NPS 7.x: the server offers only TLS_RSA, which this JVM disables.
        for (int level : new int[]{2, 0}) {
            try (ForwardSecrecy134Test.Fake f = new ForwardSecrecy134Test.Fake('S', "TLSv1.2", NPS7)) {
                String m = ForwardSecrecy134Test.connect(f, false, level);
                expect("RSA-only server, level " + level + ": refused", !m.isEmpty(), m);
                expect("level " + level + ": the error names the JVM setting",
                    m.contains("jdk.tls.disabledAlgorithms") && m.contains("TLS_RSA_*"), m);
                expect("level " + level + ": the error names the fix", m.contains(FIX) && m.contains("NPS 11"), m);
                expect("level " + level + ": the error names NPS 7.x", m.contains("NPS 7.x"), m);
                expect("level " + level + ": no frame after the TLS handshake (no login byte)",
                    f.afterTls.isEmpty(), f.afterTls.toString());
                expect("level " + level + ": the driver closed the socket", f.eof, "");
            }
        }

        // Verified TLS path: the same cause gives the same hint, not the certificate text.
        try (ForwardSecrecy134Test.Fake f = new ForwardSecrecy134Test.Fake('S', "TLSv1.2", NPS7)) {
            String m = connectVerified(f);
            expect("verified path, RSA-only server: the error names the fix", m.contains(FIX), m);
            expect("verified path: no login byte", f.afterTls.isEmpty(), f.afterTls.toString());
        }

        // A different cause: a certificate failure must not claim the static-RSA cause.
        try (ForwardSecrecy134Test.Fake f = new ForwardSecrecy134Test.Fake('S', "TLSv1.2", ECDHE)) {
            String m = connectVerified(f);
            expect("certificate failure: refused", !m.isEmpty(), m);
            expect("certificate failure: no static-RSA claim", !m.contains(FIX) && !m.contains("TLS_RSA_*"), m);
        }

        // requireForwardSecrecy keeps its own message (#134).
        try (ForwardSecrecy134Test.Fake f = new ForwardSecrecy134Test.Fake('S', "TLSv1.2", NPS7)) {
            String m = ForwardSecrecy134Test.connect(f, true, 2);
            expect("option: the forward-secrecy message", m.contains("no forward secrecy"), m);
            expect("option: no static-RSA claim", !m.contains(FIX), m);
        }

        // ECDHE still connects.
        try (ForwardSecrecy134Test.Fake f = new ForwardSecrecy134Test.Fake('S', "TLSv1.2", ECDHE)) {
            String m = ForwardSecrecy134Test.connect(f, false, 2);
            expect("ECDHE server: USER went out over TLS", f.afterTls.contains(Wire.HSV2_USER), m);
        }

        expect("the driver did not change jdk.tls.disabledAlgorithms",
            before.equals(java.security.Security.getProperty("jdk.tls.disabledAlgorithms")), "");
        System.out.println("StaticRsa216Test: " + checks + " checks passed");
        System.exit(0);
    }

    /** sslVerify=ca against the JVM truststore: the fake certificate is not in it. */
    static String connectVerified(ForwardSecrecy134Test.Fake f) throws Exception {
        WireConnection w = new WireConnection();
        w.sslVerify = "ca";
        try {
            w.connect("127.0.0.1", f.port(), "DB", "user", "pw", 2);
            return "";
        } catch (Exception e) {
            return String.valueOf(e.getMessage());
        } finally {
            f.done.await(5, java.util.concurrent.TimeUnit.SECONDS);
            w.close();
        }
    }

    static void expect(String what, boolean ok, String detail) {
        if (!ok) { System.out.println("[FAIL] " + what + ": " + detail); System.exit(1); }
        checks++;
        System.out.println("[ok] " + what);
    }
}
