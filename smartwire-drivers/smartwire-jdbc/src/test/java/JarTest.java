import java.sql.*;
import java.io.PrintStream;
public class JarTest {
  public static void main(String[] a) throws Exception {
    PrintStream o=new PrintStream(System.out,true,"UTF-8");
    // NO Class.forName — rely on JDBC 4.0 ServiceLoader auto-discovery (DBeaver path)
    // Host comes from the environment so no lab address is committed.
    //   SMARTWIRE_TEST_HOSTS="hostA,hostB" java JarTest
    String hostsEnv=System.getenv("SMARTWIRE_TEST_HOSTS");
    if(hostsEnv==null||hostsEnv.isEmpty()){
      o.println("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances");
      System.exit(2);
    }
    String h=hostsEnv.split(",")[0];
    String url="jdbc:smartwire://"+h+":5480/DEVELOPMENT?user=admin&password=password";
    try(Connection c=DriverManager.getConnection(url);
        Statement s=c.createStatement();
        ResultSet rs=s.executeQuery("SELECT version() AS v")){
      Driver d=DriverManager.getDriver(url);
      o.println("auto-discovered driver: "+d.getClass().getName());
      while(rs.next()) o.println("[OK] version() = "+rs.getString("v"));
    }
  }
}
