package biz.smartassociates.smartwire.jdbc;

import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.sql.*;
import java.util.Optional;
import java.util.Properties;

/**
 * Live proof for #349 on each appliance.
 *
 *   SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (default SWTEST)
 *
 * 1. isValid(1) through a local relay that holds the client bytes after the
 *    login: false within 3 s. The server never gets the probe, so no query
 *    runs there when the driver closes the session (#188).
 * 2. Server errors carry a SQLSTATE: syntax, missing relation, divide by 0.
 * 3. setReadOnly(true): the server refuses an INSERT (25006).
 * 4. setCatalog switches CURRENT_CATALOG; getSchema equals CURRENT_SCHEMA.
 * 5. executeUpdate(sql, NO_GENERATED_KEYS) runs.
 * Table SW349_RO, dropped at the end. Exit 0 passed, 1 failed, 2 env missing.
 */
public class Pool349E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) {
            System.out.println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD");
            System.exit(2);
        }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "appliance " + (++n);   // never a lab host name in the output
            stalled(label, h, db, user, p);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user, p)) {
                errors(label, c);
                try (Statement s = c.createStatement()) {
                    s.execute("DROP TABLE SW349_RO IF EXISTS");
                    s.execute("CREATE TABLE SW349_RO (a INT)");
                    check(label + ": executeUpdate(sql, NO_GENERATED_KEYS) inserts 1 row",
                        s.executeUpdate("INSERT INTO SW349_RO VALUES (1)", Statement.NO_GENERATED_KEYS) == 1);
                }
                c.setReadOnly(true);
                try (Statement s = c.createStatement()) {
                    s.executeUpdate("INSERT INTO SW349_RO VALUES (2)");
                    check(label + ": setReadOnly(true) refuses an INSERT", false);
                } catch (SQLException e) {
                    check(label + ": setReadOnly(true) refuses an INSERT with 25006 (got " + e.getSQLState() + ")",
                        "25006".equals(e.getSQLState()));
                }
                check(label + ": isReadOnly is true", c.isReadOnly());
                c.setReadOnly(false);
                String schema = one(c, "SELECT CURRENT_SCHEMA");
                check(label + ": getSchema equals CURRENT_SCHEMA (" + schema + ")", schema.equals(c.getSchema()));
                c.setCatalog("SYSTEM");
                check(label + ": setCatalog(SYSTEM) switches CURRENT_CATALOG", "SYSTEM".equals(one(c, "SELECT CURRENT_CATALOG"))
                    && "SYSTEM".equals(c.getCatalog()));
                c.setCatalog(db);
                check(label + ": setCatalog back", db.equalsIgnoreCase(one(c, "SELECT CURRENT_CATALOG")));
                try (Statement s = c.createStatement()) { s.execute("DROP TABLE SW349_RO"); }
            }
        }
        System.out.println(failed == 0 ? "PASS Pool349E2E: " + passed + " checks" : "FAIL Pool349E2E: " + failed + " failed");
        System.exit(failed == 0 ? 0 : 1);
    }

    static void errors(String label, Connection c) throws SQLException {
        String[][] cases = {{"SELEC 1", "42601"}, {"SELECT * FROM SW349_NOPE", "42P01"}, {"SELECT 1/0", "22012"}};
        for (String[] k : cases) {
            try (Statement s = c.createStatement()) {
                s.executeQuery(k[0]);
                check(label + ": " + k[0] + " failed", false);
            } catch (SQLException e) {
                check(label + ": " + k[0] + " gives SQLSTATE " + k[1] + " (got " + e.getSQLState() + ")", k[1].equals(e.getSQLState()));
            }
        }
    }

    /** A relay that forwards both ways until hold is set; then it keeps the client bytes. */
    static void stalled(String label, String host, String db, String user, Properties p) throws Exception {
        final boolean[] hold = {false};
        try (ServerSocket ss = new ServerSocket(0, 5, InetAddress.getLoopbackAddress())) {
            Thread acceptor = new Thread(() -> {
                try {
                    while (true) {
                        Socket cl = ss.accept();
                        Socket sv = new Socket(host, 5480);
                        pump(cl.getInputStream(), sv.getOutputStream(), hold, cl, sv);
                        pump(sv.getInputStream(), cl.getOutputStream(), null, cl, sv);
                    }
                } catch (Exception e) { /* the server socket closed */ }
            });
            acceptor.setDaemon(true);
            acceptor.start();
            Connection c = DriverManager.getConnection("jdbc:smartwire://127.0.0.1:" + ss.getLocalPort() + "/" + db + "?user=" + user, p);
            check(label + ": isValid(1) is true before the stall", c.isValid(1));
            synchronized (hold) { hold[0] = true; }
            long t0 = System.nanoTime();
            boolean ok = c.isValid(1);
            long ms = (System.nanoTime() - t0) / 1_000_000L;
            check(label + ": isValid(1) is false on a stalled network, in " + ms + " ms", !ok && ms < 3000);
            long t1 = System.nanoTime();
            c.close();   // cancel and drain, then close (#188); the server never got the probe
            System.out.println("  " + label + ": close after the stall took " + (System.nanoTime() - t1) / 1_000_000L + " ms");
            check(label + ": the connection is closed", c.isClosed());
        }
    }

    static void pump(InputStream in, OutputStream out, boolean[] hold, Socket a, Socket b) {
        Thread t = new Thread(() -> {
            byte[] buf = new byte[8192];
            try {
                int r;
                while ((r = in.read(buf)) > 0) {
                    if (hold != null) synchronized (hold) { if (hold[0]) continue; }   // drop: never reaches the server
                    out.write(buf, 0, r);
                    out.flush();
                }
            } catch (Exception e) { /* closed */ }
            try { a.close(); } catch (Exception e) { }
            try { b.close(); } catch (Exception e) { }
        });
        t.setDaemon(true);
        t.start();
    }

    static String one(Connection c, String sql) throws SQLException {
        try (Statement s = c.createStatement(); ResultSet r = s.executeQuery(sql)) { r.next(); return r.getString(1).trim(); }
    }

    static void check(String what, boolean ok) {
        if (ok) { passed++; System.out.println("ok   " + what); }
        else { failed++; System.out.println("FAIL " + what); }
    }
}
