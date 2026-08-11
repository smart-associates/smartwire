import java.sql.*;
import java.io.PrintStream;
import java.io.File;

/**
 * Live proof that sslVerify actually VERIFIES (GH #3).
 *
 * TlsTest only ever proved that securityLevel 2/3 connects, with verification
 * off. That says nothing about whether sslVerify does anything: an option that
 * is silently ignored also connects. So every case here is paired with its
 * negative, and a case that should be refused is FAILED if it connects.
 *
 * Needs the appliance certificate on disk, because that is the whole point of
 * sslVerify=ca: pinning a certificate the JVM truststore will never contain.
 * Point SMARTWIRE_TEST_CERT_DIR at a directory holding one PEM per appliance,
 * named "&lt;host&gt;.pem". Obtain them with the C driver's
 * smartwire_tls_peer_cert_pem(), or copy
 * &lt;data-dir&gt;/security/server-cert.pem off the appliance.
 *
 *   SMARTWIRE_TEST_HOSTS="hostA,hostB" \
 *   SMARTWIRE_TEST_CERT_DIR=/path/to/certs java TlsVerifyTest
 */
public class TlsVerifyTest {
  static int failures = 0;
  static PrintStream o;

  static String url(String h, String extra) {
    return "jdbc:smartwire://" + h + ":5480/DEVELOPMENT"
         + "?user=admin&password=password&securityLevel=2" + extra;
  }

  /** Assert a connection succeeds and really talks to the appliance. */
  static void mustConnect(String h, String label, String extra) {
    try (Connection c = DriverManager.getConnection(url(h, extra));
         Statement s = c.createStatement();
         ResultSet rs = s.executeQuery("SELECT 1")) {
      if (rs.next() && rs.getInt(1) == 1) {
        o.println("[" + h + "] [OK] " + label + " -> connected and verified");
      } else {
        o.println("[" + h + "] [FAIL] " + label + " -> connected but SELECT 1 was wrong");
        failures++;
      }
    } catch (Exception e) {
      o.println("[" + h + "] [FAIL] " + label + " -> " + e.getMessage());
      failures++;
    }
  }

  /** Assert a connection is REFUSED. Connecting is the failure. */
  static void mustRefuse(String h, String label, String extra, String expectIn) {
    try (Connection c = DriverManager.getConnection(url(h, extra))) {
      o.println("[" + h + "] [FAIL] " + label
              + " -> CONNECTED; it must be refused (nothing is being verified)");
      failures++;
    } catch (Exception e) {
      String m = String.valueOf(e.getMessage());
      if (expectIn == null || m.contains(expectIn)) {
        o.println("[" + h + "] [OK] " + label + " -> refused, as it must be");
      } else {
        o.println("[" + h + "] [FAIL] " + label
                + " -> refused but for the wrong reason: " + m);
        failures++;
      }
    }
  }

  public static void main(String[] args) throws Exception {
    o = new PrintStream(System.out, true, "UTF-8");
    String hostsEnv = System.getenv("SMARTWIRE_TEST_HOSTS");
    if (hostsEnv == null || hostsEnv.isEmpty()) {
      o.println("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances");
      System.exit(2);
    }
    String certDir = System.getenv("SMARTWIRE_TEST_CERT_DIR");
    if (certDir == null || certDir.isEmpty()) {
      o.println("set SMARTWIRE_TEST_CERT_DIR to a directory of <host>.pem appliance certificates");
      System.exit(2);
    }

    for (String h : hostsEnv.split(",")) {
      File pem = new File(certDir, h + ".pem");
      if (!pem.isFile()) {
        o.println("[" + h + "] [FAIL] no certificate at " + pem.getPath());
        failures++;
        continue;
      }
      String pinned = "&sslRootCert=" + pem.getPath();

      // 1. Default: unverified TLS still connects. This is the compatibility
      //    promise -- appliances in the field have unusable certificates, so
      //    turning verification on by default would break them.
      mustConnect(h, "sslVerify unset (default none)", "");

      // 2. ca with NO pinned certificate MUST fail. Appliance certificates are
      //    not in any JVM truststore. If this connects, verification is off.
      mustRefuse(h, "sslVerify=ca, unpinned", "&sslVerify=ca", null);

      // 3. ca WITH the certificate pinned MUST succeed. This is the mode the
      //    documentation tells people to use, so it has to work -- and it is
      //    what was IMPOSSIBLE until the appliance certificate was rotated
      //    (the factory certificate expired in 2008, so PKIX rejected it no
      //    matter how it was pinned).
      mustConnect(h, "sslVerify=ca + pinned certificate", "&sslVerify=ca" + pinned);

      // 4. sslRootCert alone implies ca -- naming a certificate to trust and
      //    then not verifying against it is never what anyone means.
      mustConnect(h, "sslRootCert alone (implies ca)", pinned);

      // 5. full adds hostname checking. Whether it passes depends on the
      //    certificate carrying a name that matches how we dialled, so the
      //    outcome is reported rather than demanded -- but a refusal must be a
      //    NAME failure, not a chain failure, since the chain is pinned.
      try (Connection c = DriverManager.getConnection(url(h, "&sslVerify=full" + pinned));
           Statement s = c.createStatement();
           ResultSet rs = s.executeQuery("SELECT 1")) {
        rs.next();
        o.println("[" + h + "] [OK] sslVerify=full + pinned -> connected"
                + " (certificate name matches \"" + h + "\")");
      } catch (Exception e) {
        String m = String.valueOf(e.getMessage());
        if (m.contains("No subject alternative") || m.contains("doesn't match")
            || m.contains("does not match") || m.contains("hostname")) {
          o.println("[" + h + "] [OK] sslVerify=full -> refused on a name mismatch,"
                  + " as documented for a certificate without a matching SAN");
        } else {
          o.println("[" + h + "] [FAIL] sslVerify=full -> refused, but not on the name: " + m);
          failures++;
        }
      }

      // 6. An unrecognised value must be rejected outright, never treated as off.
      mustRefuse(h, "sslVerify=<invalid>", "&sslVerify=yes-please", "sslVerify must be");
    }

    o.println(failures == 0 ? "\nall checks passed" : "\n" + failures + " CHECK(S) FAILED");
    if (failures != 0) System.exit(1);
  }
}
