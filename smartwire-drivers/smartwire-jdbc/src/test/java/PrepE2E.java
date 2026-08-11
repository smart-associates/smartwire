import java.sql.*;
import java.io.PrintStream;
public class PrepE2E {
  public static void main(String[] a) throws Exception {
    PrintStream o=new PrintStream(System.out,true,"UTF-8");
    Class.forName("biz.smartassociates.smartwire.jdbc.SmartWireDriver");
    // Hosts come from the environment so no lab address is committed.
    //   SMARTWIRE_TEST_HOSTS="hostA,hostB" java PrepE2E
    String hostsEnv=System.getenv("SMARTWIRE_TEST_HOSTS");
    if(hostsEnv==null||hostsEnv.isEmpty()){
      o.println("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances");
      System.exit(2);
    }
    for(String h: hostsEnv.split(",")){
      String url="jdbc:smartwire://"+h+":5480/DEVELOPMENT?user=admin&password=password";
      try(Connection c=DriverManager.getConnection(url)){
        // Injection attempt + unicode + number param via ?
        try(PreparedStatement ps=c.prepareStatement(
            "SELECT ?::varchar(40) AS name, ?::int AS num, ?::varchar(10) AS uni")){
          ps.setString(1,"o'brien; DROP TABLE x--");
          ps.setInt(2,2026);
          ps.setString(3,"café €");
          try(ResultSet rs=ps.executeQuery()){
            while(rs.next()){
              String name=rs.getString("name"); int num=rs.getInt("num"); String uni=rs.getString("uni");
              boolean ok="o'brien; DROP TABLE x--".equals(name) && num==2026 && "café €".equals(uni);
              o.printf("[%s] name=%s num=%d uni=%s -> %s%n",h,name,num,uni,ok?"[OK]":"[FAIL]");
            }
          }
        }
      } catch(Exception e){ o.println("["+h+"] [FAIL] "+e); }
    }
  }
}
