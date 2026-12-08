package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/**
 * Offline checks for #423: getTablePrivileges gives the owner, a grant on
 * the object (with its grant option) and a class grant ON TABLE, from the
 * NPS bit masks. Before, the result was always empty. Live proof: Privs423E2E.
 */
public class Privs423Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        FakeWire f = new FakeWire();
        f.P().T("DATABASE", "SCHEMA", "TABLENAME", "OBJID", "OWNER").D("TEST", "ADMIN", "SW423_T", "5001", "OWNR").C("SELECT").Z()
         .P().T("DATABASE", "SCHEMA", "VIEWNAME", "OBJID", "OWNER").C("SELECT").Z()
         .P().T("USERNAME", "DATABASENAME", "SCHEMA", "OBJID", "P", "G")
            .D("BOB", "TEST", "ADMIN", "5001", "16388", "4")          // INSERT + GROOM, INSERT with grant option
            .D("ANN", "TEST", "ADMIN", "4905", "2", "0")              // class grant SELECT ON TABLE in TEST.ADMIN
            .D("CAT", "OTHER", "ADMIN", "4905", "2", "0")             // class grant in another database: not this table
            .D("DAN", "TEST", "ADMIN", "9999", "2", "0")              // grant on another object
            .C("SELECT").Z();
        DatabaseMetaData md = f.connection().getMetaData();
        Set<String> rows = new TreeSet<>();
        try (ResultSet r = md.getTablePrivileges("TEST", null, "SW423_T")) {
            while (r.next()) rows.add(r.getString("GRANTEE") + " " + r.getString("PRIVILEGE") + " " + r.getString("IS_GRANTABLE"));
        }
        System.out.println(rows);
        expect("BOB INSERT grantable", rows.contains("BOB INSERT YES"));
        expect("BOB GROOM not grantable", rows.contains("BOB GROOM NO"));
        expect("ANN SELECT from the class grant", rows.contains("ANN SELECT NO"));
        expect("the owner has SELECT, grantable", rows.contains("OWNR SELECT YES"));
        expect("no row for a class grant of another database", rows.stream().noneMatch(x -> x.startsWith("CAT ")));
        expect("no row for a grant on another object", rows.stream().noneMatch(x -> x.startsWith("DAN ")));
        expect("BOB has exactly 2 rows", rows.stream().filter(x -> x.startsWith("BOB ")).count() == 2);
        System.out.println("PASS Privs423Test: " + checks + " checks");
    }

    static void expect(String what, boolean ok) {
        if (!ok) { System.out.println("FAIL " + what); System.exit(1); }
        checks++;
        System.out.println("ok   " + what);
    }
}
