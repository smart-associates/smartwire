package biz.smartassociates.smartwire.jdbc.proto;

import java.sql.*;
import java.util.Properties;

/**
 * #786: NPS sends auth code 2 for a Kerberos user and for a user name that
 * does not exist. The error text must name both causes. A scripted server
 * sends code 2 and code 7 to a connection that did not ask for Kerberos.
 */
public class AuthCode2786Test {
    public static void main(String[] a) throws Exception {
        Class.forName("biz.smartassociates.smartwire.jdbc.SmartWireDriver");
        int checks = 0;
        for (int code : new int[]{2, 7}) {
            try (FakeNps f = new FakeNps(code)) {
                Properties p = new Properties();
                p.setProperty("password", "secretpw786");
                DriverManager.setLoginTimeout(5);
                try {
                    DriverManager.getConnection("jdbc:smartwire://127.0.0.1:" + f.port() + "/DB786?user=NOUSER786", p);
                    throw new AssertionError("code " + code + " must fail");
                } catch (SQLException e) {
                    String t = String.valueOf(e.getMessage());
                    must(t.contains("check the user name, or connect with kerberos=true"), "names both causes: " + t);
                    must(t.contains("'NOUSER786'") && t.contains("code " + code), "user and code: " + t);
                    must(!t.contains("secretpw786"), "no password in the text");
                    // #1038: class 28 (a pool must not retry a login failure), not 08001.
                    must("28000".equals(e.getSQLState()), "SQLSTATE 28000, got " + e.getSQLState());
                    checks += 4;
                } finally { DriverManager.setLoginTimeout(0); }
            }
        }
        System.out.println("[OK] AuthCode2786Test: " + checks + " checks passed");
    }

    static void must(boolean ok, String what) { if (!ok) throw new AssertionError("FAIL " + what); }
}
