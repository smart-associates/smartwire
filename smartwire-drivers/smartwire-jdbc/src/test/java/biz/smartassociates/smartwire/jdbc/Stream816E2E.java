package biz.smartassociates.smartwire.jdbc;

import java.lang.management.ManagementFactory;
import java.lang.management.MemoryPoolMXBean;
import java.lang.management.MemoryType;
import java.sql.*;
import java.util.Properties;

/**
 * #816 live check. Needs SMARTWIRE_TEST_HOSTS (comma list), _USER and _PASSWORD.
 *
 * Default mode, on every host (small tables only, so NPS 7.2 is safe):
 *   a 1000-row table t816_n; a streamed read of all rows with fetch size 100;
 *   a close after 10 rows, then a new query on the same session; a second
 *   statement while a set is open; getMoreResults after a streamed set.
 *
 * Mode "big" (run it only against NPS 11.2, with java -Xmx64m): reads
 * 1,000,000 rows of a cross join and prints the peak heap.
 */
public class Stream816E2E {
    static int fails;
    static void check(String l, String what, boolean ok) {
        System.out.println((ok ? "PASS " : "FAIL ") + l + ": " + what);
        if (!ok) fails++;
    }

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD"); System.exit(2); }
        boolean big = a.length > 0 && a[0].equals("big");
        boolean cancel = a.length > 0 && a[0].equals("cancel");   // NPS 11.2 only
        Properties p = new Properties();
        p.setProperty("password", pwd);
        int n = 0;
        for (String h : hosts.split(",")) {
            String l = "appliance " + (++n);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/SWTEST?user=" + user, p)) {
                setup(c);
                try {
                    if (big) big(c, l); else if (cancel) cancel(c, l); else small(c, l);
                } finally {
                    try (Statement s = c.createStatement()) {
                        s.execute("DROP TABLE t816_n IF EXISTS");
                        s.execute("DROP TABLE t816_s IF EXISTS");
                    }
                }
            }
        }
        System.out.println(fails == 0 ? "Stream816E2E: ALL PASS" : "Stream816E2E: " + fails + " FAIL");
        if (fails != 0) System.exit(1);
    }

    /** t816_n: x = 0..999 (a cross join of 10 digits three times). */
    static void setup(Connection c) throws SQLException {
        try (Statement s = c.createStatement()) {
            s.execute("DROP TABLE t816_n IF EXISTS");
            s.execute("DROP TABLE t816_s IF EXISTS");
            s.execute("CREATE TABLE t816_s (d INT) DISTRIBUTE ON RANDOM");
            s.execute("INSERT INTO t816_s SELECT 0 UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4"
                + " UNION ALL SELECT 5 UNION ALL SELECT 6 UNION ALL SELECT 7 UNION ALL SELECT 8 UNION ALL SELECT 9");
            s.execute("CREATE TABLE t816_n AS SELECT a.d*100+b.d*10+c.d AS x FROM t816_s a, t816_s b, t816_s c DISTRIBUTE ON RANDOM");
        }
    }

    static void small(Connection c, String l) throws SQLException {
        try (Statement s = c.createStatement()) {
            s.setFetchSize(100);
            long sum = 0; int rows = 0;
            try (ResultSet rs = s.executeQuery("SELECT x FROM t816_n ORDER BY x")) {
                while (rs.next()) { if (rs.getInt(1) != rows) break; sum += rs.getInt(1); rows++; }
            }
            check(l, "a streamed read gives 1000 rows in order (got " + rows + ")", rows == 1000 && sum == 499500);

            ResultSet rs = s.executeQuery("SELECT x FROM t816_n ORDER BY x");
            int got = 0;
            while (got < 10 && rs.next()) got++;
            long t0 = System.nanoTime();
            rs.close();
            long ms = (System.nanoTime() - t0) / 1_000_000;
            check(l, "close after 10 rows (" + ms + " ms)", got == 10 && !c.isClosed());
            try (ResultSet r2 = s.executeQuery("SELECT COUNT(*) FROM t816_n")) {
                check(l, "the next query on the session reads its own answer", r2.next() && r2.getLong(1) == 1000);
            }
            // Inside a transaction: the close reads the rest (no cancel), the transaction stays usable.
            c.setAutoCommit(false);
            ResultSet tx = s.executeQuery("SELECT x FROM t816_n ORDER BY x");
            for (int i = 0; i < 10; i++) tx.next();
            tx.close();
            try (ResultSet r2 = s.executeQuery("SELECT COUNT(*) FROM t816_n")) {
                check(l, "close after 10 rows in a transaction; the transaction goes on", r2.next() && r2.getLong(1) == 1000);
            }
            c.commit();
            c.setAutoCommit(true);

            s.setFetchSize(50);
            ResultSet open = s.executeQuery("SELECT x FROM t816_n ORDER BY x");
            for (int i = 0; i < 10; i++) open.next();
            try (Statement s2 = c.createStatement(); ResultSet r2 = s2.executeQuery("SELECT 'other'")) {
                check(l, "a second statement while a set is open", r2.next() && "other".equals(r2.getString(1)));
            }
            int rest = 10; boolean order = true;
            while (open.next()) { if (open.getInt(1) != rest) order = false; rest++; }
            check(l, "the open set still gives all rows in order (" + rest + ")", order && rest == 1000);
            open.close();

            check(l, "execute of SELECT; SELECT; DELETE", s.execute("SELECT x FROM t816_n ORDER BY x; SELECT 'two'; DELETE FROM t816_s WHERE d > 7"));
            ResultSet r1 = s.getResultSet();
            r1.next();
            check(l, "getMoreResults gives the second set", s.getMoreResults());
            ResultSet r2 = s.getResultSet();
            check(l, "the second set has its row", r2.next() && "two".equals(r2.getString(1)));
            check(l, "then the DELETE count 2", !s.getMoreResults() && s.getUpdateCount() == 2);

            try (ResultSet bad = s.executeQuery("SELECT 1/(x-999) FROM t816_n ORDER BY x")) {
                int k = 0; SQLException err = null;
                try { while (bad.next()) k++; } catch (SQLException e) { err = e; }
                check(l, "an error in the rows throws with a SQLSTATE (" + (err == null ? "none" : err.getSQLState() + " " + err.getMessage()) + ")",
                    err != null && err.getSQLState() != null);
            } catch (SQLException e) {
                check(l, "an error in the rows throws at execute with a SQLSTATE (" + e.getSQLState() + ")", e.getSQLState() != null);
            }
            try (ResultSet r = s.executeQuery("SELECT 1")) { check(l, "the session works after the error", r.next()); }
            try (ResultSet r = s.executeQuery("SELECT * FROM no_such_tab_816")) { check(l, "#817 missing table", false); }
            catch (SQLException e) { check(l, "#817: a missing table gives SQLSTATE 42P01 (" + e.getSQLState() + ")", "42P01".equals(e.getSQLState())); }
        }
    }

    static void cancel(Connection c, String l) throws SQLException {
        try (Statement s = c.createStatement()) {
            s.setFetchSize(1000);
            ResultSet rs = s.executeQuery("SELECT a.x*1000+b.x FROM t816_n a CROSS JOIN t816_n b");
            rs.next();
            s.cancel();
            long rows = 1; SQLException err = null;
            try { while (rs.next()) rows++; } catch (SQLException e) { err = e; }
            check(l, "Statement.cancel() between batches: next() throws 57014 (rows " + rows + ", "
                + (err == null ? "no error" : err.getSQLState() + ": " + err.getMessage()) + ")",
                err != null && "57014".equals(err.getSQLState()) && rows < 1_000_000);
            rs.close();
            try (ResultSet r = s.executeQuery("SELECT 1")) { check(l, "the session works after the cancel", r.next()); }
            // Early close in auto-commit mode of the same 1M-row SELECT: a cancel, then a short drain.
            ResultSet r2 = s.executeQuery("SELECT a.x*1000+b.x FROM t816_n a CROSS JOIN t816_n b");
            for (int i = 0; i < 10; i++) r2.next();
            long t0 = System.nanoTime();
            r2.close();
            System.out.println(l + ": early close of the 1M-row SELECT after 10 rows took " + (System.nanoTime() - t0) / 1_000_000 + " ms");
            try (ResultSet r = s.executeQuery("SELECT 1")) { check(l, "the session works after the early close", r.next()); }
        }
    }

    static void big(Connection c, String l) throws SQLException {
        System.gc();
        for (MemoryPoolMXBean m : ManagementFactory.getMemoryPoolMXBeans()) m.resetPeakUsage();
        long rows = 0, sum = 0, t0 = System.nanoTime();
        try (Statement s = c.createStatement()) {
            s.setFetchSize(1000);
            try (ResultSet rs = s.executeQuery("SELECT a.x*1000+b.x FROM t816_n a CROSS JOIN t816_n b")) {
                while (rs.next()) { rows++; sum += rs.getLong(1); }
            }
        }
        long peak = 0;
        for (MemoryPoolMXBean m : ManagementFactory.getMemoryPoolMXBeans())
            if (m.getType() == MemoryType.HEAP) peak += m.getPeakUsage().getUsed();
        long want = 999_999L * 1_000_000L / 2;
        System.out.println(l + ": 1,000,000 rows in " + (System.nanoTime() - t0) / 1_000_000 + " ms, max heap "
            + (Runtime.getRuntime().maxMemory() >> 20) + " MB, peak heap used " + (peak >> 20) + " MB");
        check(l, "1,000,000 rows read (" + rows + ")", rows == 1_000_000 && sum == want);
    }
}
