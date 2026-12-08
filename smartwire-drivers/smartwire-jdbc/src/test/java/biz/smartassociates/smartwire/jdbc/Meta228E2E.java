package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.Optional;
import java.util.Properties;

/**
 * Live proof for #228: DatabaseMetaData column types and sizes, foreign
 * keys, and the version numbers, on a real NPS.
 *
 *   SMARTWIRE_TEST_HOSTS     comma-separated appliances
 *   SMARTWIRE_TEST_USER      NPS user
 *   SMARTWIRE_TEST_PASSWORD  password
 *   SMARTWIRE_TEST_DB        a database where the user may CREATE TABLE (default SWTEST)
 *
 * Tables SW228_T and SW228_C, dropped at the end.
 * Exit: 0 all passed, 1 a check failed, 2 a variable is missing.
 */
public class Meta228E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) {
            System.out.println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD");
            System.exit(2);
        }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "appliance " + (++n);   // never a lab host name in the output
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user, p)) {
                drop(c);
                try {
                    exec(c, "CREATE TABLE SW228_T (id INT NOT NULL, k2 INT NOT NULL, nm VARCHAR(20), amt NUMERIC(10,2), d DATE,"
                        + " ts TIMESTAMP, tm TIME, tz TIME WITH TIME ZONE, b1 BYTEINT, PRIMARY KEY (id, k2))");
                    exec(c, "CREATE TABLE SW228_C (cid INT, id INT NOT NULL, k2 INT NOT NULL,"
                        + " FOREIGN KEY (id, k2) REFERENCES SW228_T (id, k2) ON DELETE CASCADE)");
                    run(label, c, db);
                } finally {
                    drop(c);
                }
            } catch (Exception e) {
                fail(label, "connection or unexpected error: " + e);
                e.printStackTrace(System.out);
            }
        }
        System.out.println("Meta228E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }

    static void drop(Connection c) throws SQLException {
        exec(c, "DROP TABLE SW228_C IF EXISTS");
        exec(c, "DROP TABLE SW228_T IF EXISTS");
    }

    static void run(String h, Connection c, String db) throws SQLException {
        DatabaseMetaData md = c.getMetaData();
        // {column, DATA_TYPE, COLUMN_SIZE, DECIMAL_DIGITS}
        Object[][] want = {
            {"ID", Types.INTEGER, "10", "0"}, {"K2", Types.INTEGER, "10", "0"}, {"NM", Types.VARCHAR, "20", null},
            {"AMT", Types.NUMERIC, "10", "2"}, {"D", Types.DATE, "10", null}, {"TS", Types.TIMESTAMP, "26", "6"},
            {"TM", Types.TIME, "15", "6"}, {"TZ", Types.TIME_WITH_TIMEZONE, "21", "6"}, {"B1", Types.TINYINT, "3", "0"},
        };
        try (ResultSet rs = md.getColumns(db, null, "SW228_T", null)) {
            for (Object[] w : want) {
                if (!rs.next()) { fail(h, "getColumns: no row for " + w[0]); return; }
                String got = rs.getString("COLUMN_NAME") + ":" + rs.getInt("DATA_TYPE") + ":" + rs.getString("COLUMN_SIZE") + ":" + rs.getString("DECIMAL_DIGITS");
                check(h, "getColumns " + w[0], got.equals(w[0] + ":" + w[1] + ":" + w[2] + ":" + w[3]), got + " type " + rs.getString("TYPE_NAME"));
            }
        }
        // Foreign keys: two rows (a two-column key), from each call.
        String[] calls = {"imported", "exported", "cross"};
        for (String call : calls) {
            try (ResultSet rs = call.equals("imported") ? md.getImportedKeys(db, null, "SW228_C")
                    : call.equals("exported") ? md.getExportedKeys(db, null, "SW228_T")
                    : md.getCrossReference(db, null, "SW228_T", db, null, "SW228_C")) {
                StringBuilder b = new StringBuilder();
                int rows = 0;
                while (rs.next()) {
                    rows++;
                    b.append(rs.getString("PKTABLE_NAME")).append('.').append(rs.getString("PKCOLUMN_NAME")).append("<-")
                     .append(rs.getString("FKTABLE_NAME")).append('.').append(rs.getString("FKCOLUMN_NAME")).append(' ')
                     .append(rs.getInt("KEY_SEQ")).append(' ').append(rs.getInt("UPDATE_RULE")).append(' ')
                     .append(rs.getInt("DELETE_RULE")).append(' ').append(rs.getString("FK_NAME")).append(' ')
                     .append(rs.getString("PK_NAME")).append(' ').append(rs.getInt("DEFERRABILITY")).append(';');
                }
                String w = "SW228_T.ID<-SW228_C.ID 1 3 0 SW228_C_SW228_T_FK SW228_T_PK 7;"
                    + "SW228_T.K2<-SW228_C.K2 2 3 0 SW228_C_SW228_T_FK SW228_T_PK 7;";
                check(h, call + " keys: 2 rows with the catalog values", rows == 2 && b.toString().equals(w), b.toString());
            }
        }
        try (ResultSet rs = md.getImportedKeys(db, null, "SW228_T")) {
            check(h, "a table with no foreign key: no rows", !rs.next(), "a row");
        }
        // Versions.
        String pv = md.getDatabaseProductVersion();
        java.util.regex.Matcher m = java.util.regex.Pattern.compile("Release (\\d+)\\.(\\d+)").matcher(pv);
        check(h, "getDatabaseMajor/MinorVersion match " + pv, m.find()
            && md.getDatabaseMajorVersion() == Integer.parseInt(m.group(1)) && md.getDatabaseMinorVersion() == Integer.parseInt(m.group(2)),
            md.getDatabaseMajorVersion() + "." + md.getDatabaseMinorVersion());
        String dv = md.getDriverVersion();
        check(h, "getDriverVersion is not the old fixed 0.1.0 (" + dv + ")", !dv.equals("0.1.0") && !dv.equals("unknown")
            && dv.startsWith(md.getDriverMajorVersion() + "." + md.getDriverMinorVersion()), dv);
    }

    static void exec(Connection c, String sql) throws SQLException { try (Statement s = c.createStatement()) { s.execute(sql); } }

    static void check(String h, String what, boolean ok, String detail) {
        if (ok) { passed++; System.out.println("  [ok]   [" + h + "] " + what); }
        else fail(h, what + ": " + detail);
    }

    static void fail(String h, String what) { failed++; System.out.println("  [FAIL] [" + h + "] " + what); }
}
