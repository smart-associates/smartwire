package biz.smartassociates.smartwire.jdbc;

import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;

/**
 * #740: 3 malformed server answers gave wrong rows as a success. Each must
 * raise SQLException 08006 and close the connection. Offline, on FakeWire.
 */
public class Hostile740Test {
    static int failures = 0;
    static void check(boolean ok, String what) {
        System.out.println((ok ? "PASS " : "FAIL ") + what);
        if (!ok) failures++;
    }

    /** Runs the queries. Returns the SQLSTATE of the first failure, or "OK:" and the rows. */
    static String run(FakeWire f, SmartWireConnection[] keep, String... sqls) throws Exception {
        SmartWireConnection c = f.connection();
        keep[0] = c;
        Statement st = c.createStatement();
        StringBuilder all = new StringBuilder("OK:");
        for (String s : sqls) {
            try {
                ResultSet rs = st.executeQuery(s);
                int n = rs.getMetaData().getColumnCount();
                while (rs.next()) {
                    all.append('[');
                    for (int i = 1; i <= n; i++) all.append(rs.getString(i)).append(i < n ? "," : "");
                    all.append(']');
                }
            } catch (SQLException e) {
                return e.getSQLState();
            }
        }
        return all.toString();
    }

    public static void main(String[] args) throws Exception {
        SmartWireConnection[] c = new SmartWireConnection[1];

        FakeWire f = new FakeWire();
        f.P().T("A").D("1", "2").C("SELECT").Z();
        String r = run(f, c, "select 1");
        check("08006".equals(r), "#740 a 'D' row with an extra value raises 08006 (got " + r + ")");
        check(c[0].isClosed(), "#740 the connection is closed after the extra value");

        f = new FakeWire();
        f.P().T("A").D("1").T("B").D("2").C("SELECT").Z();
        r = run(f, c, "select 1");
        check("08006".equals(r), "#740 a second 'T' before 'C' raises 08006 (got " + r + ")");
        check(c[0].isClosed(), "#740 the connection is closed after the second 'T'");

        f = new FakeWire();
        f.select("A", "41").Z().Z().end().select("B", "42").Z().end().select("C", "43").Z().end();
        r = run(f, c, "select 1", "select 2", "select 3");
        check("08006".equals(r), "#740 a duplicate 'Z' raises 08006 (got " + r + ")");
        check(c[0].isClosed(), "#740 the connection is closed after the duplicate 'Z'");

        // Control: a correct multi-statement answer still reads as success.
        f = new FakeWire();
        f.select("A", "41").select("B", "42").Z().end().select("C", "43").Z().end();
        r = run(f, c, "select 1", "select 3");
        check(r.startsWith("OK:") && r.contains("[43]"), "#740 a correct answer still succeeds (got " + r + ")");

        System.out.println(failures == 0 ? "Hostile740Test: all passed" : "Hostile740Test: " + failures + " FAILED");
        if (failures != 0) System.exit(1);
    }
}
