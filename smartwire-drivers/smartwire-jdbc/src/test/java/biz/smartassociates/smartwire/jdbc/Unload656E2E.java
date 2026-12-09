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
 * stays usable after the refusal. Table T656J_SRC in SWTEST, dropped at the end.
 */
public class Unload656E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD"); System.exit(2); }
        int n = 0;
        for (String h : hosts.split(",")) {
            String l = "appliance " + (++n);
            Path dir = Files.createTempDirectory("sw656e2e-");
            Path f = dir.resolve("t656j.dat");
            for (boolean ow : new boolean[]{false, true}) {
                Properties p = new Properties();
                p.setProperty("password", pwd);
                p.setProperty("unloadOverwrite", Boolean.toString(ow));
                try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/SWTEST?user=" + user, p);
                     Statement s = c.createStatement()) {
                    try { s.execute("DROP TABLE T656J_SRC"); } catch (SQLException ignore) { }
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
                        Files.delete(f);
                        err = null;
                        try { s.execute(sql); } catch (SQLException e) { err = e.getMessage(); }
                        body = new String(Files.readAllBytes(f), StandardCharsets.UTF_8);
                        check(l + ": new file written", err == null && body.trim().equals("42"), err + " / " + body);
                    } else {
                        check(l + ": unloadOverwrite=true replaces", err == null && body.trim().equals("42"), err + " / " + body);
                    }
                    s.execute("DROP TABLE T656J_SRC");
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
