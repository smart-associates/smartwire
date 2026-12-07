package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.sql.*;
import java.util.List;

/**
 * Offline checks for #149. NPS answers an empty or blank SQL text with
 * EmptyQueryResponse 'I' (length 1, one NUL byte) and then ReadyForQuery
 * 'Z' (raw-wire capture on NPS 7.2 and 11.2, 2026-12-07). Comment-only
 * SQL gets only 'Z'. The wire layer must read up to 'Z', and the Statement
 * refuses an empty or blank text before it sends anything.
 * The live proof is StatementE2E.
 */
public class EmptyQuery149Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        // 1. The wire layer: '' gets I + Z; the next two SELECTs read their own answers.
        FakeWire f = new FakeWire();
        f.I().Z().select("A", "42").Z().select("B", "43").Z();
        WireConnection w = f.wire();
        WireConnection.Result r0 = w.query("");
        expect("wire: '' returns no result", r0 == null, String.valueOf(r0));
        WireConnection.Result r1 = w.query("SELECT 42");
        expect("wire: SELECT 42 after '' returns 42", r1 != null && "42".equals(r1.rows.get(0)[0]), r1 == null ? "null" : r1.rows.get(0)[0]);
        WireConnection.Result r2 = w.query("SELECT 43");
        expect("wire: SELECT 43 returns 43", r2 != null && "43".equals(r2.rows.get(0)[0]), r2 == null ? "null" : r2.rows.get(0)[0]);

        // 2. The Statement: '' and '   ' are refused and nothing is sent;
        //    '-- c' runs (the server answers 'Z' only); then 42 and 43.
        FakeWire g = new FakeWire();
        g.Z().select("A", "42").Z().select("B", "43").Z();
        SmartWireConnection c = g.connection();
        try (Statement st = c.createStatement()) {
            for (String sql : new String[]{"", "   ", "\n\t "}) {
                try { st.execute(sql); fail("statement: '" + sql + "' did not throw"); }
                catch (SQLException e) {
                    expect("statement: blank SQL '" + sql.replace("\n", "\\n").replace("\t", "\\t") + "' throws 42601",
                        "42601".equals(e.getSQLState()), e.getSQLState() + " " + e.getMessage());
                }
            }
            try { st.executeQuery(null); fail("statement: null SQL did not throw"); }
            catch (SQLException e) { expect("statement: null SQL throws 42601", "42601".equals(e.getSQLState()), e.getSQLState() + " " + e.getMessage()); }
            expect("statement: nothing was sent for blank SQL", g.queries().isEmpty(), g.queries().toString());
            boolean rs = st.execute("-- c");
            expect("statement: comment-only SQL gives no result set", !rs && st.getResultSet() == null, "");
            ResultSet a = st.executeQuery("SELECT 42");
            expect("statement: SELECT 42 returns 42", a.next() && a.getInt(1) == 42, "");
            ResultSet b = st.executeQuery("SELECT 43");
            expect("statement: SELECT 43 returns 43", b.next() && b.getInt(1) == 43, "");
            List<String> q = g.queries();
            expect("statement: only the 3 real texts were sent", q.equals(List.of("-- c", "SELECT 42", "SELECT 43")), q.toString());
        }
        System.out.println("EmptyQuery149Test: " + checks + " checks passed");
    }

    static void expect(String what, boolean ok, String detail) {
        if (!ok) fail(what + ": " + detail);
        checks++;
        System.out.println("[ok] " + what);
    }
    static void fail(String what) { System.out.println("[FAIL] " + what); System.exit(1); }
}
