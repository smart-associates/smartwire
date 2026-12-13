package biz.smartassociates.smartwire.jdbc;

import java.math.BigDecimal;
import java.sql.*;
import java.util.*;

/**
 * Live proof of the automatic batch load (default batchLoad=true, from
 * batchLoadThreshold rows). Needs SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER,
 * SMARTWIRE_TEST_PASSWORD; SMARTWIRE_TEST_DB (a database where the user may create tables) and optional
 * SMARTWIRE_BATCH_ROWS (5000; use 1200 on NPS 7.2). Tables SWBATCHAUTO_*,
 * dropped at the end. Per appliance: the same rows go in through the loop
 * (batchLoad=false) and through the automatic path, in a transaction and in
 * auto-commit; the tables are compared row by row; a refused row throws and
 * loads nothing; a batch below the threshold still works. Prints both times.
 */
public class BatchLoadAutoE2E {
    static int failed, passed;
    static final String[] TABLES = {"SWBATCHAUTO_L", "SWBATCHAUTO_F", "SWBATCHAUTO_A", "SWBATCHAUTO_X", "SWBATCHAUTO_S"};
    static final String COLS = "(id INT, v VARCHAR(12), n NUMERIC(12,3), ts TIMESTAMP, b BOOLEAN, d DATE, x BIGINT)";
    static final String INS = " VALUES (?, ?, ?, ?, ?, ?, ?)";

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER"), pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = System.getenv("SMARTWIRE_TEST_DB");
        int rows = Integer.parseInt(Optional.ofNullable(System.getenv("SMARTWIRE_BATCH_ROWS")).orElse("5000"));
        if (hosts == null || user == null || pwd == null || db == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB"); System.exit(2); }
        Properties props = new Properties(); props.setProperty("password", pwd);
        int no = 0;
        for (String h : hosts.split(",")) {
            String label = "appliance " + (++no);
            String base = "jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user;
            long before = ExtBatch.LOADS.get();
            try (Connection loop = DriverManager.getConnection(base + "&batchLoad=false", props);
                 Connection auto = DriverManager.getConnection(base, props)) {
                for (String t : TABLES) exec(loop, "DROP TABLE " + t + " IF EXISTS");
                try {
                    for (String t : new String[]{"SWBATCHAUTO_L", "SWBATCHAUTO_F", "SWBATCHAUTO_A", "SWBATCHAUTO_X", "SWBATCHAUTO_S"})
                        exec(loop, "CREATE TABLE " + t + " " + COLS + " DISTRIBUTE ON RANDOM");
                    long tl = run(loop, "SWBATCHAUTO_L", rows, false);
                    long tf = run(auto, "SWBATCHAUTO_F", rows, false);
                    check(label, "automatic path ran one load (LOADS counter)", ExtBatch.LOADS.get() == before + 1, "" + (ExtBatch.LOADS.get() - before));
                    long ta = run(auto, "SWBATCHAUTO_A", rows, true);
                    System.out.printf("    [%s] %d rows: loop %d ms, automatic (one transaction) %d ms, automatic (auto-commit) %d ms%n", label, rows, tl, tf, ta);
                    compare(label, loop, "SWBATCHAUTO_L", "SWBATCHAUTO_F", rows);
                    compare(label, loop, "SWBATCHAUTO_L", "SWBATCHAUTO_A", rows);
                    refused(label, auto, rows);
                    small(label, auto);
                } finally { for (String t : TABLES) exec(loop, "DROP TABLE " + t + " IF EXISTS"); }
            } catch (Exception e) { fail(label, "unexpected error: " + e); e.printStackTrace(System.out); }
        }
        System.out.println("BatchLoadAutoE2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }

    static void fill(PreparedStatement ps, int i, boolean bad) throws SQLException {
        ps.setInt(1, i);
        if (i % 7 == 0) ps.setNull(2, Types.VARCHAR); else ps.setString(2, bad ? "this text is too long for the column" : "r|" + i + "'\\");
        ps.setBigDecimal(3, new BigDecimal(i).movePointLeft(3));
        ps.setTimestamp(4, Timestamp.valueOf("2024-01-02 03:04:05.123456"));
        ps.setBoolean(5, i % 2 == 0);
        ps.setDate(6, java.sql.Date.valueOf("2020-02-29"));
        ps.setLong(7, i * 1_000_003L);
        ps.addBatch();
    }

    static long run(Connection c, String t, int rows, boolean autocommit) throws Exception {
        c.setAutoCommit(autocommit);
        long t0 = System.nanoTime();
        try (PreparedStatement ps = c.prepareStatement("INSERT INTO " + t + INS)) {
            for (int i = 1; i <= rows; i++) fill(ps, i, false);
            int[] n = ps.executeBatch();
            boolean ones = n.length == rows; for (int v : n) ones &= v == 1;
            check(t, "update counts are " + rows + " x 1", ones, "length " + n.length);
        }
        if (!autocommit) c.commit();
        c.setAutoCommit(true);
        return (System.nanoTime() - t0) / 1_000_000;
    }

    static void compare(String h, Connection c, String a, String b, int rows) throws Exception {
        List<String> x = read(c, a), y = read(c, b);
        check(h, a + " and " + b + " hold the same " + rows + " rows", x.size() == rows && x.equals(y), x.size() + " / " + y.size());
    }

    static List<String> read(Connection c, String t) throws Exception {
        List<String> out = new ArrayList<>();
        try (Statement s = c.createStatement(); ResultSet r = s.executeQuery("SELECT id, v, n, ts, b, d, x FROM " + t + " ORDER BY id")) {
            while (r.next()) out.add(r.getInt(1) + "~" + r.getString(2) + "~" + r.getBigDecimal(3) + "~" + r.getTimestamp(4) + "~" + r.getBoolean(5) + "~" + r.getDate(6) + "~" + r.getLong(7));
        }
        return out;
    }

    /** One too-long VARCHAR in a big batch: BatchUpdateException, and no row of the batch is stored. */
    static void refused(String h, Connection c, int rows) throws Exception {
        c.setAutoCommit(true);
        try (PreparedStatement ps = c.prepareStatement("INSERT INTO SWBATCHAUTO_X" + INS)) {
            for (int i = 1; i <= Math.max(rows, 1100); i++) fill(ps, i, i == 900);
            try { ps.executeBatch(); fail(h, "refused row: executeBatch returned"); }
            catch (BatchUpdateException e) { check(h, "refused row: BatchUpdateException, no silent success", true, ""); }
        }
        try (Statement s = c.createStatement(); ResultSet r = s.executeQuery("SELECT COUNT(*) FROM SWBATCHAUTO_X")) {
            r.next(); check(h, "refused row: nothing stored", r.getInt(1) == 0, "" + r.getInt(1));
        }
    }

    /** Below the threshold, the batch runs the loop and stores its rows. */
    static void small(String h, Connection c) throws Exception {
        long before = ExtBatch.LOADS.get();
        try (PreparedStatement ps = c.prepareStatement("INSERT INTO SWBATCHAUTO_S" + INS)) {
            for (int i = 1; i <= 5; i++) fill(ps, i, false);
            check(h, "small batch: counts", Arrays.equals(ps.executeBatch(), new int[]{1, 1, 1, 1, 1}), "");
        }
        check(h, "small batch: no load was used", ExtBatch.LOADS.get() == before, "");
        try (Statement s = c.createStatement(); ResultSet r = s.executeQuery("SELECT COUNT(*) FROM SWBATCHAUTO_S")) {
            r.next(); check(h, "small batch: 5 rows stored", r.getInt(1) == 5, "" + r.getInt(1));
        }
    }

    static void exec(Connection c, String sql) throws SQLException { try (Statement s = c.createStatement()) { s.execute(sql); } }
    static void check(String h, String what, boolean ok, String got) { if (ok) { passed++; System.out.println("  ok   [" + h + "] " + what); } else fail(h, what + ": " + got); }
    static void fail(String h, String what) { failed++; System.out.println("  FAIL [" + h + "] " + what); }
}
