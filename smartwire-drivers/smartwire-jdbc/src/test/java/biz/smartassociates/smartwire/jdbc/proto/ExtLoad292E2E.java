package biz.smartassociates.smartwire.jdbc.proto;

import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.*;
import java.util.Arrays;
import java.util.List;
import java.util.Optional;
import java.util.Properties;

/**
 * Live proof for #292 (JDBC): a failed local-file load keeps the session.
 * The driver answers with the fixed 12-byte EXTAB_SOCK_ERROR frame, the
 * server answers with "Transaction rolled back by client", and the same
 * connection runs the next query. No row is stored.
 *
 * Cases (SMARTWIRE_292_CASES, comma-separated, default all):
 *   missing  the local file does not exist
 *   refused  localDataDir refuses the path
 *   midfile  a read error after the first DATA block (a test hook fails the read)
 *   tx       a missing file in a manual transaction: the error, then rollback()
 *
 *   SMARTWIRE_TEST_HOSTS     comma-separated appliances
 *   SMARTWIRE_TEST_USER      NPS user
 *   SMARTWIRE_TEST_PASSWORD  password
 *   SMARTWIRE_TEST_DB        a database where the user may CREATE TABLE (default SWTEST)
 *
 * Table SW292_T, dropped at the end. Exit: 0 all passed, 1 a check failed, 2 a variable is missing.
 */
public class ExtLoad292E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        List<String> cases = Arrays.asList(Optional.ofNullable(System.getenv("SMARTWIRE_292_CASES"))
            .orElse("missing,refused,midfile,tx").split(","));
        if (hosts == null || user == null || pwd == null) {
            System.out.println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD");
            System.exit(2);
        }
        Path dir = Files.createTempDirectory("jd292e");
        Path root = Files.createDirectories(dir.resolve("root"));
        int n = 0;
        try {
            for (String h : hosts.split(",")) {
                String label = "appliance " + (++n);   // never a lab host name in the output
                String url = "jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user;
                Properties p = new Properties();
                p.setProperty("password", pwd);
                try (Connection c = DriverManager.getConnection(url, p)) {
                    exec(c, "DROP TABLE SW292_T IF EXISTS");
                    exec(c, "CREATE TABLE SW292_T (id INT)");
                    try {
                        if (cases.contains("missing"))
                            loadFails(label, "missing", c, dir.resolve("jd292_missing.dat").toString(), "No such file");
                        if (cases.contains("midfile")) midFile(label, c, dir);
                        if (cases.contains("tx")) inTransaction(label, c, dir);
                    } finally {
                        if (!c.getAutoCommit()) { try { c.rollback(); } catch (SQLException e) { /* best effort */ } c.setAutoCommit(true); }
                    }
                } catch (Exception e) {
                    fail(label, "connection or unexpected error: " + e);
                    e.printStackTrace(System.out);
                }
                if (cases.contains("refused")) {
                    Properties q = new Properties();
                    q.setProperty("password", pwd);
                    q.setProperty("localDataDir", root.toString());
                    Path outside = dir.resolve("jd292_outside.dat");
                    Files.write(outside, "7\n".getBytes(StandardCharsets.US_ASCII));
                    try (Connection c = DriverManager.getConnection(url, q)) {
                        loadFails(label, "refused", c, outside.toString(), "outside the configured localDataDir");
                    } catch (Exception e) {
                        fail(label, "refused: unexpected error: " + e);
                        e.printStackTrace(System.out);
                    }
                }
                try (Connection c = DriverManager.getConnection(url, p)) {
                    exec(c, "DROP TABLE SW292_T IF EXISTS");
                }
            }
        } finally {
            try (var s = Files.walk(dir)) { s.sorted(java.util.Comparator.reverseOrder()).forEach(x -> x.toFile().delete()); }
        }
        System.out.println("ExtLoad292E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }

    static String loadSql(String file) {
        return "INSERT INTO SW292_T SELECT * FROM EXTERNAL '" + file
            + "' (id INT) USING (REMOTESOURCE 'jdbc' DELIMITER '|' LOGDIR '" + System.getProperty("java.io.tmpdir") + "')";
    }

    /** One failed load: the error has both texts, the session stays, nothing is stored. */
    static void loadFails(String h, String what, Connection c, String file, String localText) throws Exception {
        long t0 = System.nanoTime();
        try (Statement s = c.createStatement()) {
            s.execute(loadSql(file));
            fail(h, what + ": the load did not fail");
            return;
        } catch (SQLException e) {
            String m = String.valueOf(e.getMessage());
            System.out.println("  [" + h + "] " + what + ": " + m.replace(file, "<file>") + " (" + (System.nanoTime() - t0) / 1_000_000 + " ms)");
            ok(h, what + ": the error has the local reason", m.contains(localText), m);
            ok(h, what + ": the error has the server text", m.toLowerCase().contains("rolled back"), m);
        }
        ok(h, what + ": the connection stays open", !c.isClosed(), "closed");
        // In a manual transaction the next statement gives 25P02 (#140): inTransaction checks it.
        if (!c.getAutoCommit()) return;
        try {
            ok(h, what + ": the same session runs the next query", one(c, "SELECT 292") == 292, "wrong value");
            ok(h, what + ": no row is stored", one(c, "SELECT COUNT(*) FROM SW292_T") == 0, "rows stored");
        } catch (SQLException e) {
            fail(h, what + ": the next query failed: " + e.getMessage());
        }
    }

    /** A read error after the first DATA block (8 MiB on live NPS). */
    static void midFile(String h, Connection c, Path dir) throws Exception {
        Path f = dir.resolve("jd292_mid.dat");
        byte[] row = "1\n".getBytes(StandardCharsets.US_ASCII);
        try (var o = new java.io.BufferedOutputStream(Files.newOutputStream(f))) {
            for (int i = 0; i < (12 << 20) / row.length; i++) o.write(row);
        }
        final long limit = 8L << 20;
        WireConnection.extTestLoadIn = in -> new InputStream() {
            long total;
            @Override public int read() throws IOException { throw new IOException("unused"); }
            @Override public int read(byte[] b, int off, int len) throws IOException {
                if (total >= limit) throw new IOException("Input/output error (#292 test hook)");
                int r = in.read(b, off, (int) Math.min(len, limit - total));
                if (r > 0) total += r;
                return r;
            }
            @Override public void close() throws IOException { in.close(); }
        };
        try {
            loadFails(h, "midfile", c, f.toString(), "Input/output error");
        } finally {
            WireConnection.extTestLoadIn = null;
        }
    }

    /** In a manual transaction: the failed load fails the transaction; rollback() ends it; the row before it is gone. */
    static void inTransaction(String h, Connection c, Path dir) throws Exception {
        c.setAutoCommit(false);
        exec(c, "INSERT INTO SW292_T VALUES (5)");
        loadFails(h, "tx", c, dir.resolve("jd292_txmissing.dat").toString(), "No such file");
        try {
            exec(c, "INSERT INTO SW292_T VALUES (6)");
            fail(h, "tx: a statement after the failed load must give 25P02");
        } catch (SQLException e) {
            ok(h, "tx: a statement after the failed load gives 25P02", "25P02".equals(e.getSQLState()), e.getSQLState() + " " + e.getMessage());
        }
        c.rollback();
        c.setAutoCommit(true);
        ok(h, "tx: after rollback() no row of the transaction is stored", one(c, "SELECT COUNT(*) FROM SW292_T") == 0, "rows stored");
    }

    static void exec(Connection c, String sql) throws SQLException { try (Statement s = c.createStatement()) { s.execute(sql); } }
    static long one(Connection c, String sql) throws SQLException {
        try (Statement s = c.createStatement(); ResultSet r = s.executeQuery(sql)) { r.next(); return r.getLong(1); }
    }
    static void ok(String h, String what, boolean cond, String detail) {
        if (cond) { passed++; System.out.println("ok   [" + h + "] " + what); }
        else fail(h, what + ": " + detail);
    }
    static void fail(String h, String what) { failed++; System.out.println("FAIL [" + h + "] " + what); }
}
