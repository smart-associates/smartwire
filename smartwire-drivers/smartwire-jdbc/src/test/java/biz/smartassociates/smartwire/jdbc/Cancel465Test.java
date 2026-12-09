package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.Collections;
import java.util.Properties;

/**
 * Offline check for #465: NPS 11.2 answers a cancelled scan with "Transaction
 * rolled back by client". A query timeout must still give SQLTimeoutException
 * 57014, and Statement.cancel() SQLSTATE 57014. Live proof: Cancel465E2E (NPS 11.2 only, #188).
 */
public class Cancel465Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        try (SessionSettingsTest.FakeServer f = new SessionSettingsTest.FakeServer()) {
            Properties props = new Properties();
            props.setProperty("session.query_timeout", "1");
            try (SmartWireConnection c = SessionSettingsTest.connect(f, Collections.emptyMap(), props); Statement s = c.createStatement()) {
                try { s.executeQuery("SLOW11"); fail("no timeout"); }
                catch (SQLTimeoutException e) { expect("timeout gives SQLTimeoutException 57014 (" + e.getMessage() + ")", "57014".equals(e.getSQLState())); }
                catch (SQLException e) { fail("timeout gave " + e.getClass().getSimpleName() + " [" + e.getSQLState() + "] " + e.getMessage()); }
            }
        }
        try (SessionSettingsTest.FakeServer f = new SessionSettingsTest.FakeServer();
             SmartWireConnection c = SessionSettingsTest.connect(f, Collections.emptyMap(), null); Statement s = c.createStatement()) {
            Thread t = new Thread(() -> {
                try { Thread.sleep(500); s.cancel(); } catch (Exception e) { System.out.println("cancel failed: " + e); }
            });
            t.start();
            try { s.executeQuery("SLOW11"); fail("no cancel"); }
            catch (SQLException e) {
                expect("cancel gives 57014 (got " + e.getSQLState() + ": " + e.getMessage() + ")", "57014".equals(e.getSQLState()));
                expect("cancel is not a timeout", !(e instanceof SQLTimeoutException));
            }
            t.join();
        }
        System.out.println("PASS Cancel465Test: " + checks + " checks");
    }

    static void expect(String what, boolean ok) {
        if (!ok) fail(what);
        checks++;
        System.out.println("ok   " + what);
    }

    static void fail(String what) { System.out.println("FAIL " + what); System.exit(1); }
}
