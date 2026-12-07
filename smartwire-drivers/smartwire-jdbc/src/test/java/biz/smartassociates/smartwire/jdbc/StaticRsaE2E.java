package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/**
 * Live check for #216: one TLS connect and SELECT 1 per host. Run it in each
 * JVM state: the default java.security, -Djava.security.disableSystemPropertiesFile=true
 * (the upstream JDK list, which disables TLS_RSA_*), and the documented
 * -Djava.security.properties=<file> workaround. When this JVM disables
 * TLS_RSA_*, a host that offers only static RSA (NPS 7.x) must be refused with
 * the error that names the fix; every other host must connect.
 */
public class StaticRsaE2E {
    static int failed = 0, passed = 0;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) {
            System.out.println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD");
            System.exit(2);
        }
        boolean rsaOff = biz.smartassociates.smartwire.jdbc.proto.WireConnection.disablesStaticRsa(
            java.security.Security.getProperty("jdk.tls.disabledAlgorithms"));
        System.out.println("this JVM disables TLS_RSA_*: " + rsaOff);
        Properties props = new Properties();
        props.setProperty("password", pwd);
        for (String h : hosts.split(",")) {
            String url = "jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user + "&securityLevel=2";
            try (Connection c = DriverManager.getConnection(url, props);
                 Statement s = c.createStatement();
                 ResultSet r = s.executeQuery("SELECT 1")) {
                r.next();
                String cipher = c.unwrap(SmartWireConnection.class).wire().tlsCipher;
                System.out.println("  [" + h + "] connected: " + cipher);
                check(h, "SELECT 1 over TLS", r.getInt(1) == 1, "");
                check(h, "no TLS_RSA suite when this JVM disables it", !(rsaOff && cipher.startsWith("TLS_RSA_")), cipher);
            } catch (SQLException e) {
                String m = String.valueOf(e.getMessage());
                System.out.println("  [" + h + "] refused: " + m);
                check(h, "refused only when this JVM disables TLS_RSA_*", rsaOff, m);
                check(h, "the error names the fix",
                    m.contains("-Djava.security.properties=") && m.contains("NPS 11.x") && m.contains("NPS 7.x"), m);
            }
        }
        System.out.println("StaticRsaE2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed == 0 ? 0 : 1);
    }

    static void check(String h, String what, boolean ok, String detail) {
        if (ok) { passed++; System.out.println("  [ok] [" + h + "] " + what); }
        else { failed++; System.out.println("  [FAIL] [" + h + "] " + what + ": " + detail); }
    }
}
