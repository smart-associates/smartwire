import java.sql.*;
import java.util.*;

/**
 * Live proof for #142: DatabaseMetaData answers for the database the caller
 * names, not for the connected one.
 *
 *   SMARTWIRE_TEST_HOSTS     comma-separated appliances
 *   SMARTWIRE_TEST_USER      NPS user
 *   SMARTWIRE_TEST_PASSWORD  password, or
 *   SMARTWIRE_TEST_KERBEROS  1 = use the ticket in KRB5CCNAME
 *   SMARTWIRE_TEST_DB        connected database (default SYSTEM)
 *
 * The other databases are the ones _v_database lists for the user. A host
 * where the user sees only one database proves the single-database rows and
 * prints INCOMPLETE for the cross-database rows. Exit: 0 all passed, 1 a check
 * failed, 2 a variable is missing, 3 INCOMPLETE.
 */
public class MetaCatalogE2E {
    static int failed = 0, passed = 0, incomplete = 0;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        boolean krb = "1".equals(System.getenv("SMARTWIRE_TEST_KERBEROS"));
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SYSTEM");
        if (hosts == null || user == null || (!krb && pwd == null)) {
            System.out.println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD or SMARTWIRE_TEST_KERBEROS=1");
            System.exit(2);
        }
        for (String h : hosts.split(",")) {
            String url = "jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user + (krb ? "&kerberos=true" : "");
            Properties p = new Properties();
            if (!krb) p.setProperty("password", pwd);
            try (Connection c = DriverManager.getConnection(url, p)) {
                run(h, c, db);
            } catch (Exception e) {
                fail(h, "connection or unexpected error: " + e);
            }
        }
        System.out.println("MetaCatalogE2E: " + passed + " passed, " + failed + " failed, " + incomplete + " incomplete");
        System.exit(failed > 0 ? 1 : incomplete > 0 ? 3 : 0);
    }

    static void run(String h, Connection c, String connected) throws SQLException {
        DatabaseMetaData md = c.getMetaData();
        List<String> dbs = column(c, "SELECT database FROM _v_database ORDER BY database");
        System.out.println("[" + h + "] databases visible: " + dbs);

        for (String cat : dbs) {
            String q = "\"" + cat + "\"..";
            // getSchemas(cat) = the schemas of that database, tagged with it.
            Set<String> want = new TreeSet<>(column(c, "SELECT schema FROM " + q + "_v_schema"));
            Set<String> got = new TreeSet<>();
            try (ResultSet rs = md.getSchemas(cat, null)) {
                while (rs.next()) {
                    got.add(rs.getString("TABLE_SCHEM"));
                    check(h, cat + ": schema row tagged with its database",
                          cat.equals(rs.getString("TABLE_CATALOG")), rs.getString("TABLE_CATALOG"));
                }
            }
            check(h, cat + ": getSchemas = " + q + "_v_schema", want.equals(got), got + " vs " + want);

            // getTables(cat) = that database's own tables and views.
            Set<String> wantT = new TreeSet<>(column(c,
                "SELECT schema||'.'||tablename FROM " + q + "_v_table WHERE objtype='TABLE' AND database='" + cat + "'"));
            wantT.addAll(column(c, "SELECT schema||'.'||viewname FROM " + q + "_v_view WHERE database='" + cat + "'"));
            Set<String> gotT = new TreeSet<>();
            try (ResultSet rs = md.getTables(cat, null, "%", null)) {
                while (rs.next())
                    if (cat.equals(rs.getString("TABLE_CAT")))
                        gotT.add(rs.getString("TABLE_SCHEM") + "." + rs.getString("TABLE_NAME"));
            }
            check(h, cat + ": getTables = " + q + "_v_table + _v_view (" + wantT.size() + " objects)",
                  wantT.equals(gotT), "missing " + diff(wantT, gotT) + ", extra " + diff(gotT, wantT));

            // getColumns on one user object of that database.
            for (String obj : wantT) {
                if (obj.startsWith("DEFINITION_SCHEMA.") || obj.startsWith("INFORMATION_SCHEMA.")) continue;
                String[] st = obj.split("\\.", 2);
                List<String> wantC = column(c, "SELECT attname FROM " + q + "_v_relation_column WHERE database='"
                    + cat + "' AND schema='" + st[0] + "' AND name='" + st[1] + "' ORDER BY attnum");
                List<String> gotC = new ArrayList<>();
                try (ResultSet rs = md.getColumns(cat, st[0], st[1].replace("_", "\\_"), "%")) {
                    while (rs.next()) if (cat.equals(rs.getString("TABLE_CAT"))) gotC.add(rs.getString("COLUMN_NAME"));
                }
                check(h, cat + ": getColumns(" + obj + ") = " + q + "_v_relation_column", wantC.equals(gotC),
                      gotC + " vs " + wantC);
                break;
            }
        }

        // The guard of #142: an object of one database never appears under another.
        if (dbs.size() < 2) {
            System.out.println("[" + h + "] INCOMPLETE: only one database visible, no cross-database check");
            incomplete++;
        } else {
            for (String cat : dbs) {
                if (cat.equals(connected)) continue;
                Set<String> connectedObjs = new TreeSet<>(column(c,
                    "SELECT schema||'.'||tablename FROM _v_table WHERE objtype='TABLE' AND schema NOT IN ('DEFINITION_SCHEMA','INFORMATION_SCHEMA')"));
                Set<String> underOther = new TreeSet<>();
                try (ResultSet rs = md.getTables(cat, null, "%", new String[]{"TABLE"})) {
                    while (rs.next()) underOther.add(rs.getString("TABLE_SCHEM") + "." + rs.getString("TABLE_NAME"));
                }
                Set<String> other = new TreeSet<>(column(c,
                    "SELECT schema||'.'||tablename FROM \"" + cat + "\".._v_table WHERE objtype='TABLE'"));
                Set<String> leaked = new TreeSet<>(connectedObjs); leaked.removeAll(other); leaked.retainAll(underOther);
                check(h, cat + ": no table of " + connected + " is listed under " + cat, leaked.isEmpty(), "leaked " + leaked);
            }
        }

        // A NULL catalog covers every visible database.
        Set<String> nullCats = new TreeSet<>();
        try (ResultSet rs = md.getSchemas(null, null)) { while (rs.next()) nullCats.add(rs.getString("TABLE_CATALOG")); }
        check(h, "getSchemas(null) covers every database", nullCats.containsAll(dbs), nullCats + " vs " + dbs);
        Set<String> nullTabCats = new TreeSet<>(), wantTabCats = new TreeSet<>();
        for (String cat : dbs)
            if (!column(c, "SELECT tablename FROM \"" + cat + "\".._v_table WHERE objtype='TABLE' AND database='" + cat + "'").isEmpty())
                wantTabCats.add(cat);
        try (ResultSet rs = md.getTables(null, null, "%", new String[]{"TABLE"})) {
            while (rs.next()) nullTabCats.add(rs.getString("TABLE_CAT"));
        }
        check(h, "getTables(null) covers every database that has a table", nullTabCats.containsAll(wantTabCats),
              nullTabCats + " vs " + wantTabCats);

        // A database that does not exist is an error, never an empty answer.
        try (ResultSet rs = md.getSchemas("SWJDBC_NO_SUCH_DB_142", null)) {
            fail(h, "getSchemas(no such database) returned rows instead of an error");
        } catch (SQLException e) {
            check(h, "getSchemas(no such database) raises SQLException", true, e.getMessage());
        }
    }

    static List<String> column(Connection c, String sql) throws SQLException {
        List<String> out = new ArrayList<>();
        try (Statement s = c.createStatement(); ResultSet rs = s.executeQuery(sql)) { while (rs.next()) out.add(rs.getString(1)); }
        return out;
    }
    static Set<String> diff(Set<String> a, Set<String> b) { Set<String> d = new TreeSet<>(a); d.removeAll(b); return d; }
    static void check(String h, String what, boolean ok, String detail) {
        if (ok) { passed++; System.out.println("[" + h + "] PASS " + what); }
        else fail(h, what + " -- " + detail);
    }
    static void fail(String h, String what) { failed++; System.out.println("[" + h + "] FAIL " + what); }
}
