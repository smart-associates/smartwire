package biz.smartassociates.smartwire.jdbc;

import java.sql.*;

/**
 * #1044: NPS 11.x sends JSON, JSONB and JSONPATH (OIDs 2652, 2653, 2654)
 * since the driver sends SET CLIENT_VERSION (#1024). Offline. Each check
 * fails when its mapping is removed:
 * - ResultSetMetaData gives the names JSON, JSONB, JSONPATH (not OTHER),
 *   the type LONGNVARCHAR and the class String, as getObject gives;
 * - getColumns gives the same type for the catalog names;
 * - getTypeInfo lists the types that the release has, and none on 7.2.
 */
public class Json1044Test {
    static int checks;
    static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError("FAIL " + what);
        checks++;
    }

    public static void main(String[] a) throws Exception {
        FakeWire f = new FakeWire();
        f.P().T(new String[]{"J", "JB", "JP"}, new int[]{2652, 2653, 2654}).D("{\"a\":1}", "{\"a\": 1}", "$.\"a\"").C("SELECT").Z();
        try (SmartWireConnection c = f.connection(); Statement s = c.createStatement(); ResultSet rs = s.executeQuery("SELECT J, JB, JP")) {
            ResultSetMetaData md = rs.getMetaData();
            String[] names = {"JSON", "JSONB", "JSONPATH"};
            check(rs.next(), "a row");
            for (int i = 1; i <= 3; i++) {
                check(names[i - 1].equals(md.getColumnTypeName(i)), "type name " + md.getColumnTypeName(i));
                check(md.getColumnType(i) == Types.LONGNVARCHAR, names[i - 1] + ": LONGNVARCHAR, got " + md.getColumnType(i));
                Object o = rs.getObject(i);
                check(o instanceof String && md.getColumnClassName(i).equals(o.getClass().getName()),
                    names[i - 1] + ": getColumnClassName matches getObject " + md.getColumnClassName(i));
            }
            check("{\"a\":1}".equals(rs.getString(1)), "the JSON text");
        }
        for (String n : new String[]{"JSON", "JSONB", "JSONPATH"})
            check(SmartWireDatabaseMetaData.jdbcTypeOf(n) == Types.LONGNVARCHAR, "getColumns type of " + n);
        Object[][] base = {{"INTEGER", Types.INTEGER, 10, null, 0}};
        check(SmartWireDatabaseMetaData.withJsonTypes(base, 7, 2).length == 1, "NPS 7.2: no JSON types in getTypeInfo");
        check(SmartWireDatabaseMetaData.withJsonTypes(base, 11, 0).length == 2, "NPS 11.0: JSON");
        check(SmartWireDatabaseMetaData.withJsonTypes(base, 11, 1).length == 3, "NPS 11.1: JSON, JSONB");
        Object[][] t112 = SmartWireDatabaseMetaData.withJsonTypes(base, 11, 2);
        check(t112.length == 4 && "JSONPATH".equals(t112[3][0]) && (Integer) t112[3][1] == Types.LONGNVARCHAR, "NPS 11.2: all three");
        System.out.println("[OK] Json1044Test: " + checks + " checks passed");
    }
}
