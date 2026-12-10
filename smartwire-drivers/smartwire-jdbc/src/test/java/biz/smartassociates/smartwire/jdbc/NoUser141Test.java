package biz.smartassociates.smartwire.jdbc;

import java.net.ServerSocket;
import java.sql.*;
import java.util.Properties;

/**
 * Offline checks for #141 (owner decision 2026-12-07): a connection with no
 * user fails with SQLException 28000 "user is required" before any network
 * I/O; with Kerberos and no user, the driver takes the user from the
 * Kerberos principal (the part before '@'). A local server socket proves
 * that the driver opened no connection. The live proof (a real ticket) is
 * StatementE2E with SMARTWIRE_TEST_KRB_HOST.
 */
public class NoUser141Test {

    // #889: the missing path is inside a fresh temporary directory, so no other
    // process on a shared host can have created it.
    private static final String MISSING = missingPath("sw141", "smartwire-141.keytab");

    private static String missingPath(String tag, String name) {
        try {
            java.io.File d = java.nio.file.Files.createTempDirectory(tag).toFile();
            d.deleteOnExit();
            return new java.io.File(d, name).getPath();
        } catch (java.io.IOException e) {
            throw new java.io.UncheckedIOException(e);
        }
    }
    static int checks;

    public static void main(String[] args) throws Exception {
        try (ServerSocket srv = new ServerSocket(0)) {
            // Count every connection the driver opens, and close it at once (so a driver
            // without the guard fails fast instead of waiting for a handshake answer).
            Thread acceptor = new Thread(() -> {
                while (true) {
                    try { srv.accept().close(); accepted.incrementAndGet(); }
                    catch (java.io.IOException e) { return; }
                }
            });
            acceptor.setDaemon(true);
            acceptor.start();
            String base = "jdbc:smartwire://127.0.0.1:" + srv.getLocalPort() + "/SWTEST";
            Driver d = new SmartWireDriver();

            refused(d, srv, "no user, no Kerberos", base, new Properties(), "user is required");
            refused(d, srv, "empty user", base + "?user=", new Properties(), "user is required");
            Properties blank = new Properties(); blank.setProperty("user", "   ");
            refused(d, srv, "blank user", base, blank, "user is required");
            // Kerberos with no usable credential (a keytab that does not exist): a clear 28000, no NPE text.
            refused(d, srv, "Kerberos with no credential", base + "?kerberos=true&krb5Keytab=" + MISSING,
                new Properties(), "no Kerberos principal");
        }

        // The principal rule: the part before '@'.
        SmartWireDriver.Params p = SmartWireDriver.parse("jdbc:smartwire://h:5480/DB?kerberos=true&krb5Principal=bob@EXAMPLE.ORG", null);
        expect("krb5Principal bob@EXAMPLE.ORG gives user bob", "bob".equals(SmartWireConnection.resolveUser(p)), SmartWireConnection.resolveUser(p));
        p = SmartWireDriver.parse("jdbc:smartwire://h:5480/DB?kerberos=true&user=carol&krb5Principal=bob@EXAMPLE.ORG", null);
        expect("an explicit user wins over the principal", "carol".equals(SmartWireConnection.resolveUser(p)), SmartWireConnection.resolveUser(p));
        expect("principal with no realm stays whole", "dave".equals(SmartWireConnection.userOf("dave")), SmartWireConnection.userOf("dave"));
        System.out.println("NoUser141Test: " + checks + " checks passed");
    }

    static void refused(Driver d, ServerSocket srv, String what, String url, Properties info, String text) throws Exception {
        try (Connection c = d.connect(url, info)) {
            fail(what + ": connected");
        } catch (SQLException e) {
            expect(what + ": SQLSTATE 28000", "28000".equals(e.getSQLState()), e.getSQLState() + " " + e.getMessage());
            expect(what + ": the message says '" + text + "'", e.getMessage().contains(text), e.getMessage());
            expect(what + ": no NullPointerException text", !e.getMessage().contains("null"), e.getMessage());
        }
        Thread.sleep(100);
        expect(what + ": no network I/O", accepted.get() == 0, accepted.get() + " connection(s) opened");
    }

    static final java.util.concurrent.atomic.AtomicInteger accepted = new java.util.concurrent.atomic.AtomicInteger();

    static void expect(String what, boolean ok, String detail) {
        if (!ok) fail(what + ": " + detail);
        checks++;
        System.out.println("[ok] " + what);
    }
    static void fail(String what) { System.out.println("[FAIL] " + what); System.exit(1); }
}
