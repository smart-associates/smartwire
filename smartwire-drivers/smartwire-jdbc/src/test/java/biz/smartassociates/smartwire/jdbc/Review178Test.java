package biz.smartassociates.smartwire.jdbc;

import java.sql.*;

/**
 * Offline checks for the review of PR #178 (#138, #150, #151, #141): each
 * section fails when its fix is removed.
 */
public class Review178Test {

    // #889: the missing path is inside a fresh temporary directory, so no other
    // process on a shared host can have created it.
    private static final String MISSING = missingPath("sw178", "sw-l5.keytab");

    private static String missingPath(String tag, String name) {
        try {
            java.io.File d = java.nio.file.Files.createTempDirectory(tag).toFile();
            d.deleteOnExit();
            return new java.io.File(d, name).getPath();
        } catch (java.io.IOException e) {
            throw new java.io.UncheckedIOException(e);
        }
    }
    static int checks;

    public static void main(String[] args) throws Exception {
        metadataFlags();
        maxRowsWarning();
        batchWarnings();
        releaseRows();
        sspiUser();
        callableBatch();
        updateAndQueryStates();
        runLock();
        System.out.println("Review178Test: " + checks + " checks passed");
    }

    /** M1: the metadata flags say what the driver now does (Spring batchUpdate reads supportsBatchUpdates). */
    static void metadataFlags() throws Exception {
        DatabaseMetaData md = new FakeWire().connection().getMetaData();
        expect("M1 supportsBatchUpdates() = true (#138)", md.supportsBatchUpdates(), "");
        expect("M1 supportsMultipleResultSets() = true (#150)", md.supportsMultipleResultSets(), "");
        expect("M1 supportsMultipleOpenResults() = true (#150 KEEP_CURRENT_RESULT)", md.supportsMultipleOpenResults(), "");
        expect("M1 supportsTransactions() = true (#140)", md.supportsTransactions(), "");
        expect("M1 supportsMultipleTransactions() = true (#140)", md.supportsMultipleTransactions(), "");
        expect("M1 supportsStoredProcedures() = true (#137)", md.supportsStoredProcedures(), "");
        expect("M1 supportsGetGeneratedKeys() = false (not supported)", !md.supportsGetGeneratedKeys(), "");
    }

    /** M2: rows that maxRows drops from a later row set give a warning; an empty set never reads as empty. */
    static void maxRowsWarning() throws Exception {
        FakeWire f = new FakeWire();
        f.select("A", "1").P().T("B").D("2").D("3").C("SELECT").Z()   // capped: set 2 loses 2 rows
         .select("A", "1").select("B", "2").Z();                        // maxRows 2: nothing dropped
        SmartWireConnection c = f.connection();
        try (Statement st = c.createStatement()) {
            f.wire.maxRows = 1;   // the test connection has no wire for setMaxRows (see MultiResult150Test)
            st.execute("SELECT 1; SELECT b FROM t");
            SQLWarning w = st.getWarnings();
            expect("M2 a warning names the cap and the set", w != null && w.getMessage().contains("maxRows 1")
                && w.getMessage().contains("result set 2") && w.getMessage().contains("2 row(s)"), w == null ? "null" : w.getMessage());
            st.getMoreResults();
            expect("M2 set 2 is empty", !st.getResultSet().next(), "");
            f.wire.maxRows = 2;
            st.execute("SELECT 1; SELECT 2");
            expect("M2 no warning when nothing is dropped", st.getWarnings() == null, st.getWarnings() == null ? "" : st.getWarnings().getMessage());
        }
    }

    /** M3: the notices of every batch statement reach the statement's warning chain. */
    static void batchWarnings() throws Exception {
        FakeWire f = new FakeWire();
        f.N("first notice").C("INSERT 0 1").Z().N("second notice").C("INSERT 0 1").Z()
         .N("third notice").C("INSERT 0 1").Z().N("fourth notice").E("boom").Z();
        try (Statement st = f.connection().createStatement()) {
            st.addBatch("INSERT 1"); st.addBatch("INSERT 2");
            st.executeBatch();
            SQLWarning w = st.getWarnings();
            expect("M3 batch: both notices in order", w != null && "first notice".equals(w.getMessage())
                && w.getNextWarning() != null && "second notice".equals(w.getNextWarning().getMessage()), w == null ? "null" : w.getMessage());
            st.addBatch("INSERT 3"); st.addBatch("BAD");
            try { st.executeBatch(); fail("M3 failed batch did not throw"); } catch (BatchUpdateException e) { /* expected */ }
            w = st.getWarnings();
            expect("M3 failed batch: the notices before and of the failure", w != null && "third notice".equals(w.getMessage())
                && w.getNextWarning() != null && "fourth notice".equals(w.getNextWarning().getMessage()), w == null ? "null" : w.getMessage());
        }
    }

    /** M4: the rows of a query are owned by its Statement; a closed ResultSet keeps no reference to them. */
    static void releaseRows() throws Exception {
        FakeWire f = new FakeWire();
        f.P().T("A").D("1").D("2").C("SELECT").Z().select("B", "3").select("C", "4").Z();
        SmartWireConnection c = f.connection();
        try (Statement st = c.createStatement()) {
            ResultSet rs = st.executeQuery("SELECT a FROM t");
            expect("M4 the wire keeps no results after the Statement took them", f.wire.lastSteps.isEmpty(), String.valueOf(f.wire.lastSteps.size()));
            java.lang.reflect.Field rf = SmartWireResultSet.class.getDeclaredField("result");
            rf.setAccessible(true);
            java.lang.ref.WeakReference<Object> rows = new java.lang.ref.WeakReference<>(
                ((biz.smartassociates.smartwire.jdbc.proto.WireConnection.Result) rf.get(rs)).rows);
            rs.close();
            expect("M4 a closed ResultSet holds no rows", ((biz.smartassociates.smartwire.jdbc.proto.WireConnection.Result) rf.get(rs)).rows.isEmpty(), "");
            for (int i = 0; i < 50 && rows.get() != null; i++) { System.gc(); Thread.sleep(20); }
            expect("M4 the rows of the closed ResultSet are collectable", rows.get() == null, "still reachable");
            java.lang.reflect.Field sf = SmartWireStatement.class.getDeclaredField("runSteps");
            sf.setAccessible(true);
            st.execute("SELECT 3; SELECT 4");
            expect("M4 the Statement keeps no copy of the steps it has shown", sf.get(st) == null, "");
        }
    }

    /** L5: with the Windows SSPI helper and no Java credential, the user is the logon name (user.name). */
    static void sspiUser() throws Exception {
        String old = System.getProperty("user.name");
        System.setProperty("user.name", "winuser");
        try {
            // A keytab that does not exist: the Java login fails, as on a Credential Guard machine.
            SmartWireDriver.Params p = SmartWireDriver.parse(
                "jdbc:smartwire://h:5480/DB?winSsoHelper=true&krb5Keytab=" + MISSING, null);
            expect("L5 winSsoHelper=true, no Java ticket: the user is user.name", "winuser".equals(SmartWireConnection.resolveUser(p)), "");
            p = SmartWireDriver.parse("jdbc:smartwire://h:5480/DB?kerberos=true&winSsoHelperPath=C:/x/helper.exe&krb5Keytab=" + MISSING, null);
            expect("L5 winSsoHelperPath set: the user is user.name", "winuser".equals(SmartWireConnection.resolveUser(p)), "");
            p = SmartWireDriver.parse("jdbc:smartwire://h:5480/DB?kerberos=true&krb5Keytab=" + MISSING, null);
            try { SmartWireConnection.resolveUser(p); fail("L5 no helper: no exception"); }
            catch (SQLException e) { expect("L5 no helper and no ticket: still 28000", "28000".equals(e.getSQLState()), e.getSQLState()); }
            p = SmartWireDriver.parse("jdbc:smartwire://h:5480/DB?kerberos=true&winSsoHelper=false&krb5Keytab=" + MISSING, null);
            try { SmartWireConnection.resolveUser(p); fail("L5 helper off: no exception"); }
            catch (SQLException e) { expect("L5 winSsoHelper=false: 28000", "28000".equals(e.getSQLState()), e.getSQLState()); }
        } finally {
            System.setProperty("user.name", old);
        }
    }

    /** L6: a CallableStatement batch is refused before anything runs. */
    static void callableBatch() throws Exception {
        FakeWire f = new FakeWire();
        SmartWireConnection c = f.connection();
        // #989 replaces L6: {call ...} batches work (CallableBatch989Test). The
        // {? = call ...} form has an OUT parameter, which JDBC refuses in a batch.
        try (CallableStatement cs = c.prepareCall("{? = call p(?)}")) {
            cs.setInt(2, 1);
            try { cs.addBatch(); fail("L6 addBatch() of {? = call} did not throw"); }
            catch (SQLException e) { expect("L6 {? = call} addBatch() throws 0A000", "0A000".equals(e.getSQLState()), e.getSQLState()); }
            expect("L6 executeBatch() of the empty batch gives no counts", cs.executeBatch().length == 0, "");
        }
        expect("L6 nothing was sent", f.queries().isEmpty(), f.queries().toString());
    }

    /** L7: executeUpdate of rows and executeQuery of no rows give clear SQLSTATEs. */
    static void updateAndQueryStates() throws Exception {
        FakeWire f = new FakeWire();
        f.select("A", "1").C("INSERT 0 1").Z()   // executeUpdate("SELECT 1; INSERT ...")
         .C("INSERT 0 1").Z()                    // executeQuery("INSERT ...")
         .C("UPDATE 2").Z();                     // executeUpdate("UPDATE ...") still works
        try (Statement st = f.connection().createStatement()) {
            try { st.executeUpdate("SELECT 1; INSERT INTO t VALUES (1)"); fail("L7 executeUpdate of rows did not throw"); }
            catch (SQLException e) {
                expect("L7 executeUpdate of rows: SQLSTATE 07000 and the reason",
                    "07000".equals(e.getSQLState()) && e.getMessage().contains("returned a result set"), e.getSQLState() + " " + e.getMessage());
            }
            try { st.executeQuery("INSERT INTO t VALUES (1)"); fail("L7 executeQuery of no rows did not throw"); }
            catch (SQLException e) {
                expect("L7 executeQuery of no rows: SQLSTATE 02000", "02000".equals(e.getSQLState()), e.getSQLState() + " " + e.getMessage());
            }
            expect("L7 executeUpdate of an UPDATE returns 2", st.executeUpdate("UPDATE t SET a = 1") == 2, "");
        }
        // A procedure call returns a row: CallableStatement.executeUpdate stays allowed (CallableE2E).
        FakeWire g = new FakeWire();
        g.select("P", "7").Z();
        try (CallableStatement cs = g.connection().prepareCall("{? = call p()}")) {
            cs.registerOutParameter(1, Types.INTEGER);
            expect("L7 CallableStatement.executeUpdate of a call is allowed", cs.executeUpdate() >= 0 && cs.getInt(1) == 7, "");
        }
    }

    /** L8: a metadata query from another thread waits until a Statement run has read its own results. */
    static void runLock() throws Exception {
        FakeWire f = new FakeWire();
        f.N("statement notice").select("A", "1").Z()   // the statement
         .select("B", "2").Z();                        // the metadata query of thread 2
        SmartWireConnection c = f.connection();
        final String[] meta = new String[1];
        Thread[] t2 = new Thread[1];
        SmartWireStatement.afterQueryForTests = () -> {
            SmartWireStatement.afterQueryForTests = null;
            t2[0] = new Thread(() -> {
                try { meta[0] = c.metaQuery("SELECT 2").rows.get(0)[0]; } catch (Exception e) { meta[0] = e.toString(); }
            });
            t2[0].start();
            try { t2[0].join(500); } catch (InterruptedException e) { throw new RuntimeException(e); }
        };
        try (Statement st = c.createStatement()) {
            boolean rows = st.execute("SELECT 1");
            ResultSet r = st.getResultSet();
            expect("L8 the run reads its own row set while another thread waits", rows && r != null && r.next() && r.getInt(1) == 1, String.valueOf(rows));
            SQLWarning w = st.getWarnings();
            expect("L8 the run keeps its own notice", w != null && "statement notice".equals(w.getMessage()), w == null ? "null" : w.getMessage());
        } finally {
            SmartWireStatement.afterQueryForTests = null;
        }
        t2[0].join(10000);
        expect("L8 the other thread then reads its own answer", "2".equals(meta[0]), String.valueOf(meta[0]));
    }

    static void expect(String what, boolean ok, String detail) {
        if (!ok) fail(what + ": " + detail);
        checks++;
        System.out.println("[ok] " + what);
    }
    static void fail(String what) { System.out.println("[FAIL] " + what); System.exit(1); }
}
