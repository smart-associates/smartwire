package biz.smartassociates.smartwire.jdbc;

import java.math.BigDecimal;
import java.sql.*;
import java.util.ArrayList;
import java.util.List;
import java.util.Optional;
import java.util.Properties;

/**
 * Live proof for #184, the opt-in batch fast path (batchExternalTable=true).
 *
 *   SMARTWIRE_TEST_HOSTS     comma-separated appliances
 *   SMARTWIRE_TEST_USER      NPS user
 *   SMARTWIRE_TEST_PASSWORD  password
 *   SMARTWIRE_TEST_DB        a database where the user may CREATE TABLE (default SWTEST)
 *   SMARTWIRE_TEST_BENCH     1 = also time 200 and 10 000 rows, loop against fast path
 *
 * Per appliance: the type matrix goes in through the #138 loop (property
 * off) and through the fast path, and every row is read back and compared
 * value by value, also with the bound Java value. Then: a column subset with
 * a DEFAULT, all-or-nothing on a bad row, manual commit and rollback, a
 * failed load in a transaction (25P02), and a query timeout while the load
 * waits for a lock (the #188 cancel and drain). Tables SW184_*, dropped at the
 * end. Exit: 0 all passed, 1 a check failed, 2 a variable is missing.
 */
public class Batch184E2E {
    static int failed, passed;
    static String base;
    static final Properties props = new Properties();

    static final String COLS = "id INT, c CHAR(5), v VARCHAR(30), nc NCHAR(5), nv NVARCHAR(30), n NUMERIC(12,3), b BOOLEAN,"
        + " d DATE, t TIME, ts TIMESTAMP, i8 BIGINT, f REAL, dd DOUBLE PRECISION, i1 BYTEINT, i2 SMALLINT, i4 INTEGER";
    static final String INS = "INSERT INTO %s VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)";
    static final String[] TABLES = {"SW184_L", "SW184_F", "SW184_S", "SW184_A", "SW184_X", "SW184_BL", "SW184_BF"};

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) {
            System.out.println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD");
            System.exit(2);
        }
        props.setProperty("password", pwd);
        int hostNo = 0;
        for (String h : hosts.split(",")) {
            String label = "appliance " + (++hostNo);   // never a lab host name in the output
            base = "jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user;
            try (Connection loop = DriverManager.getConnection(base, props);
                 Connection fast = DriverManager.getConnection(base + "&batchExternalTable=true", props)) {
                for (String t : TABLES) exec(loop, "DROP TABLE " + t + " IF EXISTS");
                try {
                    matrix(label, loop, fast);
                    nfc(label, loop, fast);
                    subset(label, loop, fast);
                    allOrNothing(label, fast);
                    transactions(label, fast);
                    timeout(label, fast, loop);
                    if ("1".equals(System.getenv("SMARTWIRE_TEST_BENCH"))) bench(label, loop, fast);
                } finally {
                    for (String t : TABLES) exec(loop, "DROP TABLE " + t + " IF EXISTS");
                }
            } catch (Exception e) {
                fail(label, "connection or unexpected error: " + e);
                e.printStackTrace(System.out);
            }
        }
        System.out.println("Batch184E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }

    // ---- the type matrix ----------------------------------------------------

    static Object[] row(int id) {
        Object[] r = new Object[16];
        r[0] = id;
        return r;
    }

    static List<Object[]> matrixRows() {
        List<Object[]> rows = new ArrayList<>();
        // 1: every column set to an ordinary value.
        rows.add(new Object[]{1, "ab", "plain", "xy", "plain", new BigDecimal("-12.345"), true, Date.valueOf("2024-02-29"),
            Time.valueOf("23:59:59"), Timestamp.valueOf("2024-02-29 23:59:59.123456"), Long.MAX_VALUE, 3.4028235E38f,
            4.9E-324, (byte) -128, (short) 32767, Integer.MIN_VALUE});
        // 2: every column NULL.
        rows.add(row(2));
        // 3: empty strings (not NULL).
        Object[] r = row(3); r[1] = ""; r[2] = ""; r[3] = ""; r[4] = ""; rows.add(r);
        // 4-9: the NULL token as text, in several cases and with blanks.
        String[] nulls = {"NULL", "null", "Null", " NULL", "NULL ", "\\NULL"};
        for (int i = 0; i < nulls.length; i++) { r = row(4 + i); r[2] = nulls[i]; r[4] = nulls[i]; rows.add(r); }
        // 10: delimiter, escape, CR, LF, CRLF.
        r = row(10); r[2] = "a|b\\c"; r[4] = "l1\nl2\rx\r\n|\\"; rows.add(r);
        // 11: tab, 0x01, 0x1F, DEL.
        r = row(11); r[2] = "t\tx\u0001\u001f\u007f"; r[4] = "t\tx\u0001\u001f\u007f"; rows.add(r);
        // 12: LATIN9 in CHAR/VARCHAR; the same in NCHAR/NVARCHAR.
        r = row(12); r[1] = "\u20ac\u00e9"; r[2] = "\u20ac\u00e9\u0160\u017e\u0152\u00ff \u00a0"; r[3] = "\u20ac\u00e9";
        r[4] = "\u20ac\u00e9\u0160\u017e\u0152\u00ff"; rows.add(r);
        // 13: non-BMP and CJK in NCHAR/NVARCHAR.
        r = row(13); r[3] = "\ud83d\ude00\u4e2d"; r[4] = "x\ud83d\ude00y\ud834\udd1e\u4e2d\u6587"; rows.add(r);
        // 14: precomposed e-acute and a Hangul syllable in NVARCHAR (text not in NFC: see nfc()).
        r = row(14); r[4] = "\u00e9\uac00"; rows.add(r);
        // 15: C1 control characters (LATIN9 0x80, 0x9F) in VARCHAR and NVARCHAR.
        r = row(15); r[2] = "\u0080\u009f"; r[4] = "\u0080\u009f"; rows.add(r);
        // 16-22: NUMERIC.
        String[] nums = {"0.001", "999999999.999", "-999999999.999", "0", "1E+3", "1.50000", "-0.5"};
        for (int i = 0; i < nums.length; i++) { r = row(16 + i); r[5] = new BigDecimal(nums[i]); rows.add(r); }
        r = row(23); r[5] = 42L; rows.add(r);
        // 24-26: booleans, dates, times.
        r = row(24); r[6] = false; r[7] = Date.valueOf("0001-01-01"); r[8] = Time.valueOf("00:00:00");
        r[9] = Timestamp.valueOf("0001-01-01 00:00:00"); rows.add(r);
        r = row(25); r[7] = Date.valueOf("9999-12-31"); r[8] = Time.valueOf("12:00:00");
        r[9] = Timestamp.valueOf("9999-12-31 23:59:59.999999"); rows.add(r);
        r = row(26); r[9] = Timestamp.valueOf("2000-01-01 00:00:00.000001"); rows.add(r);
        // 27-29: integer limits.
        r = row(27); r[10] = Long.MIN_VALUE; r[13] = (byte) 127; r[14] = (short) -32768; r[15] = Integer.MAX_VALUE; rows.add(r);
        r = row(28); r[10] = 0L; r[13] = (byte) 0; r[14] = (short) 0; r[15] = 0; rows.add(r);
        r = row(29); r[10] = new java.math.BigInteger("-1"); rows.add(r);
        // 30-37: REAL and DOUBLE round trips.
        float[] fs = {Float.MAX_VALUE, Float.MIN_VALUE, 0.1f, -0.0f, 1.17549435E-38f, -123.456f, 16777217f, 1e-10f};
        double[] ds = {Double.MAX_VALUE, Double.MIN_VALUE, 0.1, -0.0, 1.0 / 3.0, 1e-300, -2.2250738585072014E-308, 123456789.123456789};
        for (int i = 0; i < fs.length; i++) { r = row(30 + i); r[11] = fs[i]; r[12] = ds[i]; rows.add(r); }
        // 38: Float in a DOUBLE column; Short in REAL; Integer in DOUBLE.
        r = row(38); r[11] = (short) 7; r[12] = 0.1f; rows.add(r);
        r = row(39); r[12] = Integer.MIN_VALUE; rows.add(r);
        // 40: CHAR padding and a full-length value.
        r = row(40); r[1] = "abcde"; r[2] = "123456789012345678901234567890"; r[3] = "\u00e9\u00e9\u00e9\u00e9\u00e9"; rows.add(r);
        // 41: leading and trailing blanks.
        r = row(41); r[1] = " a "; r[2] = "  two  "; r[3] = " b "; r[4] = "  two  "; rows.add(r);
        // 42-44: S3 (review of #278): extreme Floats in the DOUBLE column; both paths store the exact float.
        r = row(42); r[12] = Float.MAX_VALUE; rows.add(r);
        r = row(43); r[12] = Float.MIN_VALUE; rows.add(r);
        r = row(44); r[12] = -Float.MIN_NORMAL; rows.add(r);
        return rows;
    }

    static final String READ = "SELECT id, c, v, LENGTH(v), v IS NULL, nc, nv, LENGTH(nv), nv IS NULL, n, b, d, t, ts, i8,"
        + " f, dd, i1, i2, i4 FROM %s ORDER BY id";

    static void matrix(String h, Connection loop, Connection fast) throws Exception {
        exec(loop, "CREATE TABLE SW184_L (" + COLS + ") DISTRIBUTE ON RANDOM");
        exec(loop, "CREATE TABLE SW184_F (" + COLS + ") DISTRIBUTE ON RANDOM");
        List<Object[]> rows = matrixRows();
        // The loop, one row per batch, so a row the loop itself refuses is
        // known (it is then compared with the bound value only).
        java.util.Set<String> loopRefused = new java.util.TreeSet<>();
        for (Object[] r : rows) {
            try { batch(loop, String.format(INS, "SW184_L"), java.util.Collections.singletonList(r)); }
            catch (BatchUpdateException e) {
                loopRefused.add(String.valueOf(r[0]));
                System.out.println("    [" + h + "] the LOOP refuses row id " + r[0] + ": " + e.getMessage());
            }
        }
        long before = ExtBatch.LOADS.get();
        int[] nf = batch(fast, String.format(INS, "SW184_F"), rows);
        check(h, "matrix: the fast path ran (one load)", ExtBatch.LOADS.get() == before + 1, "loads " + (ExtBatch.LOADS.get() - before));
        check(h, "matrix: update count 1 per row", all1(nf, rows.size()), java.util.Arrays.toString(nf));
        List<String[]> l = read(loop, String.format(READ, "SW184_L")), f = read(loop, String.format(READ, "SW184_F"));
        f.removeIf(r -> loopRefused.contains(r[0]));
        check(h, "matrix: same row count (" + l.size() + " rows the loop takes)", l.size() == f.size() && l.size() == rows.size() - loopRefused.size(), l.size() + " / " + f.size());
        int diffs = 0;
        for (int i = 0; i < Math.min(l.size(), f.size()); i++)
            for (int k = 0; k < l.get(i).length; k++)
                if (!eq(l.get(i)[k], f.get(i)[k])) {
                    diffs++;
                    fail(h, "matrix: row id " + l.get(i)[0] + " column " + (k + 1) + " differs: loop " + show(l.get(i)[k]) + " fast " + show(f.get(i)[k]));
                }
        check(h, "matrix: every value of the fast path equals the loop (" + l.size() + " rows x " + (l.isEmpty() ? 0 : l.get(0).length) + " values)", diffs == 0, diffs + " differences");
        // Against the bound Java values, so a loop defect cannot hide a fast-path one.
        try (Statement st = loop.createStatement(); ResultSet rs = st.executeQuery("SELECT * FROM SW184_F ORDER BY id")) {
            int i = 0, bad = 0;
            while (rs.next()) {
                Object[] want = rows.get(i++);
                for (int k = 0; k < want.length; k++) {
                    String got = rs.getString(k + 1);
                    if (!bound(want[k], got, k)) { bad++; fail(h, "matrix: row id " + want[0] + " column " + (k + 1) + ": bound " + show(String.valueOf(want[k])) + " read " + show(got)); }
                }
            }
            check(h, "matrix: every fast-path value equals the bound Java value", bad == 0, bad + " differences");
        }
    }

    /** The read-back text against the bound value; CHAR pads with blanks. */
    static boolean bound(Object want, String got, int col) {
        if (want == null) return got == null;
        if (got == null) return false;
        if (col == 1) return got.equals(String.format("%-5s", want));   // CHAR(5) reads back padded
        // NCHAR(5) reads back without the trailing blanks (both paths, live); compare without them.
        if (col == 3) return got.replaceAll(" +$", "").equals(want.toString().replaceAll(" +$", ""));
        if (want instanceof BigDecimal) return new BigDecimal(got).compareTo((BigDecimal) want) == 0;
        // == (not compare): NPS stores -0.0 as 0 on both paths (live).
        // S3: a Float in DOUBLE PRECISION is the text the loop sends (#268: the exact double when it cannot stay bare).
        if (want instanceof Float) return col == 12 ? Double.parseDouble(got) == Double.parseDouble(SmartWirePreparedStatement.floatNumberText((Float) want))
            : Float.parseFloat(got) == (Float) want;
        if (want instanceof Double) return Double.parseDouble(got) == (Double) want;
        if (want instanceof Short || want instanceof Integer) {
            if (col == 11 || col == 12) return Double.parseDouble(got) == ((Number) want).doubleValue();
            if (col == 5) return new BigDecimal(got).compareTo(new BigDecimal(want.toString())) == 0;
        }
        if (want instanceof Long && col == 5) return new BigDecimal(got).compareTo(new BigDecimal(want.toString())) == 0;
        if (want instanceof Boolean) return got.equalsIgnoreCase(want.toString()) || got.equals((Boolean) want ? "t" : "f");
        if (want instanceof Timestamp) return Timestamp.valueOf(got).equals(want);
        return got.equals(want.toString());
    }

    // ---- column subset, all-or-nothing, transactions, timeout -----------------

    /** Text not in NFC: NPS refuses it on both paths, so the fast path gives the batch to the loop and its error. */
    static void nfc(String h, Connection loop, Connection fast) throws Exception {
        String sql = String.format(INS, "SW184_F");
        Object[] r = row(900); r[4] = "e\u0301";
        String le = null, fe = null;
        try { batch(loop, sql, java.util.Collections.singletonList(r)); } catch (BatchUpdateException e) { le = e.getMessage(); }
        long before = ExtBatch.LOADS.get();
        try { batch(fast, sql, java.util.Collections.singletonList(r)); } catch (BatchUpdateException e) { fe = e.getMessage(); }
        check(h, "NFC: both paths refuse the text with the same loop error, no load ran",
            le != null && le.equals(fe) && ExtBatch.LOADS.get() == before, le + " / " + fe);
    }

    static void subset(String h, Connection loop, Connection fast) throws Exception {
        exec(loop, "CREATE TABLE SW184_S (a INT, b VARCHAR(10) DEFAULT 'dflt', c INT, d NVARCHAR(5)) DISTRIBUTE ON RANDOM");
        List<Object[]> rows = new ArrayList<>();
        rows.add(new Object[]{10, 1, "x"}); rows.add(new Object[]{20, 2, null});
        String sql = "INSERT INTO sw184_s (\"C\", a, D) VALUES (?, ?, ?)";
        long before = ExtBatch.LOADS.get();
        batch(fast, sql, rows);
        check(h, "subset: the fast path ran", ExtBatch.LOADS.get() == before + 1, "");
        batch(loop, sql, java.util.Collections.singletonList(new Object[]{30, 3, "y"}));
        List<String[]> got = read(loop, "SELECT a, b, c, d FROM SW184_S ORDER BY a");
        check(h, "subset: columns mapped by name, the DEFAULT applied, as the loop",
            got.size() == 3 && String.join(",", nz(got.get(0))).equals("1,dflt,10,x")
                && String.join(",", nz(got.get(1))).equals("2,dflt,20,<null>")
                && String.join(",", nz(got.get(2))).equals("3,dflt,30,y"), dump(got));
    }

    static void allOrNothing(String h, Connection fast) throws Exception {
        exec(fast, "CREATE TABLE SW184_A (a INT, v VARCHAR(3)) DISTRIBUTE ON RANDOM");
        List<Object[]> rows = new ArrayList<>();
        for (int i = 0; i < 50; i++) rows.add(new Object[]{i, i == 37 ? "toolong" : "ok"});
        long before = ExtBatch.LOADS.get();
        try {
            batch(fast, "INSERT INTO SW184_A VALUES (?, ?)", rows);
            fail(h, "all-or-nothing: a too-long value did not fail the batch");
        } catch (BatchUpdateException e) {
            check(h, "all-or-nothing: BatchUpdateException with no counts and the .nzlog reason",
                e.getUpdateCounts().length == 0 && e.getMessage().contains("none of the 50 rows") && e.getMessage().contains("rejected: "),
                e.getMessage());
            System.out.println("    [" + h + "] message: " + e.getMessage());
        }
        check(h, "all-or-nothing: no load counted", ExtBatch.LOADS.get() == before, "");
        // The README claim: the loop refuses the same too-long value (no silent cut), after the rows before it.
        try (Connection loop = DriverManager.getConnection(base, props)) {
            try {
                batch(loop, "INSERT INTO SW184_A VALUES (?, ?)", rows);
                fail(h, "all-or-nothing: the loop took the too-long value");
            } catch (BatchUpdateException e) {
                check(h, "all-or-nothing: the loop stops at row 38 with 37 rows committed",
                    e.getUpdateCounts().length == 37 && count(loop, "SW184_A") == 37, e.getMessage());
            }
            exec(loop, "TRUNCATE TABLE SW184_A");
        }
        check(h, "all-or-nothing: nothing was loaded", count(fast, "SW184_A") == 0, "");
        check(h, "all-or-nothing: the session works", count(fast, "SW184_A") == 0 && !fast.isClosed(), "");
        // 10 000 rows with the bad row first: the server aborts while the driver
        // still sends; the driver must not hang, must load nothing, keep the session.
        List<Object[]> big = new ArrayList<>();
        for (int i = 0; i < 10_000; i++) big.add(new Object[]{i, i == 0 ? "toolong" : "ok"});
        long t0 = System.nanoTime();
        try {
            batch(fast, "INSERT INTO SW184_A VALUES (?, ?)", big);
            fail(h, "all-or-nothing 10 000: the bad first row did not fail the batch");
        } catch (BatchUpdateException e) {
            long ms = (System.nanoTime() - t0) / 1_000_000;
            check(h, "all-or-nothing 10 000: bad first row fails in " + ms + " ms, nothing loaded, session works",
                e.getMessage().contains("none of the 10000 rows") && count(fast, "SW184_A") == 0 && !fast.isClosed(), e.getMessage());
        }
        // An INTEGER overflow is a bad row too.
        try {
            batch(fast, "INSERT INTO SW184_A VALUES (?, ?)", List.of(new Object[]{1, "a"}, new Object[]{1L << 40, "b"}));
            fail(h, "all-or-nothing: an overflow did not fail the batch");
        } catch (BatchUpdateException e) {
            check(h, "all-or-nothing: overflow fails, nothing loaded", count(fast, "SW184_A") == 0, e.getMessage());
        }
    }

    static void transactions(String h, Connection fast) throws Exception {
        exec(fast, "CREATE TABLE SW184_X (a INT) DISTRIBUTE ON RANDOM");
        String sql = "INSERT INTO SW184_X VALUES (?)";
        fast.setAutoCommit(false);
        try {
            batch(fast, sql, List.of(new Object[]{1}, new Object[]{2}));
            fast.rollback();
            check(h, "tx: rollback removes the loaded rows", count(fast, "SW184_X") == 0, "");
            fast.commit();
            batch(fast, sql, List.of(new Object[]{3}, new Object[]{4}));
            fast.commit();
            check(h, "tx: commit keeps the loaded rows", count(fast, "SW184_X") == 2, "");
            fast.commit();
            try (Statement st = fast.createStatement()) { st.execute("INSERT INTO SW184_X VALUES (5)"); }
            try {
                batch(fast, "INSERT INTO SW184_X VALUES (?)", java.util.Collections.singletonList(new Object[]{6L << 40}));
                fail(h, "tx: a bad batch did not fail");
            } catch (BatchUpdateException e) {
                check(h, "tx: the failed load says the transaction is aborted", e.getMessage().contains("call rollback()"), e.getMessage());
            }
            try (Statement st = fast.createStatement()) {
                st.execute("SELECT 1");
                fail(h, "tx: no 25P02 after the failed load");
            } catch (SQLException e) {
                check(h, "tx: the next statement gets 25P02", "25P02".equals(e.getSQLState()), e.getSQLState());
            }
            fast.rollback();
            check(h, "tx: after rollback the row before the failed load is gone too", count(fast, "SW184_X") == 2, "");
            fast.commit();
        } finally {
            fast.setAutoCommit(true);
        }
    }

    /** A load that waits for a lock: the query timeout cancels it (#188); nothing loaded, the session works. */
    static void timeout(String h, Connection fast, Connection other) throws Exception {
        String sql = "INSERT INTO SW184_X VALUES (?)";
        int before = count(fast, "SW184_X");
        other.setAutoCommit(false);
        try {
            try (Statement st = other.createStatement()) { st.execute("LOCK TABLE SW184_X IN ACCESS EXCLUSIVE MODE"); }
            try (PreparedStatement ps = fast.prepareStatement(sql)) {
                ps.setQueryTimeout(2);
                ps.setInt(1, 7); ps.addBatch();
                long t0 = System.nanoTime();
                try {
                    ps.executeBatch();
                    fail(h, "timeout: the load did not wait for the lock");
                } catch (BatchUpdateException e) {
                    long ms = (System.nanoTime() - t0) / 1_000_000;
                    check(h, "timeout: SQLSTATE 57014 after about 2 s (" + ms + " ms)", "57014".equals(e.getSQLState()) && ms < 15000,
                        e.getSQLState() + " " + e.getMessage());
                }
            }
        } finally {
            other.rollback();
            other.setAutoCommit(true);
        }
        check(h, "timeout: the session works and nothing was loaded", !fast.isClosed() && count(fast, "SW184_X") == before, "");
    }

    // ---- timing ----------------------------------------------------------------

    static void bench(String h, Connection loop, Connection fast) throws Exception {
        exec(loop, "CREATE TABLE SW184_BL (a INT, v VARCHAR(20), n NUMERIC(12,3)) DISTRIBUTE ON RANDOM");
        exec(loop, "CREATE TABLE SW184_BF (a INT, v VARCHAR(20), n NUMERIC(12,3)) DISTRIBUTE ON RANDOM");
        for (int n : new int[]{200, 10_000}) {
            List<Object[]> rows = new ArrayList<>();
            for (int i = 0; i < n; i++) rows.add(new Object[]{i, "row " + i, new BigDecimal(i).movePointLeft(3)});
            for (boolean auto : new boolean[]{true, false}) {
                if (!auto && n == 200) continue;
                if (auto && n == 10_000) continue;   // 10 000 single-row commits is too heavy for the lab
                long l = timed(loop, "INSERT INTO SW184_BL VALUES (?, ?, ?)", rows, auto);
                long f = timed(fast, "INSERT INTO SW184_BF VALUES (?, ?, ?)", rows, auto);
                System.out.printf("    [%s] BENCH %6d rows, %s: loop %7d ms, fast path %5d ms%n", h, n, auto ? "auto-commit" : "one transaction", l, f);
            }
        }
        List<String[]> a = read(loop, "SELECT a, v, n FROM SW184_BL ORDER BY a"), b = read(loop, "SELECT a, v, n FROM SW184_BF ORDER BY a");
        boolean same = a.size() == b.size();
        for (int i = 0; same && i < a.size(); i++) same = String.join("|", nz(a.get(i))).equals(String.join("|", nz(b.get(i))));
        check(h, "bench: both tables have the same " + a.size() + " rows", same && a.size() == 10_200, a.size() + " / " + b.size());
    }

    static long timed(Connection c, String sql, List<Object[]> rows, boolean auto) throws Exception {
        c.setAutoCommit(auto);
        long t0 = System.nanoTime();
        batch(c, sql, rows);
        if (!auto) c.commit();
        c.setAutoCommit(true);
        return (System.nanoTime() - t0) / 1_000_000;
    }

    // ---- helpers -----------------------------------------------------------------

    static int[] batch(Connection c, String sql, List<Object[]> rows) throws SQLException {
        try (PreparedStatement ps = c.prepareStatement(sql)) {
            for (Object[] r : rows) {
                for (int k = 0; k < r.length; k++) {
                    if (r[k] == null) ps.setNull(k + 1, Types.NULL); else ps.setObject(k + 1, r[k]);
                }
                ps.addBatch();
            }
            return ps.executeBatch();
        }
    }

    static boolean all1(int[] n, int size) {
        if (n.length != size) return false;
        for (int x : n) if (x != 1) return false;
        return true;
    }

    static List<String[]> read(Connection c, String sql) throws SQLException {
        List<String[]> out = new ArrayList<>();
        try (Statement st = c.createStatement(); ResultSet rs = st.executeQuery(sql)) {
            int n = rs.getMetaData().getColumnCount();
            while (rs.next()) {
                String[] r = new String[n];
                for (int i = 0; i < n; i++) r[i] = rs.getString(i + 1);
                out.add(r);
            }
        }
        return out;
    }

    static int count(Connection c, String t) throws SQLException {
        return Integer.parseInt(read(c, "SELECT COUNT(*) FROM " + t).get(0)[0]);
    }

    static boolean eq(String a, String b) { return a == null ? b == null : a.equals(b); }
    static String[] nz(String[] r) { String[] o = r.clone(); for (int i = 0; i < o.length; i++) if (o[i] == null) o[i] = "<null>"; return o; }
    static String dump(List<String[]> rows) { StringBuilder b = new StringBuilder(); for (String[] r : rows) b.append(String.join(",", nz(r))).append("; "); return b.toString(); }

    /** Non-ASCII and control characters as \\u{hex}, so the output is exact. */
    static String show(String v) {
        if (v == null) return "<null>";
        StringBuilder o = new StringBuilder("'");
        v.codePoints().forEach(cp -> { if (cp < 32 || cp > 126) o.append(String.format("\\u{%x}", cp)); else o.appendCodePoint(cp); });
        return o.append("'").toString();
    }

    static void exec(Connection c, String sql) {
        try (Statement st = c.createStatement()) { st.execute(sql); }
        catch (SQLException e) { System.out.println("    (" + sql + ": " + e.getMessage() + ")"); }
    }

    static void check(String h, String what, boolean ok, String detail) {
        if (ok) { passed++; System.out.println("  PASS [" + h + "] " + what); }
        else fail(h, what + (detail.isEmpty() ? "" : ": " + show(detail)));
    }
    static void fail(String h, String what) { failed++; System.out.println("  FAIL [" + h + "] " + what); }
}
