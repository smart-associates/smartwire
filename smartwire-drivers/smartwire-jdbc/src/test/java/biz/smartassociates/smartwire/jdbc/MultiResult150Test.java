package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.List;

/**
 * Offline checks for #150: a multi-statement SQL text gives every row set and
 * every update count in order, through execute(), getResultSet(),
 * getUpdateCount() and getMoreResults(). The frames copy the NPS answers of
 * the raw-wire capture (NPS 7.2 and 11.2, 2026-12-07): a 'P' "blank" before
 * each row set, a 'C' tag after each statement, one 'Z' at the end. The live
 * proof is StatementE2E.
 */
public class MultiResult150Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        // 1. Two row sets.
        FakeWire f = new FakeWire();
        f.select("X", "1").select("Y", "2").Z();
        try (Statement st = f.connection().createStatement()) {
            expect("SELECT;SELECT: execute() returns true", st.execute("SELECT 1 AS x; SELECT 2 AS y"), "");
            ResultSet a = st.getResultSet();
            expect("first row set is x = 1", a.next() && a.getInt(1) == 1 && "X".equals(a.getMetaData().getColumnName(1)), "");
            expect("getMoreResults() returns true for the second row set", st.getMoreResults(), "");
            expect("getMoreResults() closed the first row set", a.isClosed(), "");
            ResultSet b = st.getResultSet();
            expect("second row set is y = 2", b.next() && b.getInt(1) == 2 && "Y".equals(b.getMetaData().getColumnName(1)), "");
            expect("then no more results", !st.getMoreResults() && st.getUpdateCount() == -1 && st.getResultSet() == null, "");
        }

        // 2. An update count, then a row set.
        FakeWire g = new FakeWire();
        g.C("INSERT 0 1").select("COUNT", "5").Z();
        try (Statement st = g.connection().createStatement()) {
            expect("INSERT;SELECT: execute() returns false", !st.execute("INSERT INTO t VALUES (1); SELECT COUNT(*) FROM t"), "");
            expect("INSERT;SELECT: getUpdateCount() = 1", st.getUpdateCount() == 1, String.valueOf(st.getUpdateCount()));
            expect("INSERT;SELECT: getMoreResults() = true", st.getMoreResults(), "");
            ResultSet r = st.getResultSet();
            expect("INSERT;SELECT: the row set has 5", r.next() && r.getInt(1) == 5, "");
            expect("INSERT;SELECT: update count is -1 on a row set", st.getUpdateCount() == -1, "");
            expect("INSERT;SELECT: then no more results", !st.getMoreResults() && st.getUpdateCount() == -1, "");
        }

        // 3. Only update counts; DDL counts 0.
        FakeWire h = new FakeWire();
        h.C("CREATE TABLE").C("INSERT 0 1").C("INSERT 0 3").C("DELETE 2").Z();
        try (Statement st = h.connection().createStatement()) {
            expect("4 updates: execute() returns false", !st.execute("CREATE ...; INSERT ...; INSERT ...; DELETE ..."), "");
            int[] want = {0, 1, 3, 2};
            for (int i = 0; i < want.length; i++) {
                if (i > 0) expect("4 updates: getMoreResults() " + i + " = false", !st.getMoreResults(), "");
                expect("4 updates: count " + i + " = " + want[i], st.getUpdateCount() == want[i], String.valueOf(st.getUpdateCount()));
            }
            expect("4 updates: then -1", !st.getMoreResults() && st.getUpdateCount() == -1, String.valueOf(st.getUpdateCount()));
        }

        // 4. executeQuery() returns the first row set; the rest stays available.
        FakeWire k = new FakeWire();
        k.C("INSERT 0 1").select("A", "7").select("B", "8").Z();
        try (Statement st = k.connection().createStatement()) {
            ResultSet r = st.executeQuery("INSERT ...; SELECT 7; SELECT 8");
            expect("executeQuery: the first row set (7)", r.next() && r.getInt(1) == 7, "");
            expect("executeQuery: getMoreResults() reaches 8", st.getMoreResults() && st.getResultSet().next() && st.getResultSet().getInt(1) == 8, "");
        }

        // 5. KEEP_CURRENT_RESULT keeps the first row set open; CLOSE_ALL_RESULTS closes it.
        FakeWire m = new FakeWire();
        m.select("X", "1").select("Y", "2").C("INSERT 0 1").Z();
        try (Statement st = m.connection().createStatement()) {
            st.execute("SELECT 1; SELECT 2; INSERT ...");
            ResultSet a = st.getResultSet();
            expect("KEEP_CURRENT_RESULT: next row set", st.getMoreResults(Statement.KEEP_CURRENT_RESULT), "");
            expect("KEEP_CURRENT_RESULT: the first stays open and readable", !a.isClosed() && a.next() && a.getInt(1) == 1, "");
            ResultSet b = st.getResultSet();
            expect("CLOSE_ALL_RESULTS: then the update count", !st.getMoreResults(Statement.CLOSE_ALL_RESULTS) && st.getUpdateCount() == 1, "");
            expect("CLOSE_ALL_RESULTS: both row sets are closed", a.isClosed() && b.isClosed(), "");
        }

        // 6. maxRows counts the rows of the whole query, over all row sets (#161, security review).
        FakeWire n = new FakeWire();
        n.P().T("X").D("1").D("2").D("3").C("SELECT").P().T("Y").D("4").D("5").C("SELECT").Z();
        try (Statement st = n.connection().createStatement()) {
            // A test connection has no wire for the Statement to set; the wire cap is what is tested
            // here (MaxRows161Test and MaxRowsE2E cover setMaxRows itself).
            n.wire.maxRows = 2;
            st.execute("SELECT x FROM a; SELECT y FROM b");
            expect("maxRows 2: first row set has 2 rows", rows(st.getResultSet()) == 2, "");
            expect("maxRows 2: the second row set is reported", st.getMoreResults(), "");
            expect("maxRows 2: the second row set has 0 rows (total cap)", rows(st.getResultSet()) == 0, "");
        }

        // 10. More than MAX_STEPS results: an SQLException 54000 names the loss; the connection stays in step.
        FakeWire big = new FakeWire();
        for (int i = 0; i < biz.smartassociates.smartwire.jdbc.proto.WireConnection.MAX_STEPS + 3; i++) big.C("INSERT 0 1");
        big.Z().select("A", "42").Z();
        SmartWireConnection bc = big.connection();
        bc.setAutoCommit(true);
        try (Statement st = bc.createStatement()) {
            try { st.execute("INSERT ...; (10003 statements)"); fail("MAX_STEPS: no exception"); }
            catch (SQLException x) {
                expect("MAX_STEPS: SQLSTATE 54000 and the dropped count", "54000".equals(x.getSQLState()) && x.getMessage().contains("dropped the results of the last 3"),
                    x.getSQLState() + " " + x.getMessage());
            }
            ResultSet r = st.executeQuery("SELECT 42");
            expect("MAX_STEPS: the next query reads its own answer", r.next() && r.getInt(1) == 42, "");
        }

        // 7. An error in statement 2: the error is raised, it says that statement 1 ran,
        //    and the connection stays in step.
        FakeWire e = new FakeWire();
        e.C("INSERT 0 1").E("relation does not exist SWTEST.ADMIN.NOSUCH").Z().select("A", "42").Z();
        SmartWireConnection ec = e.connection();
        try (Statement st = ec.createStatement()) {
            try { st.execute("INSERT INTO t VALUES (1); SELECT * FROM nosuch"); fail("error in statement 2 did not throw"); }
            catch (SQLException x) {
                expect("error in statement 2: the server text is in the message", x.getMessage().contains("relation does not exist"), x.getMessage());
                expect("error in statement 2: the message says 1 statement before it ran",
                    x.getMessage().contains("statement 2 of the SQL text failed") && x.getMessage().contains("1 statement(s) before it ran"), x.getMessage());
            }
            expect("after the error: no result is left", st.getResultSet() == null && st.getUpdateCount() == -1 && !st.getMoreResults(), "");
            ResultSet r = st.executeQuery("SELECT 42");
            expect("after the error: the next query reads its own answer", r.next() && r.getInt(1) == 42, "");
        }

        // 8. #140: in a transaction, an error in statement 2 fails the transaction.
        FakeWire t = new FakeWire();
        t.C("BEGIN").Z().C("INSERT 0 1").E("relation does not exist").Z();
        SmartWireConnection tc = t.connection();
        tc.setAutoCommit(false);
        try (Statement st = tc.createStatement()) {
            try { st.execute("INSERT INTO t VALUES (1); SELECT * FROM nosuch"); fail("tx: no throw"); }
            catch (SQLException x) { expect("tx: statement 2 error is raised", x.getMessage().contains("relation does not exist"), x.getMessage()); }
            try { st.execute("SELECT 1"); fail("tx: the next statement did not throw"); }
            catch (SQLException x) { expect("tx: the next statement throws 25P02", "25P02".equals(x.getSQLState()), x.getSQLState()); }
            List<String> q = t.queries();
            expect("tx: the next statement was not sent", q.equals(List.of("BEGIN", "INSERT INTO t VALUES (1); SELECT * FROM nosuch")), q.toString());
        }

        // 9. A single SELECT is unchanged; executeUpdate() of a DML text returns its count.
        FakeWire s = new FakeWire();
        s.select("A", "1").Z().C("UPDATE 4").Z();
        try (Statement st = s.connection().createStatement()) {
            expect("single SELECT: execute() true, no more results", st.execute("SELECT 1") && !st.getMoreResults() && st.getUpdateCount() == -1, "");
            expect("single UPDATE: executeUpdate() = 4", st.executeUpdate("UPDATE t SET a = 1") == 4, "");
        }
        System.out.println("MultiResult150Test: " + checks + " checks passed");
    }

    static int rows(ResultSet r) throws SQLException { int n = 0; while (r.next()) n++; return n; }

    static void expect(String what, boolean ok, String detail) {
        if (!ok) fail(what + ": " + detail);
        checks++;
        System.out.println("[ok] " + what);
    }
    static void fail(String what) { System.out.println("[FAIL] " + what); System.exit(1); }
}
