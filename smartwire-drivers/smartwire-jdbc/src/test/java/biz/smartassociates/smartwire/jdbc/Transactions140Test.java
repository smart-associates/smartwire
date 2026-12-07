package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.io.IOException;
import java.sql.Connection;
import java.sql.SQLException;
import java.util.ArrayList;
import java.util.List;

/**
 * Offline checks for #140: the transaction state machine of
 * SmartWireConnection against a fake server that acts as NPS 11.2 was
 * measured to act: after an error inside a transaction it answers later
 * statements with "*ABORT STATE*" and does nothing, and COMMIT answers
 * "COMMIT" but rolls back.
 *
 * The live proof on NPS 7.2 and 11.2 is TransactionsE2E.
 */
public class Transactions140Test {

    /** A fake NPS session: counts the rows that are really committed. */
    static final class FakeNps implements SmartWireConnection.Sender {
        final List<String> sent = new ArrayList<>();
        final List<String> tags = new ArrayList<>();
        boolean inTx, aborted;
        int pending, committed;

        @Override public WireConnection.Result send(String sql) throws IOException {
            sent.add(sql);
            tags.clear();
            String q = sql.trim().toUpperCase();
            if (q.equals("BEGIN")) { inTx = true; tags.add("BEGIN"); }
            else if (q.equals("COMMIT")) { if (!aborted) committed += pending; end(); tags.add("COMMIT"); }
            else if (q.startsWith("ROLLBACK")) { end(); tags.add("ROLLBACK"); }
            else if (q.equals("FAIL")) { if (inTx) aborted = true; throw new IOException("query error: ERROR:  boom"); }
            else if (q.equals("IGNORED")) { tags.add(SmartWireConnection.ABORT_STATE); }
            else if (aborted) { tags.add(SmartWireConnection.ABORT_STATE); }
            else if (q.startsWith("SELECT")) { tags.add("SELECT"); }
            else { if (inTx) pending++; else committed++; tags.add("INSERT 0 1"); }
            WireConnection.Result r = new WireConnection.Result(new String[]{"?COLUMN?"}, new int[]{23});
            r.rows.add(new String[]{"1"});
            return r;
        }
        private void end() { inTx = false; aborted = false; pending = 0; }
        @Override public List<String> tags() { return tags; }
    }

    private static int checks;

    public static void main(String[] args) throws Exception {
        FakeNps nps = new FakeNps();
        SmartWireConnection c = new SmartWireConnection(nps);

        // ---- auto-commit (default): no BEGIN, commit/rollback refused ----
        c.statementQuery("INSERT 1");
        expect("auto-commit: no BEGIN", nps.sent.toString(), "[INSERT 1]");
        expect("auto-commit: row committed", nps.committed, 1);
        state("commit() in auto-commit", "25000", c::commit);
        state("rollback() in auto-commit", "25000", c::rollback);

        // ---- manual commit ----
        c.setAutoCommit(false);
        expect("setAutoCommit(false) sends nothing", nps.sent.size(), 1);
        c.metaQuery("SELECT 1");
        expect("metadata outside a transaction opens none", nps.sent.get(nps.sent.size() - 1), "SELECT 1");
        expect("metadata: still no transaction", String.valueOf(c.inTransaction()), "false");
        nps.sent.clear();
        c.commit();
        expect("commit() with no transaction sends nothing", nps.sent.toString(), "[]");
        c.statementQuery("INSERT 2");
        expect("first statement opens the transaction", nps.sent.toString(), "[BEGIN, INSERT 2]");
        c.commit();
        expect("commit() commits", nps.committed, 2);
        nps.sent.clear();
        c.statementQuery("INSERT 3");
        expect("the NEXT transaction opens again (the #146 defect)", nps.sent.toString(), "[BEGIN, INSERT 3]");
        c.rollback();
        expect("rollback() undoes the second transaction", nps.committed, 2);

        // ---- a failed statement: throw until rollback ----
        c.statementQuery("INSERT 4");
        try { c.statementQuery("FAIL"); fail("FAIL did not throw"); } catch (IOException e) { pass("the failing statement throws"); }
        nps.sent.clear();
        state("next statement in the failed transaction", "25P02", () -> c.statementQuery("INSERT 5"));
        state("metadata in the failed transaction", "25P02", () -> c.metaQuery("SELECT 1"));
        expect("nothing was sent in the failed state", nps.sent.toString(), "[]");
        expect("isValid() is true and sends nothing", String.valueOf(c.isValid(1)) + nps.sent, "true[]");
        state("commit() of the failed transaction", "40000", c::commit);
        expect("commit() sent ROLLBACK, not COMMIT", nps.sent.toString(), "[ROLLBACK]");
        expect("nothing of the failed transaction committed", nps.committed, 2);
        nps.sent.clear();
        c.statementQuery("INSERT 6");
        expect("after the failure a fresh transaction opens", nps.sent.toString(), "[BEGIN, INSERT 6]");
        c.commit();
        expect("the fresh transaction commits", nps.committed, 3);

        // ---- ROLLBACK as SQL text ends a failed transaction ----
        c.statementQuery("INSERT 7");
        try { c.statementQuery("FAIL"); } catch (IOException e) { /* expected */ }
        c.statementQuery("rollback work");
        expect("SQL ROLLBACK in the failed state is sent", nps.sent.get(nps.sent.size() - 1), "rollback work");
        expect("SQL ROLLBACK ends the transaction", String.valueOf(c.inTransaction()), "false");
        expect("SQL ROLLBACK: nothing committed", nps.committed, 3);

        // ---- the *ABORT STATE* safety net ----
        state("a statement the server ignored", "25P02", () -> c.statementQuery("IGNORED"));
        c.rollback();

        // ---- setAutoCommit(true) commits ----
        c.statementQuery("INSERT 8");
        c.setAutoCommit(true);
        expect("setAutoCommit(true) commits the open transaction", nps.committed, 4);
        expect("auto-commit again: no transaction", String.valueOf(c.inTransaction()), "false");

        // ---- BEGIN as SQL text in auto-commit mode is tracked ----
        c.statementQuery("BEGIN");
        try { c.statementQuery("FAIL"); } catch (IOException e) { /* expected */ }
        state("after BEGIN text and an error, the next statement", "25P02", () -> c.statementQuery("INSERT 9"));
        c.statementQuery("ROLLBACK");

        // ---- isolation ----
        c.setTransactionIsolation(Connection.TRANSACTION_READ_COMMITTED);
        expect("READ COMMITTED runs as SERIALIZABLE", c.getTransactionIsolation(), Connection.TRANSACTION_SERIALIZABLE);
        state("TRANSACTION_NONE", "HY024", () -> c.setTransactionIsolation(Connection.TRANSACTION_NONE));
        state("unknown isolation level", "HY024", () -> c.setTransactionIsolation(99));

        System.out.println("Transactions140Test: " + checks + " checks passed");
    }

    interface Action { void run() throws Exception; }

    private static void state(String what, String sqlState, Action a) {
        try { a.run(); } catch (SQLException e) {
            if (sqlState.equals(e.getSQLState())) { pass(what + " throws " + sqlState); return; }
            fail(what + ": SQLSTATE " + e.getSQLState() + ", want " + sqlState + " (" + e.getMessage() + ")");
        } catch (Exception e) { fail(what + ": got " + e); }
        fail(what + ": no exception");
    }

    private static void expect(String what, Object got, Object want) {
        if (!String.valueOf(want).equals(String.valueOf(got))) fail(what + ": got [" + got + "], want [" + want + "]");
        pass(what);
    }

    private static void pass(String what) { checks++; System.out.println("[ok] " + what); }

    private static void fail(String what) { System.out.println("[FAIL] " + what); System.exit(1); }
}
