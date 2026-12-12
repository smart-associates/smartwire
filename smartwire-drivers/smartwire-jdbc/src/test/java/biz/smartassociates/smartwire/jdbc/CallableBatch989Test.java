package biz.smartassociates.smartwire.jdbc;

import java.sql.*;

/**
 * #989: CallableStatement.addBatch / executeBatch. Offline, no appliance.
 * An NPS CALL returns one row of one column (the RETURN value), so each
 * element of a batch of calls counts as SUCCESS_NO_INFO. A REFTABLE result
 * (more rows or columns) and a server error give BatchUpdateException with
 * the counts of the calls before it. {? = call} is refused (an OUT parameter).
 * Each check fails without the #989 change.
 */
public class CallableBatch989Test {
    static int checks;
    static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError("FAIL " + what);
        checks++;
    }

    public static void main(String[] a) throws Exception {
        batchOfCalls();
        reftable();
        serverError();
        outParameter();
        System.out.println("[OK] CallableBatch989Test: " + checks + " checks passed");
    }

    static void batchOfCalls() throws Exception {
        FakeWire f = new FakeWire();
        for (int i = 1; i <= 3; i++) f.select("P", "0").Z();
        f.select("P", "0").Z().select("P", "0").Z();
        SmartWireConnection c = f.connection();
        try (CallableStatement cs = c.prepareCall("{call p(?)}")) {
            for (int i = 1; i <= 3; i++) { cs.setInt(1, i); cs.addBatch(); }
            int[] n = cs.executeBatch();
            check(n.length == 3, "three counts, got " + n.length);
            for (int k : n) check(k == Statement.SUCCESS_NO_INFO, "each call counts as SUCCESS_NO_INFO, got " + k);
            check(f.queries().equals(java.util.List.of("CALL p( 1)", "CALL p( 2)", "CALL p( 3)")), "the calls in order: " + f.queries());
            // JDBC: the batch is empty after executeBatch.
            check(cs.executeBatch().length == 0, "the batch is empty after executeBatch");
            // executeLargeBatch gives the same counts as longs.
            cs.setInt(1, 4); cs.addBatch();
            cs.setInt(1, 5); cs.addBatch();
            long[] l = cs.executeLargeBatch();
            check(l.length == 2 && l[0] == Statement.SUCCESS_NO_INFO && l[1] == Statement.SUCCESS_NO_INFO, "executeLargeBatch");
            // No return value after a batch.
            try { cs.getInt(1); check(false, "getInt after a batch must throw"); }
            catch (SQLException e) { checks++; }
        }
    }

    static void reftable() throws Exception {
        // The second call returns two rows (a RETURNS REFTABLE procedure): a
        // result set, which a batch refuses. The first call ran.
        FakeWire f = new FakeWire();
        f.select("P", "0").Z();
        f.P().T("A").D("1").D("2").C("SELECT").Z();
        SmartWireConnection c = f.connection();
        try (CallableStatement cs = c.prepareCall("{call p(?)}")) {
            cs.setInt(1, 1); cs.addBatch();
            cs.setInt(1, 2); cs.addBatch();
            try { cs.executeBatch(); check(false, "a REFTABLE result in a batch must throw"); }
            catch (BatchUpdateException e) {
                check("0A000".equals(e.getSQLState()), "REFTABLE: SQLSTATE 0A000, got " + e.getSQLState());
                int[] n = e.getUpdateCounts();
                check(n.length == 1 && n[0] == Statement.SUCCESS_NO_INFO, "REFTABLE: the count of the call before it");
            }
        }
        // Two columns in one row: also a result set.
        FakeWire g = new FakeWire();
        g.P().T("A", "B").D("1", "2").C("SELECT").Z();
        try (CallableStatement cs = g.connection().prepareCall("{call p()}")) {
            cs.addBatch();
            try { cs.executeBatch(); check(false, "two columns must throw"); }
            catch (BatchUpdateException e) { check("0A000".equals(e.getSQLState()) && e.getUpdateCounts().length == 0, "two columns: 0A000, no counts"); }
        }
        // No row (a CALL that gives an empty set): a result set too, never a count.
        FakeWire h = new FakeWire();
        h.P().T("P").C("SELECT").Z();
        try (CallableStatement cs = h.connection().prepareCall("{call p()}")) {
            cs.addBatch();
            try { cs.executeBatch(); check(false, "no row must throw"); }
            catch (BatchUpdateException e) { check("0A000".equals(e.getSQLState()), "no row: 0A000, got " + e.getSQLState()); }
        }
    }

    static void serverError() throws Exception {
        // Inside a transaction: call 2 fails on the server. The count of call 1
        // is in the exception, the server SQLSTATE stays, and the transaction is failed.
        FakeWire f = new FakeWire().C("BEGIN").Z();
        f.select("P", "0").Z();
        f.P().E("Divide by 0").Z();
        f.C("ROLLBACK").Z();
        SmartWireConnection c = f.connection();
        c.setAutoCommit(false);
        try (CallableStatement cs = c.prepareCall("{call p(?)}")) {
            cs.setInt(1, 1); cs.addBatch();
            cs.setInt(1, 0); cs.addBatch();
            try { cs.executeBatch(); check(false, "a server error must throw"); }
            catch (BatchUpdateException e) {
                check("22012".equals(e.getSQLState()), "server error: SQLSTATE 22012, got " + e.getSQLState());
                check(e.getUpdateCounts().length == 1 && e.getUpdateCounts()[0] == Statement.SUCCESS_NO_INFO, "server error: one count before it");
                check(String.valueOf(e.getMessage()).contains("ran in the transaction"), "server error: the message says the call before it ran: " + e.getMessage());
            }
            check(c.transactionFailed(), "server error: the transaction is failed");
        }
        c.rollback();
        check(!c.inTransaction(), "rollback() ends the transaction");
    }

    static void outParameter() throws Exception {
        FakeWire f = new FakeWire();
        try (CallableStatement cs = f.connection().prepareCall("{? = call p(?)}")) {
            cs.registerOutParameter(1, Types.INTEGER);
            cs.setInt(2, 1);
            try { cs.addBatch(); check(false, "{? = call} addBatch must throw"); }
            catch (SQLException e) {
                check("0A000".equals(e.getSQLState()) && e.getMessage().contains("{call p(...)}"), "{? = call}: 0A000 and the advice: " + e.getMessage());
            }
            check(cs.executeBatch().length == 0, "{? = call}: nothing in the batch");
        }
        check(f.queries().isEmpty(), "{? = call}: nothing was sent");
    }
}
