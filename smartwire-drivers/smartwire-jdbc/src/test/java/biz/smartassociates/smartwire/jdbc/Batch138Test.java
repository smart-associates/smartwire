package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.Arrays;
import java.util.List;

/**
 * Offline checks for #138: Statement and PreparedStatement batches run each
 * statement in order and return its update count; the first failure throws
 * BatchUpdateException with the counts of the statements before it; a batch
 * statement that returns rows is an error. The live proof is StatementE2E.
 */
public class Batch138Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        // 1. Statement batch: counts in order; the batch is empty afterwards.
        FakeWire a = new FakeWire();
        a.C("INSERT 0 1").Z().C("UPDATE 2").Z().C("CREATE TABLE").Z();
        try (Statement st = a.connection().createStatement()) {
            expect("empty batch: int[0]", st.executeBatch().length == 0, "");
            st.addBatch("INSERT INTO t VALUES (1)");
            st.addBatch("UPDATE t SET a = 2");
            st.addBatch("CREATE TABLE u (a INTEGER)");
            int[] n = st.executeBatch();
            expect("counts [1, 2, 0]", Arrays.equals(n, new int[]{1, 2, 0}), Arrays.toString(n));
            expect("sent in order", a.queries().equals(List.of("INSERT INTO t VALUES (1)", "UPDATE t SET a = 2", "CREATE TABLE u (a INTEGER)")), a.queries().toString());
            expect("the batch is empty after executeBatch", st.executeBatch().length == 0 && a.queries().size() == 3, "");
            st.addBatch("X");
            st.clearBatch();
            expect("clearBatch empties the batch", st.executeBatch().length == 0 && a.queries().size() == 3, "");
            try { st.addBatch("  "); fail("blank addBatch did not throw"); }
            catch (SQLException e) { expect("blank addBatch throws 42601", "42601".equals(e.getSQLState()), e.getSQLState()); }
        }

        // 2. A failure in statement 2 of 3: BatchUpdateException with [1]; statement 3 is not sent.
        FakeWire b = new FakeWire();
        b.C("INSERT 0 1").Z().E("relation does not exist NOSUCH").Z();
        try (Statement st = b.connection().createStatement()) {
            st.addBatch("INSERT INTO t VALUES (1)");
            st.addBatch("INSERT INTO nosuch VALUES (1)");
            st.addBatch("INSERT INTO t VALUES (3)");
            try { st.executeBatch(); fail("failed batch did not throw"); }
            catch (BatchUpdateException e) {
                expect("failure: counts of the statements before it [1]", Arrays.equals(e.getUpdateCounts(), new int[]{1}), Arrays.toString(e.getUpdateCounts()));
                expect("failure: the message names statement 2 of 3 and the server text",
                    e.getMessage().contains("statement 2 of 3") && e.getMessage().contains("relation does not exist"), e.getMessage());
                expect("failure: the cause is the SQLException", e.getCause() instanceof SQLException, String.valueOf(e.getCause()));
            }
            expect("failure: statement 3 was not sent", b.queries().size() == 2, b.queries().toString());
            expect("failure: the batch is empty", st.executeBatch().length == 0, "");
        }

        // 3. A statement that returns rows is an error.
        FakeWire c = new FakeWire();
        c.C("INSERT 0 1").Z().select("A", "1").Z();
        try (Statement st = c.connection().createStatement()) {
            st.addBatch("INSERT INTO t VALUES (1)");
            st.addBatch("SELECT 1");
            try { st.executeBatch(); fail("SELECT in a batch did not throw"); }
            catch (BatchUpdateException e) {
                expect("SELECT in a batch: BatchUpdateException with [1]", Arrays.equals(e.getUpdateCounts(), new int[]{1}), Arrays.toString(e.getUpdateCounts()));
                expect("SELECT in a batch: the message says it returned rows", e.getMessage().contains("returned a result set"), e.getMessage());
            }
        }

        // 4. PreparedStatement batch: each parameter set rendered with the literal rules.
        FakeWire d = new FakeWire();
        d.C("INSERT 0 1").Z().C("INSERT 0 1").Z();
        SmartWireConnection dc = d.connection();
        try (PreparedStatement ps = dc.prepareStatement("INSERT INTO t VALUES (?, ?)")) {
            ps.setInt(1, 1); ps.setString(2, "O'Brien"); ps.addBatch();
            ps.setInt(1, 2); ps.setNull(2, Types.VARCHAR); ps.addBatch();
            int[] n = ps.executeBatch();
            expect("prepared: counts [1, 1]", Arrays.equals(n, new int[]{1, 1}), Arrays.toString(n));
            expect("prepared: rendered texts", d.queries().equals(List.of("INSERT INTO t VALUES ( 1, 'O''Brien')", "INSERT INTO t VALUES ( 2, NULL)")), d.queries().toString());
            try { ps.addBatch("DELETE FROM t"); fail("PreparedStatement.addBatch(String) did not throw"); }
            catch (SQLException e) { expect("prepared: addBatch(String) throws the JDBC error", !(e instanceof SQLFeatureNotSupportedException), e.toString()); }
        }

        // 5. Manual commit: one BEGIN; a failure fails the transaction (#140).
        FakeWire e = new FakeWire();
        e.C("BEGIN").Z().C("INSERT 0 1").Z().E("boom").Z();
        SmartWireConnection ec = e.connection();
        ec.setAutoCommit(false);
        try (Statement st = ec.createStatement()) {
            st.addBatch("INSERT INTO t VALUES (1)");
            st.addBatch("BAD");
            try { st.executeBatch(); fail("tx batch did not throw"); } catch (BatchUpdateException x) { /* expected */ }
            expect("tx: one BEGIN before the batch", e.queries().equals(List.of("BEGIN", "INSERT INTO t VALUES (1)", "BAD")), e.queries().toString());
            try { st.execute("SELECT 1"); fail("tx: no 25P02"); }
            catch (SQLException x) { expect("tx: the next statement throws 25P02", "25P02".equals(x.getSQLState()), x.getSQLState()); }
        }
        System.out.println("Batch138Test: " + checks + " checks passed");
    }

    static void expect(String what, boolean ok, String detail) {
        if (!ok) fail(what + ": " + detail);
        checks++;
        System.out.println("[ok] " + what);
    }
    static void fail(String what) { System.out.println("[FAIL] " + what); System.exit(1); }
}
