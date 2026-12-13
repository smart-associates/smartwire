package biz.smartassociates.smartwire.jdbc;

import java.nio.charset.StandardCharsets;
import java.sql.*;
import java.util.Arrays;
import java.util.List;

/**
 * #184 offline checks of the PreparedStatement batch fast path over a
 * scripted wire: off by default (the #138 loop exactly), the catalog lookup,
 * one load for the batch, update count 1 per row, all-or-nothing errors
 * with the .nzlog reason, the #140 transaction state, the fallbacks to the
 * loop, and the snapshot of a reused Timestamp. Live proof: Batch184E2E.
 */
public class Batch184Test {
    static int checks;
    static final String TOKEN = "swmem-0000000000000000000000000000184a";
    static final String SQL = "INSERT INTO t (a, b) VALUES (?, ?)";

    static java.nio.file.Path FILE;

    public static void main(String[] args) throws Exception {
        ExtBatch.tokenForTests = TOKEN;
        FILE = java.nio.file.Files.createTempFile("sw184", ".txt");
        java.nio.file.Files.write(FILE, "filerow184\n".getBytes(StandardCharsets.US_ASCII));
        FILE.toFile().deleteOnExit();
        offByDefault();
        fastPath();
        loadError();
        loadErrorInTransaction();
        countMismatch();
        neverServed();
        fallbacks();
        snapshot();
        property();
        System.out.println("[OK] Batch184Test: " + checks + " checks passed");
    }

    /** The catalog answer: the columns of T (one query per batch, no cache: review M1). */
    static FakeWire catalog(FakeWire f, String... nameType) throws Exception {
        f.P().T("ATTNAME", "FORMAT_TYPE");
        for (int i = 0; i < nameType.length; i += 2) f.D(nameType[i], nameType[i + 1]);
        return f.C("SELECT").Z();
    }

    static SmartWireConnection conn(FakeWire f, boolean on) throws Exception {
        SmartWireConnection c = new SmartWireConnection(SmartWireConnection.wireSender(f.wire()), f.wire);
        c.batchExternalTable = on;
        c.batchLoadThreshold = 1;   // these checks use 1 and 2 row batches
        return c;
    }

    static String sent(FakeWire f) { return new String(f.sentBytes(), StandardCharsets.ISO_8859_1); }

    /** Property off: the loop sends one INSERT per row, as #138 does, and no catalog query. */
    static void offByDefault() throws Exception {
        FakeWire f = new FakeWire();
        f.C("INSERT 0 1").Z().C("INSERT 0 1").Z();
        SmartWireConnection c = conn(f, false);
        try (PreparedStatement ps = c.prepareStatement(SQL)) {
            ps.setInt(1, 1); ps.setString(2, "x"); ps.addBatch();
            ps.setInt(1, 2); ps.setString(2, "y"); ps.addBatch();
            int[] n = ps.executeBatch();
            expect("off: counts [1, 1]", Arrays.equals(n, new int[]{1, 1}), Arrays.toString(n));
            expect("off: the loop texts, nothing else", f.queries().equals(List.of(
                "INSERT INTO t (a, b) VALUES ( 1, 'x')", "INSERT INTO t (a, b) VALUES ( 2, 'y')")), f.queries().toString());
        }
    }

    /** Property on: catalog, one load of both rows, counts [1, 1]; a second batch uses the cache. */
    static void fastPath() throws Exception {
        FakeWire f = new FakeWire();
        catalog(f, "A", "INTEGER", "B", "CHARACTER VARYING(5)", "C", "DATE");
        f.l(TOKEN, 1024).e("/tmp", "T.DB", 1, "number of records loaded:    2\n").C("INSERT 0 2").Z();
        catalog(f, "A", "INTEGER", "B", "CHARACTER VARYING(5)");
        f.l(TOKEN, 1024).C("INSERT 0 1").Z();
        // A file load after the fast path: the MemLoad is gone, so the file is served.
        f.l(FILE.toString(), 1024).C("INSERT 0 1").Z();
        SmartWireConnection c = conn(f, true);
        try (PreparedStatement ps = c.prepareStatement(SQL)) {
            ps.setInt(1, 1); ps.setString(2, "a|b"); ps.addBatch();
            ps.setNull(1, Types.INTEGER); ps.setString(2, ""); ps.addBatch();
            int[] n = ps.executeBatch();
            expect("fast: counts [1, 1]", Arrays.equals(n, new int[]{1, 1}), Arrays.toString(n));
            String s = sent(f);
            expect("fast: the catalog query names the table and the schema",
                s.contains("FROM _V_RELATION_COLUMN WHERE TYPE IN ('TABLE', 'TEMP TABLE') AND SCHEMA = CURRENT_SCHEMA AND NAME = 'T' ORDER BY ATTNUM"), s);
            expect("fast: one load statement with the target columns as written and their types",
                s.contains("INSERT INTO t (a, b) SELECT * FROM EXTERNAL '" + TOKEN + "' (C1 INTEGER, C2 CHARACTER VARYING(5)) USING (REMOTESOURCE 'odbc'"), s);
            expect("fast: the rows went up as one DATA block", s.contains("1|a\\|b\nNULL|\n"), s);
            expect("fast: no row INSERT was sent", !s.contains("VALUES ("), s);
            ps.setInt(1, 3); ps.setString(2, "z"); ps.addBatch();
            n = ps.executeBatch();
            expect("fast: second batch [1]", Arrays.equals(n, new int[]{1}), Arrays.toString(n));
            expect("fast: the second batch read the catalog again", sent(f).split("_V_RELATION_COLUMN", -1).length == 3, "");
            expect("fast: the batch is empty after executeBatch", ps.executeBatch().length == 0, "");
            try (Statement st = c.createStatement()) { st.execute("INSERT INTO t SELECT * FROM EXTERNAL '" + FILE + "' (a INT)"); }
            expect("fast: a later file load reads its file (the in-memory load is not registered any more)", sent(f).contains("filerow184"), sent(f));
        }
    }

    static FakeWire badLoad(FakeWire f) throws Exception {
        return f.l(TOKEN, 1024).x()
            .e("/tmp", "T.DB", 1, "Found bad records\n\nbad #: input row #(byte offset to last char examined) [field #, declaration] diagnostic, \"text consumed\"[last char examined]\n"
                + "----\n1: 2(3) [1, INT4] expected field delimiter or end of record, \"9\"[9]\n\nStatistics\n")
            .e("/tmp", "T.DB", 2, "2|xx\n")
            .E("External Table : count of bad input rows reached maxerrors limit").Z();
    }

    /** A bad row: BatchUpdateException, no counts, the .nzlog reason, nothing loaded; the session stays. */
    static void loadError() throws Exception {
        FakeWire f = new FakeWire();
        catalog(f, "A", "INTEGER", "B", "CHARACTER VARYING(5)");
        badLoad(f).select("X", "1").Z();
        SmartWireConnection c = conn(f, true);
        try (PreparedStatement ps = c.prepareStatement(SQL)) {
            ps.setInt(1, 1); ps.setString(2, "a"); ps.addBatch();
            ps.setInt(1, 2); ps.setString(2, "b"); ps.addBatch();
            try { ps.executeBatch(); fail("bad row: no exception"); }
            catch (BatchUpdateException e) {
                expect("bad row: no update counts", e.getUpdateCounts().length == 0, Arrays.toString(e.getUpdateCounts()));
                String m = e.getMessage();
                expect("bad row: the message says nothing was loaded, with the server text and the .nzlog line",
                    m.contains("none of the 2 rows was loaded") && m.contains("maxerrors limit")
                        && m.contains("1: 2(3) [1, INT4] expected field delimiter"), m);
                expect("bad row: the .nzbad row data is not in the message", !m.contains("xx"), m);
            }
            expect("bad row: the session stays open", !c.isClosed(), "");
            try (Statement st = c.createStatement(); ResultSet r = st.executeQuery("SELECT 1")) {
                expect("bad row: the next query reads its own answer", r.next() && r.getInt(1) == 1, "");
            }
        }
    }

    /** In manual-commit mode the failed load marks the transaction failed (#140): the next statement gets 25P02. */
    static void loadErrorInTransaction() throws Exception {
        FakeWire f = new FakeWire();
        catalog(f, "A", "INTEGER", "B", "CHARACTER VARYING(5)");
        f.C("BEGIN").Z();
        badLoad(f);
        SmartWireConnection c = conn(f, true);
        c.setAutoCommit(false);
        try (PreparedStatement ps = c.prepareStatement(SQL)) {
            ps.setInt(1, 1); ps.setString(2, "a"); ps.addBatch();
            try { ps.executeBatch(); fail("tx: no exception"); }
            catch (BatchUpdateException e) {
                expect("tx: the message says the transaction is aborted", e.getMessage().contains("call rollback()"), e.getMessage());
            }
            expect("tx: BEGIN went before the load", sent(f).indexOf("BEGIN") < sent(f).indexOf("EXTERNAL"), "");
            try (Statement st = c.createStatement()) { st.execute("SELECT 1"); fail("tx: no 25P02"); }
            catch (SQLException e) { expect("tx: the next statement gets 25P02", "25P02".equals(e.getSQLState()), e.getSQLState()); }
        }
    }

    /** A row count that is not the batch size never reads as success; in a transaction it marks the transaction failed. */
    static void countMismatch() throws Exception {
        FakeWire f = new FakeWire();
        catalog(f, "A", "INTEGER", "B", "CHARACTER VARYING(5)");
        f.C("BEGIN").Z();
        f.l(TOKEN, 1024).C("INSERT 0 1").Z();
        SmartWireConnection c = conn(f, true);
        c.setAutoCommit(false);
        try (PreparedStatement ps = c.prepareStatement(SQL)) {
            ps.setInt(1, 1); ps.setString(2, "a"); ps.addBatch();
            ps.setInt(1, 2); ps.setString(2, "b"); ps.addBatch();
            try { ps.executeBatch(); fail("mismatch: no exception"); }
            catch (BatchUpdateException e) {
                expect("mismatch: the message gives both counts", e.getMessage().contains("1 row(s)") && e.getMessage().contains("2"), e.getMessage());
            }
            try (Statement st = c.createStatement()) { st.execute("SELECT 1"); fail("mismatch: no 25P02"); }
            catch (SQLException e) { expect("mismatch: the transaction is marked failed (25P02)", "25P02".equals(e.getSQLState()), e.getSQLState()); }
        }
    }

    /** The server answers the load with a row count but never asked for the rows: not success. */
    static void neverServed() throws Exception {
        FakeWire f = new FakeWire();
        catalog(f, "A", "INTEGER", "B", "CHARACTER VARYING(5)");
        f.C("INSERT 0 1").Z();
        try (PreparedStatement ps = conn(f, true).prepareStatement(SQL)) {
            ps.setInt(1, 1); ps.setString(2, "a"); ps.addBatch();
            try { ps.executeBatch(); fail("never served: no exception"); }
            catch (BatchUpdateException e) {
                expect("never served: the error says the server never asked for the rows", e.getMessage().contains("never asked for the rows"), e.getMessage());
            }
        }
    }

    /** Each case runs the #138 loop: the row INSERTs go out, no load. */
    static void fallbacks() throws Exception {
        // A String for an INTEGER column.
        FakeWire f = new FakeWire();
        catalog(f, "A", "INTEGER", "B", "CHARACTER VARYING(5)");
        f.C("INSERT 0 1").Z();
        try (PreparedStatement ps = conn(f, true).prepareStatement(SQL)) {
            ps.setString(1, "1"); ps.setString(2, "a"); ps.addBatch();
            int[] n = ps.executeBatch();
            expect("fallback value: the loop ran", Arrays.equals(n, new int[]{1}) && sent(f).contains("VALUES ('1', 'a')") && !sent(f).contains("EXTERNAL"), sent(f));
        }
        // A column type that is not proven.
        FakeWire g = new FakeWire();
        catalog(g, "A", "INTEGER", "B", "INTERVAL");
        g.C("INSERT 0 1").Z();
        try (PreparedStatement ps = conn(g, true).prepareStatement(SQL)) {
            ps.setInt(1, 1); ps.setString(2, "1 day"); ps.addBatch();
            ps.executeBatch();
            expect("fallback type: the loop ran", sent(g).contains("VALUES ( 1, '1 day')") && !sent(g).contains("EXTERNAL"), sent(g));
        }
        // The table is not in the catalog (a view, a synonym, another database).
        FakeWire h = new FakeWire();
        catalog(h);
        h.C("INSERT 0 1").Z();
        try (PreparedStatement ps = conn(h, true).prepareStatement(SQL)) {
            ps.setInt(1, 1); ps.setString(2, "a"); ps.addBatch();
            ps.executeBatch();
            expect("fallback no table: the loop ran", sent(h).contains("VALUES ( 1, 'a')") && !sent(h).contains("EXTERNAL"), sent(h));
        }
        // The same column name twice in the catalog answer (it is not one table): the loop.
        FakeWire d = new FakeWire();
        catalog(d, "A", "INTEGER", "B", "CHARACTER VARYING(5)", "A", "INTEGER");
        d.C("INSERT 0 1").Z();
        try (PreparedStatement ps = conn(d, true).prepareStatement(SQL)) {
            ps.setInt(1, 1); ps.setString(2, "a"); ps.addBatch();
            ps.executeBatch();
            expect("fallback duplicate column: the loop ran", sent(d).contains("VALUES ( 1, 'a')") && !sent(d).contains("EXTERNAL"), sent(d));
        }
        // A column of the list that the table does not have: the loop gives the server error.
        FakeWire k = new FakeWire();
        catalog(k, "A", "INTEGER", "Q", "INTEGER");
        k.E("Attribute 'B' not found").Z();
        try (PreparedStatement ps = conn(k, true).prepareStatement(SQL)) {
            ps.setInt(1, 1); ps.setString(2, "a"); ps.addBatch();
            try { ps.executeBatch(); fail("fallback column: no error"); }
            catch (BatchUpdateException e) { expect("fallback column: the loop gave the server error", e.getMessage().contains("statement 1 of 1"), e.getMessage()); }
        }
        // Another SQL shape: no catalog query at all.
        FakeWire s = new FakeWire();
        s.C("INSERT 0 1").Z();
        try (PreparedStatement ps = conn(s, true).prepareStatement("INSERT INTO t VALUES (?, 1)")) {
            ps.setInt(1, 1); ps.addBatch();
            ps.executeBatch();
            expect("fallback shape: only the loop text", s.queries().equals(List.of("INSERT INTO t VALUES ( 1, 1)")), s.queries().toString());
        }
        // A failed transaction: the loop gives 25P02 as before, no catalog query.
        FakeWire t = new FakeWire();
        t.C("BEGIN").Z().E("boom").Z();
        SmartWireConnection tc = conn(t, true);
        tc.setAutoCommit(false);
        try (Statement st = tc.createStatement()) { st.execute("BAD"); } catch (SQLException expected) { }
        try (PreparedStatement ps = tc.prepareStatement(SQL)) {
            ps.setInt(1, 1); ps.setString(2, "a"); ps.addBatch();
            try { ps.executeBatch(); fail("failed tx: no error"); }
            catch (BatchUpdateException e) { expect("failed tx: 25P02 from the loop", "25P02".equals(e.getSQLState()) && !sent(t).contains("_V_RELATION_COLUMN"), e.getSQLState()); }
        }
    }

    /** A Timestamp changed after addBatch: the load has the value of the addBatch time, as the loop. */
    static void snapshot() throws Exception {
        FakeWire f = new FakeWire();
        catalog(f, "A", "INTEGER", "B", "TIMESTAMP");
        f.l(TOKEN, 1024).C("INSERT 0 2").Z();
        try (PreparedStatement ps = conn(f, true).prepareStatement(SQL)) {
            Timestamp ts = Timestamp.valueOf("2024-01-01 10:00:00");
            ps.setInt(1, 1); ps.setTimestamp(2, ts); ps.addBatch();
            ts.setTime(Timestamp.valueOf("2030-06-06 06:06:06").getTime());
            ps.setInt(1, 2); ps.setTimestamp(2, ts); ps.addBatch();
            ps.executeBatch();
            expect("snapshot: each row has its own addBatch value",
                sent(f).contains("1|2024-01-01 10:00:00.0\n2|2030-06-06 06:06:06.0\n"), sent(f));
        }
    }

    /** The connection property: true/false, anything else is an error; default off. */
    static void property() throws Exception {
        expect("property: default on (batchLoad), threshold 1000", SmartWireDriver.parse("jdbc:smartwire://h/db", null).batchExternalTable
            && SmartWireDriver.parse("jdbc:smartwire://h/db", null).batchLoadThreshold == 1000, "");
        expect("property: URL true", SmartWireDriver.parse("jdbc:smartwire://h/db?batchExternalTable=true", null).batchExternalTable, "");
        java.util.Properties p = new java.util.Properties();
        p.setProperty("batchExternalTable", "FALSE");
        expect("property: Properties false", !SmartWireDriver.parse("jdbc:smartwire://h/db", p).batchExternalTable, "");
        // #348 review: a URL value and a different Properties value are refused, not resolved by order.
        try { SmartWireDriver.parse("jdbc:smartwire://h/db?batchExternalTable=true", p); fail("property: URL/Properties conflict accepted"); }
        catch (IllegalArgumentException e) { expect("property: URL/Properties conflict refused", e.getMessage().contains("more than once"), e.getMessage()); }
        try { SmartWireDriver.parse("jdbc:smartwire://h/db?batchExternalTable=yes", null); fail("property: 'yes' accepted"); }
        catch (IllegalArgumentException e) { expect("property: 'yes' is refused", e.getMessage().contains("batchExternalTable"), e.getMessage()); }
    }

    static void expect(String what, boolean ok, String got) {
        checks++;
        if (!ok) { System.out.println("FAIL " + what + ": " + got); System.exit(1); }
        System.out.println("  ok  " + what);
    }
    static void fail(String what) { expect(what, false, ""); }
}
