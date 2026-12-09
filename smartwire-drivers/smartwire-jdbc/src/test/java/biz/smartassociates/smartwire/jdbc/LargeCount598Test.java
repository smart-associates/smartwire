package biz.smartassociates.smartwire.jdbc;

import java.sql.*;

/**
 * Large update count (coordinator note with #598): a command tag count above
 * Integer.MAX_VALUE was parsed with Integer.parseInt, the NumberFormatException
 * was ignored, and the statement reported 0 rows. getLargeUpdateCount and
 * executeLargeUpdate must give the real count; the int forms give
 * Integer.MAX_VALUE, never 0.
 */
public class LargeCount598Test {
    public static void main(String[] args) throws Exception {
        long big = 3_000_000_000L;
        FakeWire f = new FakeWire();
        f.P().C("UPDATE " + big).Z();
        f.P().C("INSERT 0 " + big).Z();
        f.P().C("DELETE " + big).Z();
        Connection c = f.connection();
        try (Statement s = c.createStatement()) {
            s.execute("UPDATE T SET X = 1");
            eq("getLargeUpdateCount", s.getLargeUpdateCount(), big);
            eq("getUpdateCount clamps", (long) s.getUpdateCount(), (long) Integer.MAX_VALUE);
            eq("executeLargeUpdate", s.executeLargeUpdate("INSERT INTO T SELECT * FROM U"), big);
            eq("executeUpdate clamps", (long) s.executeUpdate("DELETE FROM T"), (long) Integer.MAX_VALUE);
        }
        FakeWire g = new FakeWire();
        g.P().C("UPDATE " + big).Z();
        try (PreparedStatement p = g.connection().prepareStatement("UPDATE T SET X = ?")) {
            p.setInt(1, 1);
            eq("prepared executeLargeUpdate", p.executeLargeUpdate(), big);
        }
        System.out.println("[OK] LargeCount598Test");
    }

    static void eq(String l, long got, long want) {
        if (got != want) throw new AssertionError(l + ": got " + got + ", want " + want);
    }
}
