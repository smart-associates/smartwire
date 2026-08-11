import java.sql.*; import java.io.PrintStream;
public class TlsTest {
  public static void main(String[] a) throws Exception {
    PrintStream o=new PrintStream(System.out,true,"UTF-8");
    // Hosts come from the environment so no lab address is committed.
    //   SMARTWIRE_TEST_HOSTS="hostA,hostB" java TlsTest
    String hostsEnv=System.getenv("SMARTWIRE_TEST_HOSTS");
    if(hostsEnv==null||hostsEnv.isEmpty()){
      o.println("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances");
      System.exit(2);
    }
    // Failures are COUNTED and reported through the exit status. This check
    // used to print the exception and carry on, which meant it could not fail:
    // a broken TLS path produced output that looked like a run and an exit
    // status of 0, so run-tests.sh recorded a PASS. Same class of defect as the
    // mvn-run-zero-tests bug -- a check that cannot fail is not a check.
    int failures=0;
    for(String h: hostsEnv.split(",")){
      for(int lvl: new int[]{2,3}){
        String url="jdbc:smartwire://"+h+":5480/DEVELOPMENT?user=admin&password=password&securityLevel="+lvl;
        try(Connection c=DriverManager.getConnection(url); Statement s=c.createStatement();
            ResultSet rs=s.executeQuery("SELECT 1")){
          if(rs.next() && rs.getInt(1)==1){
            o.println("["+h+"] securityLevel="+lvl+" -> connected, SELECT 1 = 1");
          } else {
            o.println("["+h+"] securityLevel="+lvl+" -> [FAIL] connected but SELECT 1 was wrong");
            failures++;
          }
        } catch(Exception e){
          o.println("["+h+"] securityLevel="+lvl+" -> [FAIL] "+e.getMessage());
          failures++;
        }
      }
    }
    // securityLevel 3 REQUIRES TLS, so a failure here is a real regression and
    // not an environment quirk to be shrugged off.
    if(failures!=0){ o.println("\n"+failures+" TLS CHECK(S) FAILED"); System.exit(1); }
    o.println("\nall TLS checks passed");
  }
}
