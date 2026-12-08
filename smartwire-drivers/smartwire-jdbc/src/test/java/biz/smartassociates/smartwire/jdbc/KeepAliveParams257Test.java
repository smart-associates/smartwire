package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.sql.SQLException;
import java.util.Properties;

/**
 * #257: the connection properties tcpKeepAlive, tcpKeepAliveIdle,
 * tcpKeepAliveInterval and tcpKeepAliveCount. Defaults on, 60, 15, 4; URL
 * and Properties set them; a bad value is a SQLException (HY024) before any
 * socket opens; the connection copies them to the wire layer, which sets
 * them on the socket (KeepAlive257Test reads them back).
 */
public class KeepAliveParams257Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        SmartWireDriver.Params d = SmartWireDriver.parse("jdbc:smartwire://h:5480/DB", new Properties());
        expect("default: keepalive on", d.tcpKeepAlive, "");
        expect("default: idle 60 s", d.tcpKeepAliveIdle == 60, "" + d.tcpKeepAliveIdle);
        expect("default: interval 15 s", d.tcpKeepAliveInterval == 15, "" + d.tcpKeepAliveInterval);
        expect("default: count 4", d.tcpKeepAliveCount == 4, "" + d.tcpKeepAliveCount);

        SmartWireDriver.Params u = SmartWireDriver.parse(
            "jdbc:smartwire://h:5480/DB?tcpKeepAliveIdle=30&tcpKeepAliveInterval=5&tcpKeepAliveCount=3", new Properties());
        expect("URL: idle 30, interval 5, count 3",
            u.tcpKeepAliveIdle == 30 && u.tcpKeepAliveInterval == 5 && u.tcpKeepAliveCount == 3, "");

        Properties p = new Properties();
        p.setProperty("tcpKeepAlive", "false");
        SmartWireDriver.Params off = SmartWireDriver.parse("jdbc:smartwire://h:5480/DB", p);
        expect("Properties: tcpKeepAlive=false turns it off", !off.tcpKeepAlive, "");

        WireConnection w = new WireConnection();
        SmartWireConnection.applyKeepAlive(u, w);
        expect("the connection copies the values to the wire layer",
            w.tcpKeepAlive && w.tcpKeepAliveIdle == 30 && w.tcpKeepAliveInterval == 5 && w.tcpKeepAliveCount == 3, "");
        SmartWireConnection.applyKeepAlive(off, w);
        expect("the connection copies tcpKeepAlive=false", !w.tcpKeepAlive, "");

        String[][] bad = {
            {"tcpKeepAlive", "yes"}, {"tcpKeepAliveIdle", "0"}, {"tcpKeepAliveIdle", "x"},
            {"tcpKeepAliveIdle", "32768"}, {"tcpKeepAliveInterval", "-1"}, {"tcpKeepAliveInterval", "32768"},
            {"tcpKeepAliveCount", "0"}, {"tcpKeepAliveCount", "128"},
        };
        SmartWireDriver drv = new SmartWireDriver();
        for (String[] b : bad) {
            Properties q = new Properties();
            q.setProperty(b[0], b[1]);
            try {
                // Port 1: the check must refuse before any socket opens.
                drv.connect("jdbc:smartwire://127.0.0.1:1/DB?user=u", q);
                expect(b[0] + "=" + b[1] + " is refused", false, "connected");
            } catch (SQLException e) {
                expect(b[0] + "=" + b[1] + " is refused with HY024 before the connect",
                    "HY024".equals(e.getSQLState()) && e.getMessage().contains(b[0]), e.getSQLState() + " " + e.getMessage());
            }
        }
        System.out.println("[OK] KeepAliveParams257Test: " + checks + " checks passed");
    }

    static void expect(String what, boolean ok, String got) {
        checks++;
        if (!ok) { System.out.println("FAIL " + what + ": " + got); System.exit(1); }
        System.out.println("  ok  " + what);
    }
}
