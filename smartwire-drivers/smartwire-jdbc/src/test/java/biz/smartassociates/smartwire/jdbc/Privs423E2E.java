package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/**
 * Live proof for #423 on each appliance (SMARTWIRE_TEST_HOSTS, _USER,
 * _PASSWORD, _DB default SWTEST): getTablePrivileges of a new table SW423_T
 * gives the owner (the test user) with SELECT, INSERT, UPDATE and DELETE, and
 * every row has the JDBC columns. Table dropped at the end.
 * Exit 0 passed, 1 failed, 2 env missing.
 */
public class Privs423E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER and _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "appliance " + (++n);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user, p);
                 Statement s = c.createStatement()) {
                s.execute("DROP TABLE SW423_T IF EXISTS");
                s.execute("CREATE TABLE SW423_T (a INT)");
                Set<String> got = new TreeSet<>();
                try (ResultSet r = c.getMetaData().getTablePrivileges(db, null, "SW423_T")) {
                    while (r.next()) {
                        check(label + ": TABLE_NAME is SW423_T", "SW423_T".equals(r.getString("TABLE_NAME")));
                        got.add(r.getString("GRANTEE") + " " + r.getString("PRIVILEGE") + " " + r.getString("IS_GRANTABLE"));
                    }
                }
                System.out.println("  " + label + ": " + got.size() + " rows");
                for (String priv : new String[]{"SELECT", "INSERT", "UPDATE", "DELETE"})
                    check(label + ": the owner has " + priv, got.contains(user.toUpperCase() + " " + priv + " YES"));
                s.execute("DROP TABLE SW423_T");
            }
        }
        System.out.println(failed == 0 ? "PASS Privs423E2E: " + passed + " checks" : "FAIL Privs423E2E: " + failed + " failed");
        System.exit(failed == 0 ? 0 : 1);
    }

    static void check(String what, boolean ok) {
        if (ok) passed++; else { failed++; System.out.println("FAIL " + what); }
        if (ok && !what.contains("TABLE_NAME")) System.out.println("ok   " + what);
    }
}
