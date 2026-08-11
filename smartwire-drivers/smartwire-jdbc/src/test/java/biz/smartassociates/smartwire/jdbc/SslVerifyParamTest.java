package biz.smartassociates.smartwire.jdbc;

/**
 * Offline checks for the sslVerify parameter (GH #3).
 *
 * These exist because the live proof needs an appliance, but the two rules that
 * are easiest to break by accident are pure parsing:
 *   - sslRootCert must imply "ca" and NOT "full" (stock appliance certificates
 *     use CN=dashDB with no subjectAltName, so "full" can never pass against
 *     one -- implying it would make every pinned connection fail);
 *   - an unknown value must be refused loudly rather than silently downgrading
 *     to no verification, which is the dangerous direction to fail in.
 */
public class SslVerifyParamTest {

    public static void main(String[] args) throws Exception {
        int checks = 0;

        checks += expect("sslVerify=none by default", parse(""), "none", null);
        checks += expect("sslRootCert implies ca (never full)",
            parse("sslRootCert=/tmp/x.pem"), "ca", "/tmp/x.pem");
        checks += expect("explicit full is honoured with a pinned cert",
            parse("sslVerify=full&sslRootCert=/tmp/x.pem"), "full", "/tmp/x.pem");
        checks += expect("verify-ca alias", parse("sslVerify=verify-ca"), "ca", null);
        checks += expect("verify-full alias", parse("sslVerify=verify-full"), "full", null);
        checks += expect("true means full", parse("sslVerify=true"), "full", null);
        checks += expect("false means none", parse("sslVerify=false"), "none", null);

        // Order must not matter: sslRootCert after an explicit mode must not
        // downgrade it, and before it must not override the explicit value.
        checks += expect("explicit full then cert stays full",
            parse("sslVerify=full&sslRootCert=/tmp/x.pem"), "full", "/tmp/x.pem");
        checks += expect("cert then explicit full stays full",
            parse("sslRootCert=/tmp/x.pem&sslVerify=full"), "full", "/tmp/x.pem");

        boolean threw = false;
        try {
            parse("sslVerify=sortof");
        } catch (IllegalArgumentException e) {
            threw = e.getMessage().contains("none, ca or full");
        }
        if (!threw) {
            throw new AssertionError("an unknown sslVerify value must be refused "
                + "with a message naming the valid modes, not silently ignored");
        }
        checks++;

        System.out.println("[OK] SslVerifyParamTest: " + checks + " checks passed");
    }

    private static SmartWireDriver.Params parse(String query) throws Exception {
        String url = "jdbc:smartwire://host:5480/DB" + (query.isEmpty() ? "" : "?" + query);
        return SmartWireDriver.parse(url, new java.util.Properties());
    }

    private static int expect(String label, SmartWireDriver.Params p,
                              String mode, String cert) {
        if (!mode.equals(p.sslVerify)) {
            throw new AssertionError(label + ": expected sslVerify=" + mode
                + " got " + p.sslVerify);
        }
        if (cert == null ? p.sslRootCert != null : !cert.equals(p.sslRootCert)) {
            throw new AssertionError(label + ": expected sslRootCert=" + cert
                + " got " + p.sslRootCert);
        }
        System.out.println("ok " + label);
        return 1;
    }
}
