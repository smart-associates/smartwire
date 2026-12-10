package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.Properties;

/**
 * #828 live check. Needs SMARTWIRE_TEST_HOSTS (comma list), _USER and _PASSWORD.
 * Connection.close() with an open streamed set drains only (no cancel), in
 * auto-commit mode and in a transaction. Small tables only (NPS 7.2 is safe).
 * After each close, a new session must work: the server did not restart (#188).
 */
public class Conn828E2E {
    static int fails;
    static void check(String l, String what, boolean ok) {
        System.out.println((ok ? "PASS " : "FAIL ") + l + ": " + what);
        if (!ok) fails++;
    }

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        int n = 0;
        for (String h : hosts.split(",")) {
            String l = "appliance " + (++n);
            String url = "jdbc:smartwire://" + h + ":5480/SWTEST?user=" + user;
            try (Connection c = DriverManager.getConnection(url, p); Statement s = c.createStatement()) {
                s.execute("DROP TABLE t828c_s IF EXISTS");
                s.execute("DROP TABLE t828c_n IF EXISTS");
                s.execute("CREATE TABLE t828c_s (d INT) DISTRIBUTE ON RANDOM");
                s.execute("INSERT INTO t828c_s SELECT 0 UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4"
                    + " UNION ALL SELECT 5 UNION ALL SELECT 6 UNION ALL SELECT 7 UNION ALL SELECT 8 UNION ALL SELECT 9");
                s.execute("CREATE TABLE t828c_n AS SELECT a.d*100+b.d*10+c.d AS x FROM t828c_s a, t828c_s b, t828c_s c DISTRIBUTE ON RANDOM");
            }
            try {
                for (boolean tx : new boolean[]{false, true}) {
                    String mode = tx ? "in a transaction" : "in auto-commit mode";
                    SQLException err = null;
                    long ms = -1;
                    try {
                        Connection c = DriverManager.getConnection(url, p);
                        if (tx) c.setAutoCommit(false);
                        Statement s = c.createStatement();
                        s.setFetchSize(100);
                        // Review of #833: a row written in the open transaction must not survive the close.
                        if (tx) s.executeUpdate("INSERT INTO t828c_n VALUES (5000)");
                        ResultSet rs = s.executeQuery("SELECT x FROM t828c_n ORDER BY x");
                        int got = 0;
                        while (got < 10 && rs.next()) got++;
                        long t0 = System.nanoTime();
                        c.close();
                        ms = (System.nanoTime() - t0) / 1_000_000;
                    } catch (SQLException e) { err = e; }
                    check(l, "Connection.close with an open stream " + mode + " drains without an error in " + ms + " ms ("
                        + (err == null ? "none" : err.getSQLState() + ": " + err.getMessage()) + ")", err == null && ms >= 0);
                    try (Connection c = DriverManager.getConnection(url, p); Statement s = c.createStatement();
                         ResultSet rs = s.executeQuery("SELECT COUNT(*), SUM(CASE WHEN x = 5000 THEN 1 ELSE 0 END) FROM t828c_n")) {
                        boolean got = rs.next();
                        check(l, "a new session works after the close " + mode + " and the row of the closed transaction is absent (rows "
                            + (got ? rs.getInt(1) : -1) + ", rows 5000: " + (got ? rs.getInt(2) : -1) + ")",
                            got && rs.getInt(1) == 1000 && rs.getInt(2) == 0);
                    }
                }
            } finally {
                try (Connection c = DriverManager.getConnection(url, p); Statement s = c.createStatement()) {
                    s.execute("DROP TABLE t828c_n IF EXISTS");
                    s.execute("DROP TABLE t828c_s IF EXISTS");
                }
            }
        }
        System.out.println(fails == 0 ? "Conn828E2E: ALL PASS" : "Conn828E2E: " + fails + " FAIL");
        if (fails != 0) System.exit(1);
    }
}
