import java.sql.*;
import java.io.*;
public class ExtTabE2E {
  public static void main(String[] a) throws Exception {
    PrintStream o=new PrintStream(System.out,true,"UTF-8");
    // Hosts come from the environment so no lab address is committed.
    //   SMARTWIRE_TEST_HOSTS="hostA,hostB" java ExtTabE2E
    String hostsEnv=System.getenv("SMARTWIRE_TEST_HOSTS");
    if(hostsEnv==null||hostsEnv.isEmpty()){
      o.println("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances");
      System.exit(2);
    }
    for(String h: hostsEnv.split(",")){
      String url="jdbc:smartwire://"+h+":5480/DEVELOPMENT?user=admin&password=password";
      String f="/tmp/jdbc_exttab_"+h.replace('.','_')+".dat";
      new File(f).delete();
      try(Connection c=DriverManager.getConnection(url); Statement s=c.createStatement()){
        try{s.execute("DROP TABLE jdbc_ext_src");}catch(Exception e){}
        try{s.execute("DROP TABLE jdbc_ext_dst");}catch(Exception e){}
        o.println("["+h+"] 1 create+insert");
        s.execute("CREATE TABLE jdbc_ext_src (id int, name nvarchar(40))");
        s.execute("INSERT INTO jdbc_ext_src VALUES (1,'café €')");
        s.execute("INSERT INTO jdbc_ext_src VALUES (2,'数据中心')");
        s.execute("INSERT INTO jdbc_ext_src VALUES (3,'O''Brien')");
        o.println("["+h+"] 2 unload");
        s.execute("CREATE EXTERNAL TABLE '"+f+"' USING (REMOTESOURCE 'jdbc' DELIMITER '|' ENCODING 'internal') AS SELECT * FROM jdbc_ext_src");
        o.println("["+h+"] 3 unloaded "+new File(f).length()+" bytes");
        s.execute("CREATE TABLE jdbc_ext_dst (id int, name nvarchar(40))");
        o.println("["+h+"] 4 reload");
        s.execute("INSERT INTO jdbc_ext_dst SELECT * FROM EXTERNAL '"+f+"' (id int, name nvarchar(40)) USING (REMOTESOURCE 'jdbc' DELIMITER '|' ENCODING 'internal')");
        o.println("["+h+"] 5 verify");
        try(ResultSet rs=s.executeQuery("SELECT id,name FROM jdbc_ext_dst ORDER BY id")){
          StringBuilder got=new StringBuilder();
          while(rs.next()) got.append(rs.getInt(1)).append('=').append(rs.getString(2)).append(';');
          boolean ok="1=café €;2=数据中心;3=O'Brien;".equals(got.toString());
          o.println("["+h+"] reload -> "+got+" "+(ok?"[OK]":"[FAIL]"));
        }
        s.execute("DROP TABLE jdbc_ext_src"); s.execute("DROP TABLE jdbc_ext_dst");
      } catch(Exception e){ o.println("["+h+"] [FAIL] "+e.getMessage()); }
    }
  }
}
