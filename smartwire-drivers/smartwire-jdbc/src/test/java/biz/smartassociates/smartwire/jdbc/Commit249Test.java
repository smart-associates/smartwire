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

        reviewFixes();
        commitIgnored282();
        System.out.println("Commit249Test: " + checks + " checks passed");
    }

    static String kws(String sql) { return biz.smartassociates.smartwire.jdbc.proto.SqlLexer.txControls(sql).toString(); }

    /** S1 and S4 of the review of PR #278. */
    static void reviewFixes() throws Exception {
        // S1: BEGIN_PROC counts only as a top-level word of CREATE [OR REPLACE] PROCEDURE.
        expect("lexer: begin_proc in an identifier is not a procedure body",
            kws("INSERT INTO t(begin_proc_ts) VALUES (1); COMMIT").equals("[COMMIT]"));
        expect("lexer: BEGIN_PROC in a line comment is not a procedure body",
            kws("COMMIT; ROLLBACK; -- BEGIN_PROC").equals("[COMMIT, ROLLBACK]"));
        expect("lexer: BEGIN_PROC in a literal is not a procedure body",
            kws("INSERT INTO t VALUES ('BEGIN_PROC'); COMMIT").equals("[COMMIT]"));
        String proc = "CREATE OR REPLACE PROCEDURE p() RETURNS INT LANGUAGE NZPLSQL AS BEGIN_PROC\n"
            + "BEGIN\n  COMMIT;\n  ROLLBACK;\n  RETURN 1;\nEND;\nEND_PROC";
        expect("lexer: the statements of a procedure body do not count", kws(proc).equals("[]"));
        expect("lexer: a statement after the procedure counts", kws(proc + "; COMMIT").equals("[COMMIT]"));
        expect("lexer: CREATE PROCEDURE without OR REPLACE", kws("create procedure p() returns int language nzplsql as begin_proc begin commit; end; end_proc").equals("[]"));
        expect("txControl (#188): an identifier begin_proc_x does not hide the COMMIT",
            "COMMIT".equals(biz.smartassociates.smartwire.jdbc.proto.SqlLexer.txControl("SELECT begin_proc_x FROM t; COMMIT")));
        {
            // "COMMIT; ROLLBACK; -- BEGIN_PROC" answered COMMIT, ROLLBACK: the text asked for the ROLLBACK, no error.
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z().C("COMMIT").C("ROLLBACK").Z();
            SmartWireConnection c = f.connection();
            c.setAutoCommit(false);
            try (Statement st = c.createStatement()) {
                st.execute("INSERT INTO t VALUES (1)");
                st.execute("COMMIT; ROLLBACK; -- BEGIN_PROC");
                expect("S1: 'COMMIT; ROLLBACK; -- BEGIN_PROC' is no error", !c.inTransaction());
            }
        }
        {
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").C("ROLLBACK").Z();
            SmartWireConnection c = f.connection();
            c.setAutoCommit(false);
            try (Statement st = c.createStatement()) {
                state("S1: 'INSERT ... begin_proc_ts ...; COMMIT' answered ROLLBACK", "40000", "rolled back, not committed",
                    () -> st.execute("INSERT INTO t(begin_proc_ts) VALUES (1); COMMIT"));
            }
        }
        // S4: a server error answer to a text COMMIT on a live socket: 40000, then ROLLBACK.
        for (String text : new String[]{"COMMIT", "commit work"}) {
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z().E("commit refused").Z().C("ROLLBACK").Z();
            SmartWireConnection c = f.connection();
            c.setAutoCommit(false);
            try (Statement st = c.createStatement()) {
                st.execute("INSERT INTO t VALUES (1)");
                state("S4: SQL '" + text + "' answered with a server error", "40000", "not committed", () -> st.execute(text));
            }
            expect("S4: '" + text + "': the driver ended the transaction with ROLLBACK",
                f.queries().toString().equals("[BEGIN, INSERT INTO t VALUES (1), " + text + ", ROLLBACK]"));
            expect("S4: '" + text + "': no transaction is open, the connection is open", !c.inTransaction() && !c.isClosed());
        }
        {
            // An error AFTER the COMMIT of the text (the COMMIT tag came): the data is committed, never 40000.
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z().C("COMMIT").E("boom").Z();
            SmartWireConnection c = f.connection();
            c.setAutoCommit(false);
            try (Statement st = c.createStatement()) {
                st.execute("INSERT INTO t VALUES (1)");
                try { st.execute("COMMIT; SELECT bad"); expect("S4: error after the COMMIT throws", false); }
                catch (SQLException e) { expect("S4: an error after a COMMIT that ended is not 40000 (" + e.getSQLState() + ")", !"40000".equals(e.getSQLState())); }
            }
        }
    }

    /** #282: the tag COMMIT with the NOTICE "COMMIT ignored" is a rolled-back COMMIT (40000). */
    static void commitIgnored282() throws Exception {
        String notice = "transaction is aborted, COMMIT ignored; now accepting queries";
        {
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z().N(notice).C("COMMIT").Z();
            SmartWireConnection c = f.connection();
            c.setAutoCommit(false);
            c.statementQuery("INSERT INTO t VALUES (1)");
            state("#282: commit() answered COMMIT with the notice", "40000", "COMMIT ignored", c::commit);
            expect("#282: commit(): no transaction is open", !c.inTransaction());
        }
        {
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z().N(notice.toUpperCase()).C("COMMIT").Z();
            SmartWireConnection c = f.connection();
            c.setAutoCommit(false);
            c.statementQuery("INSERT INTO t VALUES (1)");
            state("#282: setAutoCommit(true), notice in upper case", "40000", "COMMIT IGNORED", () -> c.setAutoCommit(true));
        }
        for (String text : new String[]{"COMMIT", "commit work", "INSERT INTO t VALUES (2); COMMIT"}) {
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z();
            if (text.startsWith("INSERT")) f.C("INSERT 0 1");
            f.N(notice).C("COMMIT").Z();
            SmartWireConnection c = f.connection();
            c.setAutoCommit(false);
            try (Statement st = c.createStatement()) {
                st.execute("INSERT INTO t VALUES (1)");
                state("#282: SQL '" + text + "' answered COMMIT with the notice", "40000", "COMMIT ignored", () -> st.execute(text));
            }
        }
        {
            // Another notice on a COMMIT is no error; the same notice text on a statement with no COMMIT is not checked.
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z().N("some other notice").C("COMMIT").Z();
            SmartWireConnection c = f.connection();
            c.setAutoCommit(false);
            c.statementQuery("INSERT INTO t VALUES (1)");
            c.commit();
            expect("#282: a COMMIT with another notice commits", !c.inTransaction());
        }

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
