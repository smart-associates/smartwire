package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.Optional;
import java.util.Properties;

/**
 * Live proof for #463 (SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD, _DB default
 * SWTEST, and SMARTWIRE_TEST_CERTS: one PEM path per host, comma-separated,
 * in the same order). Per appliance with NO securityLevel in the URL:
 * sslVerify=ca with its own certificate connects over TLS; with the other
 * appliance's certificate the check refuses; a missing file is named; an empty
 * sslRootCert connects as "not set". Exit 0 passed, 1 failed, 2 env missing.
 */
public class Tls463E2E {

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
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD"), certs = System.getenv("SMARTWIRE_TEST_CERTS");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null || certs == null) {
            System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD and SMARTWIRE_TEST_CERTS"); System.exit(2);
        }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        String[] hs = hosts.split(","), cs = certs.split(",");
        for (int i = 0; i < hs.length; i++) {
            String label = "appliance " + (i + 1), base = "jdbc:smartwire://" + hs[i] + ":5480/" + db + "?user=" + user;
            try (Connection c = DriverManager.getConnection(base + "&sslVerify=ca&sslRootCert=" + cs[i], p);
                 Statement s = c.createStatement(); ResultSet r = s.executeQuery("SELECT 1")) {
                check(label + ": sslVerify=ca with its certificate and no securityLevel connects", r.next());
            } catch (SQLException e) { check(label + ": own certificate (SQLSTATE " + e.getSQLState() + ")", false); }
            if (cs.length > 1) {
                try (Connection c = DriverManager.getConnection(base + "&sslVerify=ca&sslRootCert=" + cs[(i + 1) % cs.length], p)) {
                    check(label + ": a wrong certificate is refused", false);
                } catch (SQLException e) { check(label + ": a wrong certificate is refused by the check", e.getMessage().contains("verification failed")); }
            }
            try (Connection c = DriverManager.getConnection(base + "&sslRootCert=" + MISSING, p)) {
                check(label + ": a missing file is refused", false);
            } catch (SQLException e) { check(label + ": a missing file is named", e.getMessage().contains("does not exist or is not readable")); }
            try (Connection c = DriverManager.getConnection(base + "&sslRootCert=", p);
                 Statement s = c.createStatement(); ResultSet r = s.executeQuery("SELECT 1")) {
                check(label + ": an empty sslRootCert is not set and connects", r.next());
            } catch (SQLException e) { check(label + ": empty sslRootCert (SQLSTATE " + e.getSQLState() + ")", false); }
        }
        System.out.println(failed == 0 ? "PASS Tls463E2E: " + passed + " checks" : "FAIL Tls463E2E: " + failed + " failed");
        System.exit(failed == 0 ? 0 : 1);
    }

    static void check(String what, boolean ok) {
        if (ok) { passed++; System.out.println("ok   " + what); } else { failed++; System.out.println("FAIL " + what); }
    }
}
