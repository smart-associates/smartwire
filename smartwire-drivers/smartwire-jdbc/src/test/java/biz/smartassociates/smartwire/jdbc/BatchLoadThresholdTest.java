package biz.smartassociates.smartwire.jdbc;

import java.nio.charset.StandardCharsets;
import java.sql.*;
import java.util.Arrays;

/**
 * The automatic batch load: a plain INSERT ... VALUES (?, ...) batch goes
 * through one external-table load only from batchLoadThreshold rows, and
 * only while batchLoad is on. Smaller batches, and batchLoad=false, run the
 * old one-INSERT-per-row loop with no catalog read. Each check fails when
 * its guard is removed (mutations are in the PR text).
 */
public class BatchLoadThresholdTest {
    static int checks;
    static final String TOKEN = Batch184Test.TOKEN;
    static final String SQL = Batch184Test.SQL;

    public static void main(String[] args) throws Exception {
        ExtBatch.tokenForTests = TOKEN;
        properties();
        belowThreshold();
        atThreshold();
        switchedOff();
        fallbackAtThreshold();
        failedLoadAtThreshold();
        System.out.println("[OK] BatchLoadThresholdTest: " + checks + " checks passed");
    }

    static void properties() throws Exception {
        SmartWireDriver.Params d = SmartWireDriver.parse("jdbc:smartwire://h/db", null);
        expect("default: on, 1000", d.batchExternalTable && d.batchLoadThreshold == 1000, "");
        SmartWireDriver.Params o = SmartWireDriver.parse("jdbc:smartwire://h/db?batchLoad=false", null);
        expect("batchLoad=false: off", !o.batchExternalTable, "");
        SmartWireDriver.Params t = SmartWireDriver.parse("jdbc:smartwire://h/db?batchLoadThreshold=50", null);
        expect("threshold 50", t.batchExternalTable && t.batchLoadThreshold == 50, "");
        SmartWireDriver.Params old = SmartWireDriver.parse("jdbc:smartwire://h/db?batchExternalTable=true", null);
        expect("old name true: every batch", old.batchExternalTable && old.batchLoadThreshold == 1, "");
        SmartWireDriver.Params both = SmartWireDriver.parse("jdbc:smartwire://h/db?batchExternalTable=true&batchLoadThreshold=7", null);
        expect("old name true with a threshold keeps the threshold", both.batchLoadThreshold == 7, "" + both.batchLoadThreshold);
        SmartWireDriver.Params both2 = SmartWireDriver.parse("jdbc:smartwire://h/db?batchLoadThreshold=7&batchExternalTable=true", null);
        expect("same in the other order", both2.batchLoadThreshold == 7, "" + both2.batchLoadThreshold);
        SmartWireDriver.Params oldOff = SmartWireDriver.parse("jdbc:smartwire://h/db?batchExternalTable=false", null);
        expect("old name false: off", !oldOff.batchExternalTable, "");
        for (String bad : new String[]{"batchLoadThreshold=0", "batchLoadThreshold=abc", "batchLoad=yes"}) {
            try { SmartWireDriver.parse("jdbc:smartwire://h/db?" + bad, null); fail("accepted " + bad); }
            catch (IllegalArgumentException e) { expect("refused " + bad, true, ""); }
        }
    }

    static SmartWireConnection conn(FakeWire f, boolean on, int threshold) throws Exception {
        SmartWireConnection c = Batch184Test.conn(f, on);
        c.batchLoadThreshold = threshold;
        return c;
    }

    static void rows(PreparedStatement ps, int n) throws Exception {
        for (int i = 1; i <= n; i++) { ps.setInt(1, i); ps.setString(2, "v" + i); ps.addBatch(); }
    }

    /** 2 rows, threshold 3: the loop, with no catalog read and no load. */
    static void belowThreshold() throws Exception {
        FakeWire f = new FakeWire();
        f.C("INSERT 0 1").Z().C("INSERT 0 1").Z();
        SmartWireConnection c = conn(f, true, 3);
        try (PreparedStatement ps = c.prepareStatement(SQL)) {
            rows(ps, 2);
            int[] n = ps.executeBatch();
            expect("below: counts [1, 1]", Arrays.equals(n, new int[]{1, 1}), Arrays.toString(n));
            expect("below: two row INSERTs and nothing else", f.queries().equals(java.util.List.of(
                "INSERT INTO t (a, b) VALUES ( 1, 'v1')", "INSERT INTO t (a, b) VALUES ( 2, 'v2')")), f.queries().toString());
            expect("below: no catalog read", !Batch184Test.sent(f).contains("_V_RELATION_COLUMN"), "");
        }
    }

    /** 3 rows, threshold 3: one load. */
    static void atThreshold() throws Exception {
        FakeWire f = new FakeWire();
        Batch184Test.catalog(f, "A", "INTEGER", "B", "CHARACTER VARYING(5)");
        f.l(TOKEN, 1024).e("/tmp", "T.DB", 1, "number of records loaded:    3\n").C("INSERT 0 3").Z();
        SmartWireConnection c = conn(f, true, 3);
        try (PreparedStatement ps = c.prepareStatement(SQL)) {
            rows(ps, 3);
            int[] n = ps.executeBatch();
            expect("at: counts [1, 1, 1]", Arrays.equals(n, new int[]{1, 1, 1}), Arrays.toString(n));
            String s = Batch184Test.sent(f);
            expect("at: one load, rows in one block", s.contains("EXTERNAL '" + TOKEN + "'") && s.contains("1|v1\n2|v2\n3|v3\n"), s);
            expect("at: no row INSERT", !s.contains("VALUES ("), s);
        }
    }

    /** batchLoad=false: even a large batch runs the loop. */
    static void switchedOff() throws Exception {
        FakeWire f = new FakeWire();
        f.C("INSERT 0 1").Z().C("INSERT 0 1").Z().C("INSERT 0 1").Z();
        SmartWireConnection c = conn(f, false, 1);
        try (PreparedStatement ps = c.prepareStatement(SQL)) {
            rows(ps, 3);
            int[] n = ps.executeBatch();
            expect("off: counts [1, 1, 1]", Arrays.equals(n, new int[]{1, 1, 1}), Arrays.toString(n));
            expect("off: three row INSERTs", f.queries().size() == 3 && !Batch184Test.sent(f).contains("EXTERNAL"), f.queries().toString());
        }
    }

    /** At the threshold, a value with no proven text (a Float into a DATE column) runs the loop, with no error. */
    static void fallbackAtThreshold() throws Exception {
        FakeWire f = new FakeWire();
        Batch184Test.catalog(f, "A", "INTEGER", "B", "DATE");
        f.C("INSERT 0 1").Z().C("INSERT 0 1").Z();
        SmartWireConnection c = conn(f, true, 2);
        try (PreparedStatement ps = c.prepareStatement(SQL)) {
            for (int i = 1; i <= 2; i++) { ps.setInt(1, i); ps.setObject(2, new StringBuilder("2020-01-0" + i)); ps.addBatch(); }
            int[] n = ps.executeBatch();
            expect("fallback: counts [1, 1]", Arrays.equals(n, new int[]{1, 1}), Arrays.toString(n));
            expect("fallback: no EXTERNAL load was sent", !Batch184Test.sent(f).contains("EXTERNAL"), "");
        }
    }

    /** A refused row at the threshold throws BatchUpdateException (no silent success), nothing loaded. */
    static void failedLoadAtThreshold() throws Exception {
        FakeWire f = new FakeWire();
        Batch184Test.catalog(f, "A", "INTEGER", "B", "CHARACTER VARYING(5)");
        Batch184Test.badLoad(f);
        SmartWireConnection c = conn(f, true, 2);
        try (PreparedStatement ps = c.prepareStatement(SQL)) {
            rows(ps, 2);
            try { ps.executeBatch(); fail("a refused batch returned"); }
            catch (BatchUpdateException e) {
                expect("refused: no counts and the reason", e.getUpdateCounts().length == 0
                    && e.getMessage().contains("none of the 2 rows was loaded"), e.getMessage());
            }
        }
    }

    static void expect(String what, boolean ok, String got) {
        checks++;
        if (!ok) { System.out.println("FAIL " + what + ": " + got); System.exit(1); }
        System.out.println("  ok  " + what);
    }
    static void fail(String what) { expect(what, false, ""); }
}
