package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/** Live proof for #405: setTimestamp stores what the server's own cast stores. Env as Props348E2E. */
public class TimestampMicros405E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        int[] nanos = {123456789, 123456499, 123456500, 123457500, 500, 1500, 999999500, 999999999, 123456000, 0};
        int n = 0;
        for (String h : hosts.split(",")) {
            String l = "appliance " + (++n);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/SWTEST?user=" + user, p);
                 Statement s = c.createStatement()) {
                for (int ns : nanos) {
                    Timestamp t = Timestamp.valueOf("2024-01-02 03:04:05");
                    t.setNanos(ns);
                    String text = "2024-01-02 03:04:05." + String.format("%09d", ns);
                    String viaServer, viaDriver;
                    try (ResultSet r = s.executeQuery("SELECT TIMESTAMP '" + text + "'")) { r.next(); viaServer = r.getString(1); }
                    try (PreparedStatement ps = c.prepareStatement("SELECT ?::TIMESTAMP")) {
                        ps.setTimestamp(1, t);
                        try (ResultSet r = ps.executeQuery()) { r.next(); viaDriver = r.getString(1); }
                    }
                    check(l, "nanos " + ns + ": driver " + viaDriver + " = server " + viaServer, viaServer.equals(viaDriver));
                }
            }
        }
        System.out.println("TimestampMicros405E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }
    static void check(String h, String what, boolean ok) {
        if (ok) { passed++; System.out.println("  ok  " + h + " " + what); } else { failed++; System.out.println("FAIL " + h + " " + what); }
    }
}
