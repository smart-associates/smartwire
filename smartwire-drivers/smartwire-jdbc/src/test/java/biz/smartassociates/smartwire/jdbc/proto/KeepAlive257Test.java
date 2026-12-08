package biz.smartassociates.smartwire.jdbc.proto;

import java.net.ServerSocket;
import java.net.Socket;
import java.net.SocketOption;
import java.net.StandardSocketOptions;
import java.util.HashMap;
import java.util.Map;

/**
 * #257: TCP keepalive is on by default on the session socket, with idle 60 s,
 * interval 15 s and count 4, so a dead peer is found in about 2 minutes. The
 * values can be changed, and keepalive can be turned off. The test calls the
 * real connect() against a loopback server that accepts and stays silent,
 * reads the options back from the connected socket, and then ends the
 * connect by a close of the server side.
 *
 * On Linux the JDK sets all three values, so the test requires them there.
 * On another platform it checks the values that the socket reports as
 * supported, and prints the ones it skips.
 *
 * Run:
 *   java -cp target/classes:target/test-classes biz.smartassociates.smartwire.jdbc.proto.KeepAlive257Test
 */
public class KeepAlive257Test {
    static int checks;
    static final boolean LINUX = System.getProperty("os.name", "").toLowerCase().contains("linux");

    public static void main(String[] args) throws Exception {
        Map<String, Object> d = optionsAfterConnect(new WireConnection());
        expect("default: SO_KEEPALIVE is on", Boolean.TRUE.equals(d.get("SO_KEEPALIVE")), String.valueOf(d));
        ext(d, "TCP_KEEPIDLE", 60);
        ext(d, "TCP_KEEPINTERVAL", 15);
        ext(d, "TCP_KEEPCOUNT", 4);

        WireConnection c = new WireConnection();
        c.tcpKeepAliveIdle = 30; c.tcpKeepAliveInterval = 5; c.tcpKeepAliveCount = 3;
        Map<String, Object> s = optionsAfterConnect(c);
        expect("custom: SO_KEEPALIVE is on", Boolean.TRUE.equals(s.get("SO_KEEPALIVE")), String.valueOf(s));
        ext(s, "TCP_KEEPIDLE", 30);
        ext(s, "TCP_KEEPINTERVAL", 5);
        ext(s, "TCP_KEEPCOUNT", 3);

        WireConnection off = new WireConnection();
        off.tcpKeepAlive = false;
        Map<String, Object> o = optionsAfterConnect(off);
        expect("off: SO_KEEPALIVE is off", Boolean.FALSE.equals(o.get("SO_KEEPALIVE")), String.valueOf(o));

        System.out.println("[OK] KeepAlive257Test: " + checks + " checks passed");
    }

    /**
     * Run connect() on a thread against a silent server. Once the first
     * handshake byte arrives, connect() has set up its socket: read the
     * options from it, then close the server side so that connect() fails.
     */
    static Map<String, Object> optionsAfterConnect(WireConnection w) throws Exception {
        Map<String, Object> v = new HashMap<>();
        try (ServerSocket srv = new ServerSocket(0, 5, java.net.InetAddress.getLoopbackAddress())) {
            Thread t = new Thread(() -> {
                try { w.connect("127.0.0.1", srv.getLocalPort(), "DB", "u", "p", 0); }
                catch (Exception expected) { /* the server closes: connect fails */ }
            });
            t.setDaemon(true);
            t.start();
            try (Socket peer = srv.accept()) {
                peer.getInputStream().read();
                Socket client = w.sock;
                v.put("SO_KEEPALIVE", client.getOption(StandardSocketOptions.SO_KEEPALIVE));
                for (SocketOption<?> opt : client.supportedOptions())
                    if (opt.name().startsWith("TCP_KEEP")) v.put(opt.name(), client.getOption(opt));
            }
            t.join(5000);
        }
        return v;
    }

    static void ext(Map<String, Object> v, String name, int want) {
        if (!v.containsKey(name)) {
            expect(name + " is supported on Linux", !LINUX, "missing from supportedOptions()");
            System.out.println("  --  " + name + " is not supported by this JDK or platform; not checked");
            return;
        }
        expect(name + " is " + want, Integer.valueOf(want).equals(v.get(name)), String.valueOf(v.get(name)));
    }

    static void expect(String what, boolean ok, String got) {
        checks++;
        if (!ok) { System.out.println("FAIL " + what + ": " + got); System.exit(1); }
        System.out.println("  ok  " + what);
    }
}
