package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.List;

/**
 * Offline checks for #151: every NOTICE of a statement becomes an SQLWarning
 * in the chain of the Statement (SQLSTATE 01000, the text without the
 * "NOTICE:" prefix); a notice of a connection-level call (commit, rollback,
 * the BEGIN that the driver sends) goes to the chain of the Connection. The
 * next execute clears the Statement chain. NPS sends the text as
 * "NOTICE:  text\n" (raw-wire capture, NPS 7.2 and 11.2). The live proof is
 * StatementE2E.
 */
public class Warnings151Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        String plan = "QUERY PLAN:\n\n\n\nQUERY PLANTEXT:\n\nSequential Scan table \"T\" (cost=0.0..0.0 rows=3 width=4 conf=100)";
        FakeWire f = new FakeWire();
        f.N("Output style is ISO, substyle is US").C("SHOW VARIABLE").Z()   // SHOW
         .N(plan).C("EXPLAIN").Z()                                          // EXPLAIN
         .select("A", "1").Z();                                             // no notice
        for (int i = 1; i <= 101; i++) f.N("n" + i);                        // 101 notices
        f.C("GROOM TABLE").Z();
        f.N("before the error").E("boom").Z();                              // notice, then an error
        SmartWireConnection c = f.connection();
        try (Statement st = c.createStatement()) {
            st.execute("SHOW DATESTYLE");
            SQLWarning w = st.getWarnings();
            expect("SHOW: the answer is a warning", w != null && "Output style is ISO, substyle is US".equals(w.getMessage()),
                w == null ? "null" : "'" + w.getMessage() + "'");
            expect("SHOW: SQLSTATE 01000", "01000".equals(w.getSQLState()), w.getSQLState());
            expect("SHOW: one warning only", w.getNextWarning() == null, "");
            expect("SHOW: the connection chain is empty", c.getWarnings() == null, "");

            st.execute("EXPLAIN SELECT * FROM T");
            w = st.getWarnings();
            expect("EXPLAIN: the whole plan is the warning text", w != null && plan.equals(w.getMessage()), w == null ? "null" : w.getMessage());

            st.executeQuery("SELECT 1");
            expect("the next execute clears the chain", st.getWarnings() == null, "");

            st.execute("GROOM TABLE T");
            int n = 0; String firstMsg = null, lastMsg = null;
            for (SQLWarning x = st.getWarnings(); x != null; x = x.getNextWarning()) { if (n++ == 0) firstMsg = x.getMessage(); lastMsg = x.getMessage(); }
            expect("101 notices: the newest 100 are kept", n == 100 && "n2".equals(firstMsg) && "n101".equals(lastMsg), n + " " + firstMsg + ".." + lastMsg);
            st.clearWarnings();
            expect("clearWarnings() empties the chain", st.getWarnings() == null, "");

            try { st.execute("BAD"); fail("the error did not throw"); } catch (SQLException e) { /* expected */ }
            w = st.getWarnings();
            expect("a notice before an error stays readable", w != null && "before the error".equals(w.getMessage()), w == null ? "null" : w.getMessage());
        }

        // Connection-level: the notice of commit() goes to the Connection chain, never to a Statement.
        FakeWire g = new FakeWire();
        g.N("BEGIN note").C("BEGIN").Z()                     // the BEGIN the driver sends
         .C("INSERT 0 1").Z()
         .N("COMMIT note").C("COMMIT").Z();
        SmartWireConnection gc = g.connection();
        gc.setAutoCommit(false);
        try (Statement st = gc.createStatement()) {
            st.execute("INSERT INTO t VALUES (1)");
            expect("statement chain has no BEGIN notice", st.getWarnings() == null, st.getWarnings() == null ? "" : st.getWarnings().getMessage());
            gc.commit();
            SQLWarning w = gc.getWarnings();
            expect("connection chain: BEGIN note, then COMMIT note",
                w != null && "BEGIN note".equals(w.getMessage()) && w.getNextWarning() != null
                    && "COMMIT note".equals(w.getNextWarning().getMessage()), w == null ? "null" : w.getMessage());
            gc.clearWarnings();
            expect("connection clearWarnings() empties the chain", gc.getWarnings() == null, "");
        }

        // A statement refused in a failed transaction (#140) shows no old notice.
        FakeWire t = new FakeWire();
        t.C("BEGIN").Z().N("old notice").E("boom").Z();
        SmartWireConnection tc = t.connection();
        tc.setAutoCommit(false);
        try (Statement st = tc.createStatement()) {
            try { st.execute("BAD"); } catch (SQLException e) { /* expected */ }
            try { st.execute("SELECT 1"); fail("no 25P02"); } catch (SQLException e) { expect("refused statement throws 25P02", "25P02".equals(e.getSQLState()), e.getSQLState()); }
            expect("refused statement: no stale warning", st.getWarnings() == null, st.getWarnings() == null ? "" : st.getWarnings().getMessage());
            expect("refused statement: nothing sent", t.queries().equals(List.of("BEGIN", "BAD")), t.queries().toString());
        }

        // Closed objects: getWarnings() throws (JDBC).
        Statement cl = c.createStatement(); cl.close();
        try { cl.getWarnings(); fail("closed statement getWarnings() did not throw"); }
        catch (SQLException e) { expect("closed statement: getWarnings() throws", true, ""); }
        System.out.println("Warnings151Test: " + checks + " checks passed");
    }

    static void expect(String what, boolean ok, String detail) {
        if (!ok) fail(what + ": " + detail);
        checks++;
        System.out.println("[ok] " + what);
    }
    static void fail(String what) { System.out.println("[FAIL] " + what); System.exit(1); }
}
