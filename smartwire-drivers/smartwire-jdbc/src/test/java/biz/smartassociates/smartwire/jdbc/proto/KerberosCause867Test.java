package biz.smartassociates.smartwire.jdbc.proto;

import java.io.IOException;
import java.nio.file.*;

/**
 * #867: a keytab that cannot be used, or a principal that is not in the
 * ticket cache, must not say "run kinit" (the user has a ticket). The text
 * names the keytab or the principal, the login exception stays as the cause,
 * and the login is still refused. The generic text stays for no option.
 */
public class KerberosCause867Test {
    static int checks;
    static void check(boolean ok, String what) { if (!ok) throw new AssertionError("FAIL " + what); checks++; }

    public static void main(String[] a) throws Exception {
        Path junk = Files.createTempFile("junk867", ".keytab");
        Files.write(junk, new byte[]{1, 2, 3});
        KerberosAuth.Options o = new KerberosAuth.Options();
        o.keytabPath = junk.toString();
        try { KerberosAuth.buildApReq("h.example.org", o); check(false, "junk keytab must fail"); }
        catch (IOException e) {
            check(e.getMessage().contains(junk.toString()), "names the keytab: " + e.getMessage());
            check(!e.getMessage().contains("run kinit"), "no kinit advice for a keytab: " + e.getMessage());
            check(e.getCause() instanceof javax.security.auth.login.LoginException, "login exception is the cause");
        }
        try { KerberosAuth.buildGssApiToken("h.example.org", o); check(false, "junk keytab must fail (GSS)"); }
        catch (IOException e) { check(e.getMessage().contains(junk.toString()), "GSS path names the keytab"); }
        Files.delete(junk);

        KerberosAuth.Options p = new KerberosAuth.Options();
        p.principal = "nobody867@NO.SUCH.REALM";
        try { KerberosAuth.buildApReq("h.example.org", p); check(false, "unknown principal must fail"); }
        catch (IOException e) {
            check(e.getMessage().contains("nobody867@NO.SUCH.REALM"), "names the principal: " + e.getMessage());
            check(e.getCause() instanceof javax.security.auth.login.LoginException, "principal case keeps the cause");
        }
        System.out.println("[OK] KerberosCause867Test: " + checks + " checks passed");
    }
}
