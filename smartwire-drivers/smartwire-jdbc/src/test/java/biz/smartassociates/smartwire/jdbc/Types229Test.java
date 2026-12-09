package biz.smartassociates.smartwire.jdbc;

import java.sql.*;

/**
 * Offline checks for #229: the result types of the OIDs that NPS 7.2 and
 * 11.2 send (measured 2026-12-08: BYTEINT 2500, TIMESTAMP 1184, INTERVAL
 * 1186, TIME WITH TIME ZONE 1266), getObject agrees with
 * getColumnClassName, and getBoolean refuses text that is not a boolean.
 * The live proof is Types229E2E.
 */
public class Types229Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        String[] names = {"B1", "TS", "IV", "TZ", "DT", "TM", "TS2", "I4", "BO", "V"};
        int[] oids = {2500, 1184, 1186, 1266, 1082, 1083, 1114, 23, 16, 1043};
        String[] vals = {"-7", "2020-01-02 03:04:05.123456", "1 day 02:03:04", "03:04:05.5+01", "2020-01-02",
            "03:04:05.123456", "2020-01-02 03:04:05", "3", "t", "x"};
        FakeWire f = new FakeWire();
        f.P().T(names, oids).D(vals).C("SELECT").Z();
        try (Statement st = f.connection().createStatement(); ResultSet rs = st.executeQuery("SELECT ...")) {
            ResultSetMetaData md = rs.getMetaData();
            rs.next();
            // {JDBC type, type name, class}
            Object[][] want = {
                {Types.TINYINT, "BYTEINT", "java.lang.Integer"},
                {Types.TIMESTAMP, "TIMESTAMP", "java.sql.Timestamp"},
                {Types.OTHER, "INTERVAL", "java.lang.String"},
                {Types.TIME_WITH_TIMEZONE, "TIME WITH TIME ZONE", "java.time.OffsetTime"},
                {Types.DATE, "DATE", "java.sql.Date"},
                {Types.TIME, "TIME", "java.sql.Time"},
                {Types.TIMESTAMP, "TIMESTAMP", "java.sql.Timestamp"},
                {Types.INTEGER, "INTEGER", "java.lang.Integer"},
                {Types.BOOLEAN, "BOOLEAN", "java.lang.Boolean"},
                {Types.VARCHAR, "CHARACTER VARYING", "java.lang.String"},
            };
            for (int i = 0; i < want.length; i++) {
                int c = i + 1;
                expect(names[i] + ": type " + want[i][0], md.getColumnType(c) == (Integer) want[i][0], md.getColumnType(c));
                expect(names[i] + ": type name " + want[i][1], want[i][1].equals(md.getColumnTypeName(c)), md.getColumnTypeName(c));
                expect(names[i] + ": class " + want[i][2], want[i][2].equals(md.getColumnClassName(c)), md.getColumnClassName(c));
                Object o = rs.getObject(c);
                expect(names[i] + ": getObject is a " + want[i][2], o != null && Class.forName((String) want[i][2]).isInstance(o),
                    o == null ? "null" : o.getClass().getName());
            }
            expect("BYTEINT value", Integer.valueOf(-7).equals(rs.getObject(1)), rs.getObject(1));
            expect("TIMESTAMP value keeps the microseconds",
                Timestamp.valueOf("2020-01-02 03:04:05.123456").equals(rs.getObject(2)), rs.getObject(2));
            expect("INTERVAL value is the server text", "1 day 02:03:04".equals(rs.getObject(3)), rs.getObject(3));
            expect("TIMETZ value", java.time.OffsetTime.parse("03:04:05.5+01:00").equals(rs.getObject(4)), rs.getObject(4));
            expect("DATE value", Date.valueOf("2020-01-02").equals(rs.getObject(5)), rs.getObject(5));
            expect("TIME value keeps the milliseconds", ((Time) rs.getObject(6)).getTime() % 1000 == 123
                && "03:04:05".equals(rs.getObject(6).toString()), rs.getObject(6));
            expect("getTime keeps the milliseconds too", rs.getTime(6).getTime() % 1000 == 123, rs.getTime(6).getTime());
            expect("BYTEINT is signed", md.isSigned(1), "false");
        }

        // getBoolean: the boolean spellings, else 22018.
        String[] yes = {"t", "true", "TRUE", "1", "y", "yes", "on"}, no = {"f", "false", "0", "n", "no", "off"};
        String[] bad = {"nonsense", "a", "2", ""};
        FakeWire g = new FakeWire();
        g.P().T(new String[]{"B"}, new int[]{1043});
        for (String v : yes) g.D(v);
        for (String v : no) g.D(v);
        for (String v : bad) g.D(v);
        g.D((String) null).C("SELECT").Z();
        try (Statement st = g.connection().createStatement(); ResultSet rs = st.executeQuery("SELECT b")) {
            for (String v : yes) { rs.next(); expect("getBoolean('" + v + "') is true", rs.getBoolean(1), "false"); }
            for (String v : no) { rs.next(); expect("getBoolean('" + v + "') is false", !rs.getBoolean(1), "true"); }
            for (String v : bad) {
                rs.next();
                try { boolean b = rs.getBoolean(1); expect("getBoolean('" + v + "') throws", false, b); }
                catch (SQLException e) { expect("getBoolean('" + v + "') throws 22018", "22018".equals(e.getSQLState()), e.getSQLState()); }
            }
            rs.next();
            expect("getBoolean(NULL) is false and wasNull", !rs.getBoolean(1) && rs.wasNull(), "");
        }
        System.out.println("Types229Test: " + checks + " checks passed");
    }

    static void expect(String what, boolean ok, Object got) {
        checks++;
        if (!ok) { System.out.println("[FAIL] " + what + " (got " + got + ")"); System.exit(1); }
        System.out.println("[ok] " + what);
    }
}
