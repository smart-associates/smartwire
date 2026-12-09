package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/**
 * Live proof for #545: the NULL sort flags agree with the server, and every
 * cell of every metadata result set converts with getObject to the class
 * that its ResultSetMetaData names. Env as Escape400E2E. Tables SW545_T and
 * SW545_C (a foreign key), dropped at the end.
 */
public class Meta545E2E {
    static int failed, passed;

    interface Call { ResultSet run(DatabaseMetaData md) throws SQLException; }

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        int n = 0;
        for (String h : hosts.split(",")) {
            String l = "appliance " + (++n);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/SWTEST?user=" + user, p);
                 Statement s = c.createStatement()) {
                for (String t : new String[]{"SW545_C", "SW545_T"}) try { s.execute("DROP TABLE " + t); } catch (SQLException ignore) { /* absent */ }
                s.execute("CREATE TABLE SW545_T (ID INTEGER NOT NULL, X INTEGER, PRIMARY KEY(ID))");
                try {
                    s.execute("CREATE TABLE SW545_C (ID INTEGER, P INTEGER, FOREIGN KEY (P) REFERENCES SW545_T(ID))");
                    s.execute("INSERT INTO SW545_T VALUES (1, 1)");
                    s.execute("INSERT INTO SW545_T VALUES (2, NULL)");
                    s.execute("INSERT INTO SW545_T VALUES (3, 2)");
                    try { s.execute("DROP PROCEDURE SW545_P(INTEGER)"); } catch (SQLException ignore) { /* absent */ }
                    s.execute("CREATE PROCEDURE SW545_P(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS"
                        + " BEGIN_PROC BEGIN RETURN $1; END; END_PROC");
                    DatabaseMetaData md = c.getMetaData();
                    List<Object> asc = new ArrayList<>();
                    try (ResultSet rs = s.executeQuery("SELECT X FROM SW545_T ORDER BY X ASC")) { while (rs.next()) asc.add(rs.getObject(1)); }
                    boolean nullFirst = asc.get(0) == null;
                    check(l, "ASC " + asc + ": nullsAreSortedLow " + md.nullsAreSortedLow() + ", High " + md.nullsAreSortedHigh(),
                        md.nullsAreSortedLow() == nullFirst && md.nullsAreSortedHigh() == !nullFirst);
                    Map<String, Call> calls = new LinkedHashMap<>();
                    calls.put("getTables", m -> m.getTables("SWTEST", null, "SW545_%", null));
                    calls.put("getColumns", m -> m.getColumns("SWTEST", null, "SW545_%", null));
                    calls.put("getPrimaryKeys", m -> m.getPrimaryKeys("SWTEST", null, "SW545_T"));
                    calls.put("getImportedKeys", m -> m.getImportedKeys("SWTEST", null, "SW545_C"));
                    calls.put("getExportedKeys", m -> m.getExportedKeys("SWTEST", null, "SW545_T"));
                    calls.put("getIndexInfo", m -> m.getIndexInfo("SWTEST", null, "SW545_T", false, true));
                    calls.put("getTypeInfo", DatabaseMetaData::getTypeInfo);
                    calls.put("getTableTypes", DatabaseMetaData::getTableTypes);
                    calls.put("getSchemas", m -> m.getSchemas("SWTEST", null));
                    calls.put("getProcedures", m -> m.getProcedures("SWTEST", null, "SW545%"));
                    calls.put("getProcedureColumns", m -> m.getProcedureColumns("SWTEST", null, "SW545%", null));
                    calls.put("getBestRowIdentifier", m -> m.getBestRowIdentifier("SWTEST", null, "SW545_T", DatabaseMetaData.bestRowSession, true));
                    for (Map.Entry<String, Call> e : calls.entrySet()) {
                        int rows = 0;
                        String bad = null;
                        try (ResultSet rs = e.getValue().run(md)) {
                            ResultSetMetaData m = rs.getMetaData();
                            while (rs.next()) {
                                rows++;
                                for (int i = 1; i <= m.getColumnCount(); i++) {
                                    Object o = rs.getObject(i);
                                    if (o != null && !Class.forName(m.getColumnClassName(i)).isInstance(o))
                                        bad = m.getColumnName(i) + " is " + o.getClass().getName() + ", metadata says " + m.getColumnClassName(i);
                                }
                            }
                        } catch (SQLException x) { bad = x.toString(); }
                        check(l, e.getKey() + " (" + rows + " rows) " + (bad == null ? "every cell has its class" : bad), bad == null);
                    }
                    try (ResultSet rs = md.getColumns("SWTEST", null, "SW545_T", "ID")) {
                        rs.next();
                        Object o = rs.getObject("DATA_TYPE");
                        check(l, "(Integer) getObject(DATA_TYPE) = " + o, o instanceof Integer && (Integer) o == Types.INTEGER);
                    }
                } finally {
                    try { s.execute("DROP PROCEDURE SW545_P(INTEGER)"); } catch (SQLException ignore) { /* absent */ }
                    try { s.execute("DROP TABLE SW545_C"); } catch (SQLException ignore) { /* absent */ }
                    s.execute("DROP TABLE SW545_T");
                }
            }
        }
        System.out.println("Meta545E2E: " + passed + " passed, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }

    static void check(String l, String what, boolean ok) {
        System.out.println((ok ? "  ok  " : "  FAIL ") + l + " " + what);
        if (ok) passed++; else failed++;
    }
}
