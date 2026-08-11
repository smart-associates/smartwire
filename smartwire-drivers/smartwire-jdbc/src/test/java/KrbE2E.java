import java.sql.*;
import java.io.PrintStream;
public class KrbE2E {
  public static void main(String[] a) throws Exception {
    PrintStream o=new PrintStream(System.out,true,"UTF-8");
    Class.forName("biz.smartassociates.smartwire.jdbc.SmartWireDriver");
    // Kerberos needs a hostname (never an IP) for SPN resolution, so this uses
    // a separate env var from the generic appliance host list; no lab FQDN is
    // baked in — fail loudly instead of defaulting to one. Only one appliance
    // in the lab is Kerberos-enabled, hence a single host var (not a list).
    // user= matches the NZ DB user tied to the Kerberos principal (same as
    // nzsql's -u <principal>) — Kerberos authenticates identity, but NPS still
    // wants the DB-user name in the handshake, exactly like the reference
    // nzsql invocation this driver is verified against.
    String krbHost=System.getenv("SMARTWIRE_TEST_KRB_HOST");
    if(krbHost==null||krbHost.isEmpty()){
      o.println("set SMARTWIRE_TEST_KRB_HOST to the Kerberos-enabled appliance FQDN");
      System.exit(2);
    }
    String krbUser=System.getenv("SMARTWIRE_TEST_KRB_USER");
    if(krbUser==null||krbUser.isEmpty()) krbUser="TEST";
    String url="jdbc:smartwire://"+krbHost+":5480/SYSTEM?user="+krbUser;
    try(Connection c=DriverManager.getConnection(url);
        Statement s=c.createStatement();
        ResultSet rs=s.executeQuery("SELECT CURRENT_USER")){
      while(rs.next()) o.println("[KRB5] CURRENT_USER = "+rs.getString(1));
    } catch(Exception e){ o.println("[KRB5] [FAIL] "+e); }
  }
}
