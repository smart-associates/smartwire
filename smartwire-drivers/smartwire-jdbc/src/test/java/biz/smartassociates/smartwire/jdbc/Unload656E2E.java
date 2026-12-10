package biz.smartassociates.smartwire.jdbc;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.Properties;

/**
 * #656 live: an unload to an existing local file fails with a clear error and
 * leaves the file unchanged; unloadOverwrite=true replaces it; the session
 * stays usable after the refusal. Tables T656J_* in the test database
 * (SMARTWIRE_TEST_DATABASE, a scratch database), dropped at the end.
 */
public class Unload656E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = System.getenv("SMARTWIRE_TEST_DATABASE");
        if (hosts == null || user == null || pwd == null || db == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD, _DATABASE"); System.exit(2); }
        int n = 0;
        for (String h : hosts.split(",")) {
            String l = "appliance " + (++n);
            Path dir = Files.createTempDirectory("sw656e2e-");
            Path f = dir.resolve("t656j.dat");
            for (boolean ow : new boolean[]{false, true}) {
                Properties p = new Properties();
                p.setProperty("password", pwd);
                p.setProperty("unloadOverwrite", Boolean.toString(ow));
                try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user, p);
                     Statement s = c.createStatement()) {
                    try { s.execute("DROP TABLE T656J_SRC"); } catch (SQLException ignore) { }
                    try { s.execute("DROP TABLE T656J_DST"); } catch (SQLException ignore) { }
                    s.execute("CREATE TABLE T656J_SRC (ID INT)");
                    s.execute("INSERT INTO T656J_SRC VALUES (42)");
                    String sql = "CREATE EXTERNAL TABLE '" + f + "' USING (REMOTESOURCE 'jdbc' DELIMITER '|') AS SELECT * FROM T656J_SRC";
                    Files.write(f, "OLD\n".getBytes(StandardCharsets.UTF_8));
                    String err = null;
                    try { s.execute(sql); } catch (SQLException e) { err = e.getMessage(); }
                    String body = new String(Files.readAllBytes(f), StandardCharsets.UTF_8);
                    if (!ow) {
                        check(l + ": existing file refused", err != null && err.contains(f.toString()) && err.contains("unloadOverwrite"), err);
                        check(l + ": existing file unchanged", body.equals("OLD\n"), body);
                        try (ResultSet r = s.executeQuery("SELECT 7")) { r.next(); check(l + ": session usable after refusal", r.getInt(1) == 7, ""); }
                        // #656 review: a FIFO with no reader fails in about 5 s and keeps the session.
                        Path fifo = dir.resolve("t656j.fifo");
                        new ProcessBuilder("mkfifo", fifo.toString()).inheritIO().start().waitFor();
                        err = null;
                        long t0 = System.nanoTime();
                        try { s.execute("CREATE EXTERNAL TABLE '" + fifo + "' USING (REMOTESOURCE 'jdbc' DELIMITER '|') AS SELECT * FROM T656J_SRC"); }
                        catch (SQLException e) { err = e.getMessage(); }
                        long ms = (System.nanoTime() - t0) / 1_000_000;
                        check(l + ": FIFO with no reader refused in " + ms + " ms", err != null && err.contains("has no reader") && ms < 30000, err);
                        try (ResultSet r = s.executeQuery("SELECT 8")) { r.next(); check(l + ": session usable after the FIFO refusal", r.getInt(1) == 8, ""); }
                        Files.delete(fifo);
                        Files.delete(f);
                        err = null;
                        try { s.execute(sql); } catch (SQLException e) { err = e.getMessage(); }
                        body = new String(Files.readAllBytes(f), StandardCharsets.UTF_8);
                        check(l + ": new file written", err == null && body.trim().equals("42"), err + " / " + body);
                        // Load log: the first load creates it; a second load must not touch it.
                        Path logDir = Files.createDirectory(dir.resolve("logs"));
                        s.execute("CREATE TABLE T656J_DST (ID INT)");
                        String load = "INSERT INTO T656J_DST SELECT * FROM EXTERNAL '" + f + "' (ID INT) USING (REMOTESOURCE 'jdbc' DELIMITER '|' LOGDIR '" + logDir + "')";
                        s.execute(load);
                        Path log = null;
                        try (var ls = Files.list(logDir)) { log = ls.filter(x -> x.toString().endsWith(".nzlog")).findFirst().orElse(null); }
                        check(l + ": first load writes a new log", log != null, String.valueOf(log));
                        if (log != null) {
                            Files.write(log, "OLD LOG\n".getBytes(StandardCharsets.UTF_8));
                            s.clearWarnings();
                            err = null;
                            try { s.execute(load); } catch (SQLException e) { err = e.getMessage(); }
                            check(l + ": second load succeeds", err == null, err);
                            String lb = new String(Files.readAllBytes(log), StandardCharsets.UTF_8);
                            check(l + ": existing log unchanged", lb.equals("OLD LOG\n"), lb);
                            java.sql.SQLWarning wn = s.getWarnings();
                            String all = "";
                            for (; wn != null; wn = wn.getNextWarning()) all += wn.getMessage() + " | ";
                            Path log2 = Path.of(log + ".2");
                            check(l + ": second log written under the new name", Files.size(log2) > 0, "" + Files.exists(log2));
                            check(l + ": warning names the new log file", all.contains(log2.toString()), all);
                            try (ResultSet r = s.executeQuery("SELECT COUNT(*) FROM T656J_DST")) { r.next(); check(l + ": two loads, two rows", r.getInt(1) == 2, "" + r.getInt(1)); }
                        }
                        s.execute("DROP TABLE T656J_DST");
                        try (var ls = Files.list(logDir)) { ls.forEach(x -> x.toFile().delete()); }
                        Files.delete(logDir);
                    } else {
                        check(l + ": unloadOverwrite=true replaces", err == null && body.trim().equals("42"), err + " / " + body);
                    }
                    s.execute("DROP TABLE T656J_SRC");
                }
            }
            // #656: unloadTimestamp=true writes a taken name to NAME.YYYYMMDD-HHMMSS.
            {
                Properties p = new Properties();
                p.setProperty("password", pwd);
                p.setProperty("unloadTimestamp", "true");
                try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user, p);
                     Statement s = c.createStatement()) {
                    try { s.execute("DROP TABLE T656J_SRC"); } catch (SQLException ignore) { }
                    s.execute("CREATE TABLE T656J_SRC (ID INT)");
                    s.execute("INSERT INTO T656J_SRC VALUES (42)");
                    Files.write(f, "OLD\n".getBytes(StandardCharsets.UTF_8));
                    String err = null;
                    try { s.execute("CREATE EXTERNAL TABLE '" + f + "' USING (REMOTESOURCE 'jdbc' DELIMITER '|') AS SELECT * FROM T656J_SRC"); }
                    catch (SQLException e) { err = e.getMessage(); }
                    Path ts = null;
                    try (var ls = Files.list(dir)) { ts = ls.filter(x -> x.getFileName().toString().matches("t656j\\.dat\\.\\d{8}-\\d{6}")).findFirst().orElse(null); }
                    String all = "";
                    for (java.sql.SQLWarning wn = s.getWarnings(); wn != null; wn = wn.getNextWarning()) all += wn.getMessage() + " | ";
                    check(l + ": unloadTimestamp writes NAME.YYYYMMDD-HHMMSS", err == null && ts != null
                        && new String(Files.readAllBytes(ts), StandardCharsets.UTF_8).trim().equals("42"), err + " / " + ts);
                    check(l + ": unloadTimestamp leaves the old file", new String(Files.readAllBytes(f), StandardCharsets.UTF_8).equals("OLD\n"), "changed");
                    check(l + ": unloadTimestamp warning names the new file", ts != null && all.contains(ts.toString()), all);
                    s.execute("DROP TABLE T656J_SRC");
                    if (ts != null) Files.delete(ts);
                }
            }
            Files.deleteIfExists(f); Files.deleteIfExists(dir);
        }
        System.out.println((failed == 0 ? "[OK]" : "[FAIL]") + " Unload656E2E: " + passed + " passed, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }

    static void check(String what, boolean ok, String got) {
        if (ok) { passed++; System.out.println("ok   " + what); }
        else { failed++; System.out.println("FAIL " + what + ": " + got); }
    }
}
