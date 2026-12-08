package biz.smartassociates.smartwire.jdbc;

import java.net.Socket;
import java.net.SocketOption;
import java.net.StandardSocketOptions;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.ResultSet;
import java.sql.Statement;
import java.util.Optional;
import java.util.Properties;

/**
 * Live proof for #257: after a real login, the session socket has TCP
 * keepalive on with the default values (60 s, 15 s, 4), the properties change
 * them, tcpKeepAlive=false turns it off, and a TLS session (securityLevel=3)
 * keeps the values. Each connection runs SELECT 1.
 *
 *   SMARTWIRE_TEST_HOSTS     comma-separated appliances
 *   SMARTWIRE_TEST_USER      NPS user
 *   SMARTWIRE_TEST_PASSWORD  password
 *   SMARTWIRE_TEST_DB        database (default SWTEST)
 *
 * Creates no object. Exit: 0 all passed, 1 a check failed, 2 a variable is missing.
 */
public class KeepAlive257E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) {
            System.out.println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD");
            System.exit(2);
        }
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "appliance " + (++n);   // never a lab host name in the output
            String url = "jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user;
            run(label, "default", url, pwd, null, true, 60, 15, 4);
            run(label, "custom", url + "&tcpKeepAliveIdle=120&tcpKeepAliveInterval=10&tcpKeepAliveCount=6", pwd, null, true, 120, 10, 6);
            run(label, "off", url + "&tcpKeepAlive=false", pwd, null, false, 0, 0, 0);
            run(label, "TLS", url, pwd, "3", true, 60, 15, 4);
        }
        System.out.println("KeepAlive257E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }

    static void run(String h, String what, String url, String pwd, String sec, boolean on, int idle, int intvl, int cnt) {
        Properties p = new Properties();
        p.setProperty("password", pwd);
        if (sec != null) p.setProperty("securityLevel", sec);
        try (Connection c = DriverManager.getConnection(url, p)) {
            SmartWireConnection sc = c.unwrap(SmartWireConnection.class);
            java.lang.reflect.Field f = sc.wire().getClass().getDeclaredField("sock");
            f.setAccessible(true);
            Socket s = (Socket) f.get(sc.wire());
            ok(h, what + ": TLS is " + (sec != null), sc.wire().isTls() == (sec != null), String.valueOf(sc.wire().isTls()));
            ok(h, what + ": SO_KEEPALIVE is " + on, Boolean.valueOf(on).equals(s.getOption(StandardSocketOptions.SO_KEEPALIVE)), "");
            if (on) {
                ok(h, what + ": TCP_KEEPIDLE is " + idle, Integer.valueOf(idle).equals(opt(s, "TCP_KEEPIDLE")), String.valueOf(opt(s, "TCP_KEEPIDLE")));
                ok(h, what + ": TCP_KEEPINTERVAL is " + intvl, Integer.valueOf(intvl).equals(opt(s, "TCP_KEEPINTERVAL")), String.valueOf(opt(s, "TCP_KEEPINTERVAL")));
                ok(h, what + ": TCP_KEEPCOUNT is " + cnt, Integer.valueOf(cnt).equals(opt(s, "TCP_KEEPCOUNT")), String.valueOf(opt(s, "TCP_KEEPCOUNT")));
            }
            try (Statement st = c.createStatement(); ResultSet r = st.executeQuery("SELECT 1")) {
                ok(h, what + ": SELECT 1 runs", r.next() && r.getInt(1) == 1, "");
            }
        } catch (Exception e) {
            fail(h, what + ": " + e);
        }
    }

    static Object opt(Socket s, String name) throws java.io.IOException {
        for (SocketOption<?> o : s.supportedOptions()) if (o.name().equals(name)) return s.getOption(o);
        return "not supported";
    }

    static void ok(String h, String what, boolean cond, String detail) {
        if (cond) { passed++; System.out.println("ok   [" + h + "] " + what); }
        else fail(h, what + ": " + detail);
    }
    static void fail(String h, String what) { failed++; System.out.println("FAIL [" + h + "] " + what); }
}
