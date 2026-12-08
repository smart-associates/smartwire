package biz.smartassociates.smartwire.jdbc;

import java.sql.SQLException;
import java.util.Objects;
import java.util.Properties;

/**
 * #597: IPv6 hosts in brackets, %xx decoding of the query values and the
 * database, and clear errors for a bare IPv6 address, an empty or bad port,
 * a multi-host URL and a missing database (before any socket opens).
 */
public class Url597Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        SmartWireDriver.Params p = parse("jdbc:smartwire://[::1]:5481/SWTEST");
        eq("IPv6 host", p.host, "::1"); eq("IPv6 port", p.port, 5481);
        p = parse("jdbc:smartwire://[fe80::1%25eth0]/SWTEST");
        eq("IPv6 zone", p.host, "fe80::1%eth0"); eq("default port", p.port, 5480);
        p = parse("jdbc:smartwire://h:5480/SW%54EST?user=SW%50W&password=a%26b%3Dc%2Bd+e");
        eq("database decoded", p.database, "SWTEST");
        eq("user decoded", p.user, "SWPW");
        eq("password decoded, '+' kept", p.password, "a&b=c+d+e");
        p = parse("jdbc:smartwire://h/DB");
        eq("no port", p.port, 5480);

        bad("jdbc:smartwire://::1/SWTEST", "bracket");
        bad("jdbc:smartwire://h:/SWTEST", "port");
        bad("jdbc:smartwire://h:99999/SWTEST", "port");
        bad("jdbc:smartwire://h1,h2:5480/SWTEST", "multi");
        bad("jdbc:smartwire://[::1/SWTEST", "bracket");
        bad("jdbc:smartwire://h/DB?password=a%zzSECRET597", "%");

        // A missing database fails in connect(), before any socket opens (host
        // 192.0.2.1 is TEST-NET: a connect attempt would hang, not fail fast).
        for (String u : new String[]{"jdbc:smartwire://192.0.2.1:5480/", "jdbc:smartwire://192.0.2.1:5480"}) {
            long t0 = System.nanoTime();
            try { new SmartWireDriver().connect(u, new Properties()); throw new AssertionError("no database: " + u); }
            catch (SQLException e) {
                eq("no database: SQLSTATE", e.getSQLState(), "08001");
                eq("no database: message", e.getMessage().contains("database"), true);
                eq("no database: no socket", (System.nanoTime() - t0) < 2_000_000_000L, true);
            }
        }
        Properties db = new Properties(); db.setProperty("database", "SWTEST");
        eq("database from Properties", SmartWireDriver.parse("jdbc:smartwire://h:5480", db).database, "SWTEST");
        System.out.println("[OK] Url597Test: " + checks + " checks");
    }

    static SmartWireDriver.Params parse(String u) throws SQLException { return SmartWireDriver.parse(u, new Properties()); }

    static void bad(String u, String word) {
        try { parse(u); throw new AssertionError("must be refused: " + u); }
        catch (SQLException e) {
            eq(u + " names " + word, e.getMessage().toLowerCase().contains(word), true);
            eq(u + " no secret", e.getMessage().contains("SECRET597"), false);
        }
    }

    static void eq(String l, Object got, Object want) {
        if (!Objects.equals(got, want)) throw new AssertionError(l + ": got " + got + ", want " + want);
        checks++;
    }
}
