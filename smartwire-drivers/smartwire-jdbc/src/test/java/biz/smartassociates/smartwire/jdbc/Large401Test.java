package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.Arrays;

/**
 * Offline checks for #401: the JDBC 4.2 Large methods work or throw
 * SQLException, never UnsupportedOperationException. The live proof is
 * Large401E2E.
 */
public class Large401Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        FakeWire a = new FakeWire();
        a.C("UPDATE 3").Z().C("UPDATE 2").Z().C("INSERT 0 1").Z().C("UPDATE 1").Z().C("UPDATE 4").Z();
        try (Statement st = a.connection().createStatement()) {
            expect("executeLargeUpdate returns the count", st.executeLargeUpdate("UPDATE t SET a = 1") == 3L, "");
            st.addBatch("UPDATE t SET a = 2");
            st.addBatch("INSERT INTO t VALUES (1)");
            long[] n = st.executeLargeBatch();
            expect("executeLargeBatch returns long counts [2, 1]", Arrays.equals(n, new long[]{2, 1}), Arrays.toString(n));
            st.setLargeMaxRows(5);
            expect("setLargeMaxRows acts as setMaxRows", st.getMaxRows() == 5 && st.getLargeMaxRows() == 5L, "");
            try { st.setLargeMaxRows(-1); fail("negative setLargeMaxRows"); }
            catch (SQLException e) { expect("negative setLargeMaxRows is an SQLException", true, ""); }
            try { st.setLargeMaxRows(Long.MAX_VALUE); fail("too large"); }
            catch (SQLException e) { expect("a value over int range is an SQLException", true, ""); }
            try { st.executeLargeUpdate("UPDATE t SET a = 1", Statement.RETURN_GENERATED_KEYS); fail("keys"); }
            catch (SQLFeatureNotSupportedException e) { expect("executeLargeUpdate(keys) is SQLFeatureNotSupportedException", true, ""); }
            catch (UnsupportedOperationException e) { fail("UnsupportedOperationException escaped"); }
            st.setLargeMaxRows(0);
        }
        FakeWire b = new FakeWire();
        b.C("UPDATE 4").Z();
        try (PreparedStatement ps = b.connection().prepareStatement("UPDATE t SET a = ?")) {
            ps.setInt(1, 1);
            expect("PreparedStatement.executeLargeUpdate returns the count", ps.executeLargeUpdate() == 4L, "");
        }
        System.out.println("Large401Test: " + checks + " checks passed");
    }

    static void fail(String what) { System.out.println("[FAIL] " + what); System.exit(1); }
    static void expect(String what, boolean ok, String got) {
        if (!ok) { System.out.println("[FAIL] " + what + " " + got); System.exit(1); }
        checks++;
        System.out.println("[ok] " + what);
    }
}
