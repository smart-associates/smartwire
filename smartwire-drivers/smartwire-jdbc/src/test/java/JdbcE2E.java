import java.sql.*;
import java.io.PrintStream;
public class JdbcE2E {
  public static void main(String[] a) throws Exception {
    PrintStream o=new PrintStream(System.out,true,"UTF-8");
    Class.forName("biz.smartassociates.smartwire.jdbc.SmartWireDriver");
    // Hosts come from the environment so no lab address is committed.
    //   SMARTWIRE_TEST_HOSTS="hostA,hostB" java JdbcE2E
    String hostsEnv=System.getenv("SMARTWIRE_TEST_HOSTS");
    if(hostsEnv==null||hostsEnv.isEmpty()){
      o.println("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances");
      System.exit(2);
    }
    for(String h: hostsEnv.split(",")){
      String url="jdbc:smartwire://"+h+":5480/DEVELOPMENT?user=admin&password=password&securityLevel=0";
      try(Connection c=DriverManager.getConnection(url)){
        o.println("["+h+"] connected, isValid="+c.isValid(5));
        try(Statement st=c.createStatement();
            ResultSet rs=st.executeQuery(
              "SELECT 42 AS n, 'café €'::varchar(20) AS v, '数据 €'::nvarchar(20) AS w, NULL::int AS z, 3.14::numeric(5,2) AS p")){
          ResultSetMetaData m=rs.getMetaData();
          StringBuilder cols=new StringBuilder();
          for(int i=1;i<=m.getColumnCount();i++) cols.append(m.getColumnName(i)+":"+m.getColumnTypeName(i)+" ");
          o.println("  cols: "+cols);
          while(rs.next()){
            int n=rs.getInt("n"); String v=rs.getString("v"); String w=rs.getString("w");
            int z=rs.getInt("z"); boolean zNull=rs.wasNull();
            Object p=rs.getObject("p");
            boolean ok = n==42 && "café €".equals(v) && "数据 €".equals(w) && zNull && p instanceof java.math.BigDecimal;
            o.printf("  n=%d v=%s w=%s z(null?)=%s p=%s(%s) -> %s%n",n,v,w,zNull,p,p.getClass().getSimpleName(),ok?"[OK]":"[FAIL]");
          }
        }
      } catch(Exception e){ o.println("["+h+"] [FAIL] "+e); }
    }
  }
}
