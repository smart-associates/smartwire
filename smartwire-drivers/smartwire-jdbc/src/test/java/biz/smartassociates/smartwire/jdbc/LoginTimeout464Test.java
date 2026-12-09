package biz.smartassociates.smartwire.jdbc;

import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.sql.*;
import java.util.Properties;

/**
 * Offline check for #464: DriverManager.setLoginTimeout bounds a connect to
 * a port that accepts and never answers, and an unknown host names the
 * reason. No appliance is needed.
 */
public class LoginTimeout464Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        Class.forName("biz.smartassociates.smartwire.jdbc.SmartWireDriver");
        Properties p = new Properties();
        p.setProperty("password", "x");
        try (ServerSocket ss = new ServerSocket(0, 5, InetAddress.getLoopbackAddress())) {
            Thread acc = new Thread(() -> {
                try { while (true) { Socket s = ss.accept(); /* never answers */ } } catch (Exception e) { }
            });
            acc.setDaemon(true);
            acc.start();
            DriverManager.setLoginTimeout(2);
            long t0 = System.nanoTime();
            try {
                DriverManager.getConnection("jdbc:smartwire://127.0.0.1:" + ss.getLocalPort() + "/SWTEST?user=U", p);
                fail("connected to a silent port");
            } catch (SQLException e) {
                long ms = (System.nanoTime() - t0) / 1_000_000L;
                expect("a silent port fails within 6 s with setLoginTimeout(2) (took " + ms + " ms: " + e.getMessage() + ")", ms < 6000);
            } finally {
                DriverManager.setLoginTimeout(0);
            }
        }
        try {
            DriverManager.getConnection("jdbc:smartwire://no-such-host.invalid:5480/SWTEST?user=U", p);
            fail("connected to an unknown host");
        } catch (SQLException e) {
            expect("an unknown host names the reason: " + e.getMessage(), e.getMessage().contains("unknown host"));
        }
        System.out.println("PASS LoginTimeout464Test: " + checks + " checks");
    }

    static void expect(String what, boolean ok) {
        if (!ok) fail(what);
        checks++;
        System.out.println("ok   " + what);
    }

    static void fail(String what) { System.out.println("FAIL " + what); System.exit(1); }
}
