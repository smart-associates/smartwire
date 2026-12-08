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

    /** A fake NPS session: counts the rows that are really committed. ';' splits statements. */
    static final class FakeNps implements SmartWireConnection.Sender {
        final List<String> sent = new ArrayList<>();
        boolean inTx, aborted, failCommit, commitNoTag, failBegin, xdbDenied, dead;
        int pending, committed;
        String txTag; int after; boolean abortState;

        @Override public WireConnection.Result send(String sql) throws IOException {
            sent.add(sql);
            txTag = null; after = 0; abortState = false;
            if (dead) throw new IOException("Connection reset");
            for (String part : sql.split(";")) one(part.trim().toUpperCase());
            WireConnection.Result r = new WireConnection.Result(new String[]{"A", "B"}, new int[]{25, 25});
            r.rows.add(new String[]{"X", "Y"});
            return r;
        }
        private void one(String q) throws IOException {
            if (q.equals("BEGIN")) { if (failBegin) throw new IOException("Query was cancelled"); inTx = true; tx("BEGIN"); }
            else if (q.equals("COMMIT")) {
                if (failCommit) throw new IOException("Connection reset during COMMIT");
                if (commitNoTag) { tag(); return; }
                if (!aborted) committed += pending; end(); tx("COMMIT");
            }
            else if (q.startsWith("ROLLBACK")) { end(); tx("ROLLBACK"); }
            else if (q.equals("FAIL")) { if (inTx) aborted = true; throw new IOException("query error: ERROR:  boom"); }
            else if (q.contains("_XDB") && xdbDenied) { if (inTx) aborted = true; throw new IOException("ERROR:  Permission denied on \"_V_SCHEMA_XDB\""); }
            else if (q.equals("IGNORED") || aborted) { abortState = true; tag(); }
            else if (q.startsWith("SELECT")) tag();
            else { if (inTx) pending++; else committed++; tag(); }
        }
        private void tx(String t) { txTag = t; after = 0; }
        private void tag() { after++; }
        private void end() { inTx = false; aborted = false; pending = 0; }
        @Override public String txTag() { return txTag; }
        @Override public int tagsAfterTx() { return after; }
        @Override public boolean abortState() { return abortState; }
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
        expect("isValid() is true and only probes the socket", String.valueOf(c.isValid(1)) + nps.sent, "true[SELECT 1]");
        nps.sent.clear();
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

        // ---- COMMIT as SQL text in a failed transaction: like commit() (coordinator rule) ----
        for (String text : new String[]{"COMMIT", "commit work", "  /* c */ COMMIT;"}) {
            c.statementQuery("INSERT 8");
            try { c.statementQuery("FAIL"); } catch (IOException e) { /* expected */ }
            nps.sent.clear();
            state("SQL '" + text + "' in the failed transaction", "40000", () -> c.statementQuery(text));
            expect("SQL '" + text + "' sent ROLLBACK, not COMMIT", nps.sent.toString(), "[ROLLBACK]");
            expect("SQL '" + text + "' closed the transaction", String.valueOf(c.inTransaction()), "false");
            expect("SQL '" + text + "': nothing committed", nps.committed, 3);
            nps.sent.clear();
            c.statementQuery("INSERT 9");
            expect("SQL '" + text + "': the next statement opens a fresh transaction", nps.sent.toString(), "[BEGIN, INSERT 9]");
            c.rollback();
        }
        expect("isCommit: COMMITTED is not COMMIT", String.valueOf(SmartWireConnection.isCommit("COMMITTED")), "false");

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

        // ---- review fixes ----
        reviewFixes();
        System.out.println("Transactions140Test: " + checks + " checks passed");
    }

    static void reviewFixes() throws Exception {
        // Multi-statement text: "BEGIN; FAIL" leaves a failed transaction.
        FakeNps nps = new FakeNps();
        SmartWireConnection c = new SmartWireConnection(nps);
        try { c.statementQuery("BEGIN; FAIL"); fail("BEGIN; FAIL did not throw"); } catch (IOException e) { /* expected */ }
        state("after BEGIN; FAIL the next statement", "25P02", () -> c.statementQuery("INSERT 1"));
        // rollback() ends a transaction that SQL text opened, also in auto-commit mode.
        c.rollback();
        expect("rollback() in auto-commit ends a SQL-text transaction", String.valueOf(c.inTransaction()), "false");

        // A COMMIT in the SQL text, then more statements: they ran outside the transaction.
        c.setAutoCommit(false);
        c.statementQuery("INSERT a; COMMIT; INSERT b");
        expect("mid-text COMMIT ends the transaction", String.valueOf(c.inTransaction()), "false");
        expect("mid-text COMMIT: the statement after it was committed by the server", nps.committed, 2);
        nps.sent.clear();
        c.statementQuery("INSERT c");
        expect("after a mid-text COMMIT the next statement opens a transaction", nps.sent.toString(), "[BEGIN, INSERT c]");

        // COMMIT fails on the wire with no server answer: the outcome is
        // unknown (#249: 08007, never 40000). The fake socket stays open, so
        // the driver still ends the transaction with ROLLBACK.
        nps.failCommit = true;
        nps.sent.clear();
        state("COMMIT that fails on the wire", "08007", c::commit);
        expect("a failed COMMIT is followed by ROLLBACK", nps.sent.toString(), "[COMMIT, ROLLBACK]");
        expect("after a failed COMMIT no transaction is open", String.valueOf(c.inTransaction()), "false");
        nps.failCommit = false;

        // COMMIT that does not end the transaction.
        c.statementQuery("INSERT d");
        nps.commitNoTag = true;
        state("COMMIT with no COMMIT tag", "40000", c::commit);
        nps.commitNoTag = false;
        c.rollback();

        // A failure of the implicit BEGIN stays an IOException (a timeout must read as a timeout).
        nps.failBegin = true;
        try { c.statementQuery("INSERT e"); fail("failed BEGIN did not throw"); }
        catch (IOException e) { pass("a cancelled BEGIN throws IOException (" + e.getMessage() + ")"); }
        catch (SQLException e) { fail("a cancelled BEGIN threw SQLException: " + e.getMessage()); }
        nps.failBegin = false;

        // isValid() in a failed transaction checks the socket.
        c.statementQuery("INSERT f");
        try { c.statementQuery("FAIL"); } catch (IOException e) { /* expected */ }
        expect("isValid() in a failed transaction: live socket", String.valueOf(c.isValid(1)), "true");
        nps.dead = true;
        expect("isValid() in a failed transaction: dead socket", String.valueOf(c.isValid(1)), "false");
        nps.dead = false;
        c.rollback();

        // ROLLBACK after comments is accepted in the failed state.
        expect("isRollback with a line comment", String.valueOf(SmartWireConnection.isRollback("-- x\n  rollback")), "true");
        expect("isRollback with a block comment", String.valueOf(SmartWireConnection.isRollback("/* x */ROLLBACK WORK")), "true");
        expect("isRollback refuses ROLLBACKX", String.valueOf(SmartWireConnection.isRollback("ROLLBACKX")), "false");
        expect("isRollback refuses an unterminated comment", String.valueOf(SmartWireConnection.isRollback("/* ROLLBACK")), "false");

        // The _xdb probe: never inside a transaction; cached after a refusal outside one.
        FakeNps n2 = new FakeNps();
        n2.xdbDenied = true;
        SmartWireConnection c2 = new SmartWireConnection(n2);
        c2.setAutoCommit(false);
        c2.statementQuery("INSERT 1");
        new SmartWireDatabaseMetaData(c2, null).getSchemas(null, null);
        expect("inside a transaction no _xdb probe is sent", String.valueOf(n2.sent.stream().anyMatch(q -> q.contains("_xdb"))), "false");
        c2.commit();
        expect("the transaction survives null-catalog metadata", n2.committed, 1);
        new SmartWireDatabaseMetaData(c2, null).getSchemas(null, null);
        expect("outside a transaction the probe runs once", n2.sent.stream().filter(q -> q.contains("_xdb")).count(), 1);
        new SmartWireDatabaseMetaData(c2, null).getSchemas(null, null);
        expect("the refusal is remembered for the connection", n2.sent.stream().filter(q -> q.contains("_xdb")).count(), 1);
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
