import java.sql.*;
import java.io.PrintStream;
public class DbosE2E {
  public static void main(String[] a) throws Exception {
    PrintStream o=new PrintStream(System.out,true,"UTF-8");
    // Hosts come from the environment so no lab address is committed.
    //   SMARTWIRE_TEST_HOSTS="hostA,hostB" java DbosE2E
    String hostsEnv=System.getenv("SMARTWIRE_TEST_HOSTS");
    if(hostsEnv==null||hostsEnv.isEmpty()){
      o.println("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances");
      System.exit(2);
    }
    for(String h: hostsEnv.split(",")){
      String url="jdbc:smartwire://"+h+":5480/DEVELOPMENT?user=admin&password=password";
      try(Connection c=DriverManager.getConnection(url); Statement s=c.createStatement()){
        try{s.execute("DROP TABLE jdbc_types_t");}catch(Exception e){}
        s.execute("CREATE TABLE jdbc_types_t (i1 byteint, i2 smallint, i4 int, i8 bigint, "+
          "f4 real, f8 double precision, num numeric(12,3), bignum numeric(30,5), b bool, "+
          "d date, t time, ts timestamp, ch char(6), vc varchar(20), nvc nvarchar(20), nul int)");
        s.execute("INSERT INTO jdbc_types_t VALUES (7, 300, 70000, 9000000000, 1.5, 2.25, "+
          "1234.567, 1234567890123456789.98765, true, '2026-07-22', '13:45:06', "+
          "'2026-07-22 13:45:06.5', 'ab', 'café €', '数据 €', NULL)");
        try(ResultSet rs=s.executeQuery("SELECT * FROM jdbc_types_t")){
          rs.next();
          String[] got={ rs.getString(1),rs.getString(2),rs.getString(3),rs.getString(4),
            rs.getString(5),rs.getString(6),rs.getString(7),rs.getString(8),rs.getString(9),
            rs.getString(10),rs.getString(11),rs.getString(12),rs.getString(13),rs.getString(14),rs.getString(15) };
          rs.getString(16); boolean nulOk=rs.wasNull();
          String[] want={"7","300","70000","9000000000","1.5","2.25","1234.567",
            "1234567890123456789.98765","true","2026-07-22","13:45:06","2026-07-22 13:45:06.5",
            "ab    ","café €","数据 €"};
          boolean ok=nulOk;
          for(int i=0;i<want.length;i++){ if(!want[i].equals(got[i])){ ok=false; o.println("  MISMATCH col"+(i+1)+": want=["+want[i]+"] got=["+got[i]+"]"); } }
          o.println("["+h+"] typed real-table row, null ok="+nulOk+" -> "+(ok?"[OK]":"[FAIL]"));
        }
        // typed getters sanity
        try(ResultSet rs=s.executeQuery("SELECT i8, num FROM jdbc_types_t")){
          rs.next();
          o.println("["+h+"] getLong="+rs.getLong(1)+" getBigDecimal="+rs.getBigDecimal(2));
        }
        s.execute("DROP TABLE jdbc_types_t");
      } catch(Exception e){ o.println("["+h+"] [FAIL] "+e); }
    }
  }
}
