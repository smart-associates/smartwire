package biz.smartassociates.smartwire.jdbc.proto;

/**
 * Offline checks for #179 (owner decision 2026-12-07: keep the TLS 1.2
 * floor). A customer's java.security can re-enable TLS 1.0 and 1.1; this
 * test does that (jdk.tls.disabledAlgorithms without TLSv1 and TLSv1.1),
 * so a fake NPS that offers only TLS 1.0 would be accepted by the JDK
 * defaults. The driver must refuse it with an error that names the fix,
 * and send no login byte. TLS 1.2 still connects.
 */
public class TlsFloor179Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        String d = java.security.Security.getProperty("jdk.tls.disabledAlgorithms");
        java.security.Security.setProperty("jdk.tls.disabledAlgorithms",
            d.replaceAll("\\bTLSv1\\.1\\s*,\\s*", "").replaceAll("\\bTLSv1\\s*,\\s*", ""));
        ForwardSecrecy134Test.serverCtx = ForwardSecrecy134Test.serverContext();
        String cbc = "TLS_ECDHE_RSA_WITH_AES_128_CBC_SHA";

        for (String old : new String[]{"TLSv1", "TLSv1.1"}) {
            try (ForwardSecrecy134Test.Fake f = new ForwardSecrecy134Test.Fake('S', old, cbc)) {
                String m = ForwardSecrecy134Test.connect(f, false, 2);
                expect(old + ": refused", m.contains("refuses TLS 1.0 and 1.1"), m);
                expect(old + ": the error names the fix",
                    m.contains("set enable_tls_v12 = true in postgresql.conf (NPS 7.x) and restart"), m);
                expect(old + ": no frame after the TLS handshake (no login byte)", f.afterTls.isEmpty(), f.afterTls.toString());
            }
        }
        try (ForwardSecrecy134Test.Fake f = new ForwardSecrecy134Test.Fake('S', "TLSv1.2", cbc)) {
            String m = ForwardSecrecy134Test.connect(f, false, 2);
            expect("TLSv1.2: connects (USER over TLS)", f.afterTls.contains(Wire.HSV2_USER), m);
        }
        System.out.println("TlsFloor179Test: " + checks + " checks passed");
        System.exit(0);
    }

    static void expect(String what, boolean ok, String detail) {
        if (!ok) { System.out.println("[FAIL] " + what + ": " + detail); System.exit(1); }
        checks++;
        System.out.println("[ok] " + what);
    }
}
