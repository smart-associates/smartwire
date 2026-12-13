package biz.smartassociates.smartwire.jdbc;

import java.net.ServerSocket;
import java.sql.DriverManager;
import java.sql.SQLException;
import java.util.Properties;

/**
 * #381 (review of PR #365): (1) a refused value is never echoed; (2) the
 * common keys loginTimeout, connectTimeout, socketTimeout and ApplicationName
 * are accepted; ssl stays refused, and its error names the driver TLS keys.
 */
public class Props381Test {
    static int checks;
    static final String SECRET = "Pw-381-not-for-logs";

    public static void main(String[] args) throws Exception {
        // 1. No value in any value-check error.
        String[] keys = {"securityLevel", "sslVerify", "remoteSourceRewrite", "batchLoad", "batchExternalTable", "tcpKeepAlive",
            "tcpKeepAliveIdle", "tcpKeepAliveInterval", "tcpKeepAliveCount", "kerberos", "requireForwardSecrecy",
            "connectTimeout", "loginTimeout"};
        for (String k : keys) {
            try { parse(k + "=" + SECRET); throw new AssertionError(k + ": a bad value must be refused"); }
            catch (IllegalArgumentException e) {
                check(k + ": error names the key", e.getMessage().contains(k.equals("connectTimeout") ? "loginTimeout" : k));
                check(k + ": error never echoes the value: " + e.getMessage(), !e.getMessage().contains(SECRET));
            }
        }
        try { parse("tcpKeepAliveIdle=99999"); throw new AssertionError("range"); }
        catch (IllegalArgumentException e) { check("out of range: no value echo", !e.getMessage().contains("99999")); }

        // 2. Aliases.
        SmartWireDriver.Params p = parse("connectTimeout=7");
        check("connectTimeout sets the login timeout", p.loginTimeoutSeconds == 7);
        p = parse("loginTimeout=9");
        check("loginTimeout sets the login timeout", p.loginTimeoutSeconds == 9);
        p = parse("socketTimeout=11");
        check("socketTimeout sets session query_timeout", "11".equals(p.session.get("query_timeout")));
        p = parse("ApplicationName=dbeaver");
        check("ApplicationName sets session client_application_name", "dbeaver".equals(p.session.get("client_application_name")));
        // A tool that copies non-security values back (security keys stay refused twice, #348).
        // A tool that copies getPropertyInfo values back into Properties (DBeaver).
        String url = "jdbc:smartwire://h:5480/DB?loginTimeout=10&ApplicationName=a&socketTimeout=30";
        Properties back = new Properties();
        for (java.sql.DriverPropertyInfo i : new SmartWireDriver().getPropertyInfo(url, new Properties()))
            if (i.value != null && !SmartWireDriver.SECURITY_KEYS.contains(i.name)) back.setProperty(i.name, i.value);
        p = SmartWireDriver.parse(url, back);
        check("copied-back non-security values parse", p.loginTimeoutSeconds == 10 && "a".equals(p.session.get("client_application_name")));
        dup("connectTimeout=1&loginTimeout=2");
        dup("socketTimeout=1&session.query_timeout=2");
        dup("session.query_timeout=2&socketTimeout=1");
        dup("ApplicationName=a&session.client_application_name=b");
        try { parse("ssl=true"); throw new AssertionError("ssl must stay refused"); }
        catch (IllegalArgumentException e) {
            String m = e.getMessage();
            check("ssl error names sslMode: " + m, m.contains("sslMode"));
            check("ssl error names securityLevel and sslVerify: " + m, m.contains("securityLevel") && m.contains("sslVerify"));
        }

        // 2b. The login timeout fires: a server that accepts and never answers.
        try (ServerSocket ss = new ServerSocket(0)) {
            long t0 = System.nanoTime();
            Properties pr = new Properties(); pr.setProperty("user", "u"); pr.setProperty("password", "x");
            try {
                new SmartWireDriver().connect("jdbc:smartwire://127.0.0.1:" + ss.getLocalPort() + "/DB?loginTimeout=1", pr);
                throw new AssertionError("a silent server must time out");
            } catch (SQLException e) {
                long ms = (System.nanoTime() - t0) / 1_000_000;
                check("login timeout fires in about 1 s (" + ms + " ms): " + e.getMessage(), ms < 5000);
            }
        }
        System.out.println("[OK] Props381Test: " + checks + " checks passed");
    }

    static void dup(String q) {
        try { parse(q); throw new AssertionError(q + ": must be refused"); }
        catch (IllegalArgumentException e) { check(q + ": refused: " + e.getMessage(), e.getMessage().contains("more than once")); }
        catch (Exception e) { throw new AssertionError(q + ": " + e); }
    }

    static SmartWireDriver.Params parse(String q) throws Exception {
        return SmartWireDriver.parse("jdbc:smartwire://h:5480/DB?" + q, new Properties());
    }

    static void check(String label, boolean ok) {
        checks++;
        if (!ok) throw new AssertionError(label);
        System.out.println("  ok  " + label);
    }
}
