package biz.smartassociates.smartwire.jdbc.proto;

import biz.smartassociates.smartwire.jdbc.proto.ForwardSecrecy134Test.Fake;

/**
 * Offline checks for #463: a certificate check (sslVerify=ca or sslRootCert)
 * with securityLevel 0 asks the server for TLS (level 2); with level 1 it is
 * refused before any network I/O; a missing sslRootCert file is named before
 * the dial; an empty sslRootCert is "not set". Live proof: Tls463E2E.
 */
public class Tls463Test {

    // #889: the missing path is inside a fresh temporary directory, so no other
    // process on a shared host can have created it.
    private static final String MISSING = missingPath("sw463", "sw463.pem");

    private static String missingPath(String tag, String name) {
        try {
            java.io.File d = java.nio.file.Files.createTempDirectory(tag).toFile();
            d.deleteOnExit();
            return new java.io.File(d, name).getPath();
        } catch (java.io.IOException e) {
            throw new java.io.UncheckedIOException(e);
        }
    }
    static int checks;

    public static void main(String[] args) throws Exception {
        java.nio.file.Path pem = java.nio.file.Files.createTempFile("sw463", ".pem");
        try {
            try (Fake f = new Fake('N', null, (String) null)) {
                String m = connect(f, "ca", pem.toString(), 0);
                expect("level 0 with sslVerify=ca: the driver asks for level 2 (got " + f.level + ")", f.level == Wire.SEC_PREFER_SECURED);
                expect("level 0 with sslVerify=ca, server declines: refused (" + m + ")", m.contains("refused TLS"));
            }
            try (Fake f = new Fake('N', null, (String) null)) {
                String m = connect(f, "ca", pem.toString(), 1);
                expect("level 1 with sslVerify=ca: refused (" + m + ")", m.contains("securityLevel=1"));
                expect("level 1 with sslVerify=ca: no connection was opened", !f.accepted);
            }
            try (Fake f = new Fake('N', null, (String) null)) {
                String m = connect(f, "ca", MISSING, 3);
                expect("a missing PEM is named (" + m + ")", m.contains("does not exist or is not readable"));
                expect("a missing PEM: no connection was opened", !f.accepted);
            }
            try (Fake f = new Fake('N', null, (String) null)) {
                connect(f, "none", "", 0);
                expect("an empty sslRootCert is not set: the level stays 0 (got " + f.level + ")", f.level == Wire.SEC_PREFER_UNSECURED);
            }
        } finally {
            java.nio.file.Files.deleteIfExists(pem);
        }
        System.out.println("PASS Tls463Test: " + checks + " checks");
        System.exit(0);
    }

    static String connect(Fake f, String verify, String root, int level) throws Exception {
        WireConnection w = new WireConnection();
        w.sslVerify = verify;
        w.sslRootCert = root;
        try {
            w.connect("127.0.0.1", f.port(), "DB", "user", "pw", level);
            return "";
        } catch (Exception e) {
            return String.valueOf(e.getMessage());
        } finally {
            f.done.await(2, java.util.concurrent.TimeUnit.SECONDS);
            w.close();
        }
    }

    static void expect(String what, boolean ok) {
        if (!ok) { System.out.println("[FAIL] " + what); System.exit(1); }
        checks++;
        System.out.println("[ok] " + what);
    }
}
