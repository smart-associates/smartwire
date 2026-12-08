package biz.smartassociates.smartwire.jdbc;

import java.net.ServerSocket;
import java.sql.DriverPropertyInfo;
import java.sql.SQLException;
import java.util.Properties;

/**
 * #348: connection property keys match without case, an unknown key is
 * refused before any network I/O, and getPropertyInfo lists every documented
 * property. Before the fix, "sslverify=full" and "securitylevel=3" were
 * dropped in silence and the login ran in cleartext.
 */
public class Props348Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        SmartWireDriver.Params p = parse("sslverify=full", null);
        eq("lower-case sslverify is honoured", "full", p.sslVerify);
        p = parse("securitylevel=3", null);
        eq("lower-case securitylevel is honoured", 3, p.securityLevel);
        p = parse("SSLROOTCERT=/tmp/x.pem", null);
        eq("upper-case sslRootCert is honoured", "ca", p.sslVerify);
        p = parse("kerberos%20=true".replace("%20", " "), null);
        eq("a key with a trailing space is trimmed", true, p.kerberos);
        p = parse("dbname=ALT", null);
        eq("alias dbname is kept", "ALT", p.database);
        p = parse("Session.priority=high", null);
        eq("session. prefix without case", "high", p.session.get("priority"));
        Properties props = new Properties();
        props.setProperty("REQUIREFORWARDSECRECY", "true");
        props.setProperty("User", "u1");
        p = parse("", props);
        eq("Properties keys without case (requireForwardSecrecy)", true, p.requireForwardSecrecy);
        eq("Properties keys without case (user)", "u1", p.user);

        // An unknown key is refused, names the key, and never echoes the value.
        String secret = "s3cretValue";
        try {
            parse("sslverfy=" + secret, null);
            throw new AssertionError("an unknown key must be refused");
        } catch (IllegalArgumentException e) {
            String m = e.getMessage();
            check("message names the key: " + m, m.contains("'sslverfy'"));
            check("message suggests sslVerify: " + m, m.contains("sslVerify"));
            check("message never echoes the value: " + m, !m.contains(secret));
        }

        // connect(): SQLException HY024, and no socket is opened.
        try (ServerSocket ss = new ServerSocket(0)) {
            ss.setSoTimeout(300);
            String url = "jdbc:smartwire://127.0.0.1:" + ss.getLocalPort() + "/DB?user=u&nosuchkey=" + secret;
            try {
                new SmartWireDriver().connect(url, new Properties());
                throw new AssertionError("connect with an unknown key must throw");
            } catch (SQLException e) {
                eq("SQLSTATE of an unknown key", "HY024", e.getSQLState());
                check("connect message never echoes the value", !e.getMessage().contains(secret));
            }
            boolean accepted;
            try { ss.accept().close(); accepted = true; }
            catch (java.net.SocketTimeoutException e) { accepted = false; }
            check("no socket opened for an unknown key", !accepted);
        }

        // getPropertyInfo lists the documented keys with descriptions and choices.
        DriverPropertyInfo[] info = new SmartWireDriver().getPropertyInfo("jdbc:smartwire://h:5480/DB?sslverify=ca", new Properties());
        String[] want = {"user", "password", "securityLevel", "sslVerify", "sslRootCert", "kerberos", "krb5Keytab",
            "krb5Principal", "localDataDir", "requireForwardSecrecy", "remoteSourceRewrite", "winSsoHelper",
            "winSsoHelperPath", "batchExternalTable", "tcpKeepAlive", "tcpKeepAliveIdle", "tcpKeepAliveInterval",
            "tcpKeepAliveCount", "session.query_timeout"};
        for (String w : want) {
            DriverPropertyInfo d = find(info, w);
            check("getPropertyInfo lists " + w, d != null);
            check(w + " has a description", d.description != null && !d.description.isEmpty());
        }
        DriverPropertyInfo sv = find(info, "sslVerify");
        check("sslVerify choices", sv.choices != null && java.util.Arrays.asList(sv.choices).containsAll(java.util.Arrays.asList("none", "ca", "full")));
        eq("sslVerify value from the URL", "ca", sv.value);
        check("password value is never returned", find(info, "password").value == null);
        System.out.println("[OK] Props348Test: " + checks + " checks passed");
    }

    static DriverPropertyInfo find(DriverPropertyInfo[] a, String n) {
        for (DriverPropertyInfo d : a) if (d.name.equals(n)) return d;
        return null;
    }

    static SmartWireDriver.Params parse(String q, Properties props) throws Exception {
        return SmartWireDriver.parse("jdbc:smartwire://h:5480/DB" + (q.isEmpty() ? "" : "?" + q),
            props == null ? new Properties() : props);
    }

    static void eq(String label, Object want, Object got) {
        if (!java.util.Objects.equals(want, got)) throw new AssertionError(label + ": want " + want + " got " + got);
        checks++;
    }

    static void check(String label, boolean ok) {
        if (!ok) throw new AssertionError(label);
        checks++;
    }
}
