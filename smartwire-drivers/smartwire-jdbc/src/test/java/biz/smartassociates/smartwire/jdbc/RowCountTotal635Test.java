package biz.smartassociates.smartwire.jdbc;

import java.sql.*;

/**
 * #635 (owner rule): executeUpdate and executeLargeUpdate of a text with
 * several statements return the TOTAL row count of its INSERT, UPDATE, DELETE
 * and MERGE statements. A text with no DML returns the last statement's count.
 * execute(), getUpdateCount() and getMoreResults() stay per statement (JDBC).
 */
public class RowCountTotal635Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        FakeWire f = new FakeWire();
        f.C("INSERT 0 3").C("UPDATE 2").Z();
        try (Statement st = f.connection().createStatement()) {
            eq("executeUpdate of INSERT 3; UPDATE 2", st.executeUpdate("INSERT ...; UPDATE ..."), 5L);
        }
        FakeWire g = new FakeWire();
        g.C("CREATE TABLE").C("INSERT 0 3").C("DELETE 1").C("DROP TABLE").Z();
        try (Statement st = g.connection().createStatement()) {
            eq("executeLargeUpdate skips DDL", st.executeLargeUpdate("CREATE ...; INSERT ...; DELETE ...; DROP ..."), 4L);
        }
        FakeWire h = new FakeWire();
        h.C("CREATE TABLE").C("GRANT").Z();
        try (Statement st = h.connection().createStatement()) {
            eq("no DML: the last count", st.executeUpdate("CREATE ...; GRANT ..."), 0L);
        }
        FakeWire p = new FakeWire();
        p.C("INSERT 0 3").C("UPDATE 2").Z();
        try (PreparedStatement ps = p.connection().prepareStatement("INSERT ...; UPDATE ...")) {
            eq("PreparedStatement.executeUpdate", ps.executeUpdate(), 5L);
        }
        // execute() stays per statement.
        FakeWire e = new FakeWire();
        e.C("INSERT 0 3").C("UPDATE 2").Z();
        try (Statement st = e.connection().createStatement()) {
            st.execute("INSERT ...; UPDATE ...");
            eq("execute: first count", st.getUpdateCount(), 3L);
            st.getMoreResults();
            eq("execute: second count", st.getUpdateCount(), 2L);
        }
        System.out.println("[OK] RowCountTotal635Test: " + checks + " checks");
    }

    static void eq(String label, long got, long want) {
        checks++;
        if (got != want) throw new AssertionError(label + ": got " + got + ", want " + want);
    }
}
