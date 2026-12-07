package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/**
 * Live proof for #134 phase 2. Per appliance, over TLS (securityLevel=2):
 * the session's protocol and cipher decide the result. Without forward
 * secrecy (NPS 7.2: TLS_RSA_*) the driver logs one WARNING, and
 * requireForwardSecrecy=true refuses the connection before authentication.
 * With forward secrecy (NPS 11.2: ECDHE) there is no WARNING and the option
 * connects. With the option, securityLevel=0 asks for TLS too.
 *
 *   SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
 *   SMARTWIRE_TEST_DB (default SWTEST)
 *
 * Exit: 0 all passed, 1 a check failed, 2 a variable is missing. No objects are created.
 */
public class ForwardSecrecyE2E {
    static int failed = 0, passed = 0;
    static final List<String> warnings = Collections.synchronizedList(new ArrayList<>());

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) {
            System.out.println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD");
            System.exit(2);
        }
        java.util.logging.Logger.getLogger("biz.smartassociates.smartwire.jdbc").addHandler(new java.util.logging.Handler() {
            @Override public void publish(java.util.logging.LogRecord r) {
                if (r.getLevel() == java.util.logging.Level.WARNING && r.getMessage().contains("forward secrecy")) warnings.add(r.getMessage());
            }
            @Override public void flush() { }
            @Override public void close() { }
        });
        Properties props = new Properties();
        props.setProperty("password", pwd);
        for (String h : hosts.split(",")) {
            String base = "jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user;
            String protocol, cipher;
            boolean secret;
            warnings.clear();
            try (Connection c = DriverManager.getConnection(base + "&securityLevel=2", props)) {
                SmartWireConnection sc = c.unwrap(SmartWireConnection.class);
                protocol = sc.wire().tlsProtocol;
                cipher = sc.wire().tlsCipher;
                secret = biz.smartassociates.smartwire.jdbc.proto.WireConnection.forwardSecrecyGap(protocol, cipher) == null;
                System.out.println("  [" + h + "] TLS session: " + protocol + " " + cipher + (secret ? " (forward secret)" : " (NO forward secrecy)"));
                check(h, "default: connects over TLS", protocol != null, "");
                check(h, "default: " + (secret ? "no WARNING" : "exactly one WARNING naming the cipher"),
                    secret ? warnings.isEmpty() : warnings.size() == 1 && warnings.get(0).contains(cipher), warnings.toString());
            }
            for (String level : new String[]{"2", "0"}) {
                warnings.clear();
                try (Connection c = DriverManager.getConnection(base + "&securityLevel=" + level + "&requireForwardSecrecy=true", props)) {
                    check(h, "option, level " + level + ": " + (secret ? "connects" : "must refuse"), secret, "it connected");
                    if (secret) {
                        String p = c.unwrap(SmartWireConnection.class).wire().tlsProtocol;
                        check(h, "option, level " + level + ": the session is TLS", p != null, "cleartext");
                        try (Statement s = c.createStatement(); ResultSet r = s.executeQuery("SELECT 42")) {
                            check(h, "option, level " + level + ": SELECT 42 returns 42", r.next() && r.getInt(1) == 42, "");
                        }
                    }
                } catch (SQLException e) {
                    System.out.println("  [" + h + "] option, level " + level + ": " + e.getMessage());
                    check(h, "option, level " + level + ": " + (secret ? "connects" : "refused with protocol and cipher"),
                        !secret && e.getMessage().contains("TLS session has no forward secrecy")
                            && e.getMessage().contains("closed before authentication"),
                        e.getMessage());
                }
            }
        }
        System.out.println("ForwardSecrecyE2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }

    static void check(String h, String what, boolean ok, String detail) {
        if (ok) { passed++; System.out.println("[ok] [" + h + "] " + what); }
        else { failed++; System.out.println("[FAIL] [" + h + "] " + what + ": " + detail); }
    }
}
