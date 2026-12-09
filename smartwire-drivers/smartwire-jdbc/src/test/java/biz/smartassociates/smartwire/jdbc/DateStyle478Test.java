package biz.smartassociates.smartwire.jdbc;

import java.sql.*;

/**
 * Offline checks for #478: a SQL SET DATESTYLE to a style other than ISO,
 * and RESET DATESTYLE, are refused before anything is sent; ISO, a literal
 * or a comment that holds the words, and other SET commands pass. Live
 * proof: DateStyle478E2E.
 */
public class DateStyle478Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        String[] refused = {"SET DATESTYLE TO 'GERMAN'", "set datestyle = sql", "SELECT 1; SET SESSION DATESTYLE TO US",
            "RESET DATESTYLE", "SET DateStyle TO 'ISO, MDY'", "/* x */ SET DATESTYLE TO \"POSTGRES\""};
        for (String q : refused) {
            FakeWire f = new FakeWire();
            f.Z();
            Connection c = f.connection();
            try (Statement s = c.createStatement()) {
                s.execute(q);
                fail("accepted: " + q);
            } catch (SQLException e) {
                expect("refused with 0A000 and nothing sent: " + q, "0A000".equals(e.getSQLState()) && f.queries().isEmpty());
            }
        }
        String[] passed = {"SET DATESTYLE TO 'ISO'", "set datestyle = iso", "SELECT 'SET DATESTYLE TO GERMAN'",
            "-- SET DATESTYLE TO US\nSELECT 1", "SET TIME ZONE 'UTC'"};
        for (String q : passed) {
            FakeWire f = new FakeWire();
            f.P().C("SET VARIABLE").Z();
            Connection c = f.connection();
            try (Statement s = c.createStatement()) {
                s.execute(q);
                expect("sent: " + q.replace('\n', ' '), f.queries().size() == 1);
            }
        }
        System.out.println("PASS DateStyle478Test: " + checks + " checks");
    }

    static void expect(String what, boolean ok) {
        if (!ok) fail(what);
        checks++;
        System.out.println("ok   " + what);
    }

    static void fail(String what) { System.out.println("FAIL " + what); System.exit(1); }
}
