package biz.smartassociates.smartwire.jdbc;

import java.sql.SQLException;
import java.sql.Statement;

/**
 * Offline checks for #249 against a fake server (a real WireConnection over
 * a scripted answer stream):
 * (a) the server answers COMMIT with the tag ROLLBACK: commit(),
 *     setAutoCommit(true) and COMMIT / COMMIT WORK / END sent as SQL text
 *     throw 40000 "rolled back, not committed";
 * (b) the server closes the socket after it reads COMMIT: commit(),
 *     setAutoCommit(true) and SQL text COMMIT throw 08007 "commit outcome
 *     unknown", and the driver sends no ROLLBACK on the dead socket;
 * (c) a server error answer to COMMIT (the outcome is known) stays 40000.
 */
public class Commit249Test {
    static int checks;

    interface Action { void run() throws Exception; }

    public static void main(String[] args) throws Exception {
        // ---- (a) COMMIT answered with ROLLBACK ----
        {
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z().C("ROLLBACK").Z();
            SmartWireConnection c = f.connection();
            c.setAutoCommit(false);
            c.statementQuery("INSERT INTO t VALUES (1)");
            state("commit() answered ROLLBACK", "40000", "rolled back, not committed", c::commit);
            expect("commit() answered ROLLBACK: no transaction is open", !c.inTransaction());
            expect("commit() answered ROLLBACK: the driver sent only COMMIT after the INSERT",
                f.queries().toString().equals("[BEGIN, INSERT INTO t VALUES (1), COMMIT]"));
        }
        {
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z().C("ROLLBACK").Z();
            SmartWireConnection c = f.connection();
            c.setAutoCommit(false);
            c.statementQuery("INSERT INTO t VALUES (1)");
            state("setAutoCommit(true) answered ROLLBACK", "40000", "rolled back, not committed", () -> c.setAutoCommit(true));
        }
        for (String text : new String[]{"COMMIT", "commit work", "END", "/* x */ end transaction"}) {
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z().C("ROLLBACK").Z();
            SmartWireConnection c = f.connection();
            c.setAutoCommit(false);
            try (Statement st = c.createStatement()) {
                st.execute("INSERT INTO t VALUES (1)");
                state("SQL '" + text + "' answered ROLLBACK", "40000", "rolled back, not committed", () -> st.execute(text));
            }
            expect("SQL '" + text + "' answered ROLLBACK: no transaction is open", !c.inTransaction());
        }
        {
            // A ROLLBACK the text asked for is not an error.
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z().C("ROLLBACK").Z();
            SmartWireConnection c = f.connection();
            c.setAutoCommit(false);
            try (Statement st = c.createStatement()) {
                st.execute("INSERT INTO t VALUES (1)");
                st.execute("ROLLBACK");
                expect("SQL ROLLBACK answered ROLLBACK: no error", !c.inTransaction());
            }
        }

        // ---- (b) the server closes the socket after it reads COMMIT ----
        {
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z();   // then end of stream: EOF on the COMMIT answer
            SmartWireConnection c = f.connection();
            c.setAutoCommit(false);
            c.statementQuery("INSERT INTO t VALUES (1)");
            state("commit() with a lost connection", "08007", "outcome", c::commit);
            expect("lost connection: no ROLLBACK on the dead socket",
                f.queries().toString().equals("[BEGIN, INSERT INTO t VALUES (1), COMMIT]"));
            expect("lost connection: the connection is closed", c.isClosed());
        }
        {
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z();
            SmartWireConnection c = f.connection();
            c.setAutoCommit(false);
            c.statementQuery("INSERT INTO t VALUES (1)");
            state("setAutoCommit(true) with a lost connection", "08007", "outcome", () -> c.setAutoCommit(true));
            expect("setAutoCommit(true) lost: no ROLLBACK",
                f.queries().toString().equals("[BEGIN, INSERT INTO t VALUES (1), COMMIT]"));
        }
        for (String text : new String[]{"COMMIT", "END"}) {
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z();
            SmartWireConnection c = f.connection();
            c.setAutoCommit(false);
            try (Statement st = c.createStatement()) {
                st.execute("INSERT INTO t VALUES (1)");
                state("SQL '" + text + "' with a lost connection", "08007", "outcome", () -> st.execute(text));
            }
        }

        // ---- (c) a server error answer to COMMIT: the outcome is known ----
        {
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z().E("commit refused").Z().C("ROLLBACK").Z();
            SmartWireConnection c = f.connection();
            c.setAutoCommit(false);
            c.statementQuery("INSERT INTO t VALUES (1)");
            state("commit() answered with a server error", "40000", "rolled back", c::commit);
            expect("server error: the driver ended the transaction with ROLLBACK",
                f.queries().toString().equals("[BEGIN, INSERT INTO t VALUES (1), COMMIT, ROLLBACK]"));
            expect("server error: the connection stays open", !c.isClosed());
        }

        System.out.println("Commit249Test: " + checks + " checks passed");
    }

    private static void state(String what, String sqlState, String text, Action a) {
        try { a.run(); } catch (SQLException e) {
            String m = String.valueOf(e.getMessage());
            if (sqlState.equals(e.getSQLState()) && m.contains(text)) { pass(what + " throws " + sqlState); return; }
            fail(what + ": SQLSTATE " + e.getSQLState() + ", want " + sqlState + " with '" + text + "' (" + m + ")");
        } catch (Exception e) { fail(what + ": got " + e); }
        fail(what + ": no exception");
    }

    private static void expect(String what, boolean ok) { if (!ok) fail(what); pass(what); }
    private static void pass(String what) { checks++; System.out.println("[ok] " + what); }
    private static void fail(String what) { System.out.println("[FAIL] " + what); System.exit(1); }
}
