import java.sql.*; import java.io.PrintStream;
public class MetaE2E {
  public static void main(String[] a) throws Exception {
    PrintStream o=new PrintStream(System.out,true,"UTF-8");
    // Hosts come from the environment so no lab address is committed.
    //   SMARTWIRE_TEST_HOSTS="hostA,hostB" java MetaE2E
    String hostsEnv=System.getenv("SMARTWIRE_TEST_HOSTS");
    if(hostsEnv==null||hostsEnv.isEmpty()){
      o.println("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances");
      System.exit(2);
    }
    for(String h: hostsEnv.split(",")){
      String url="jdbc:smartwire://"+h+":5480/DEVELOPMENT?user=admin&password=password";
      try(Connection c=DriverManager.getConnection(url)){
        try(Statement s=c.createStatement()){
          try{s.execute("DROP TABLE jdbc_meta_t");}catch(Exception e){}
          s.execute("CREATE TABLE jdbc_meta_t (id int NOT NULL, name varchar(30), amt numeric(10,2), PRIMARY KEY (id))");
          int n1=s.executeUpdate("INSERT INTO jdbc_meta_t VALUES (1,'x',1.5)");
          int n2=s.executeUpdate("UPDATE jdbc_meta_t SET name='y'");
          o.println("["+h+"] executeUpdate counts: insert="+n1+" update="+n2);
        }
        DatabaseMetaData md=c.getMetaData();
        o.println("["+h+"] product: "+md.getDatabaseProductName()+" / "+md.getDatabaseProductVersion());
        int nc=0; try(ResultSet rs=md.getCatalogs()){ while(rs.next()) nc++; }
        int ns=0; try(ResultSet rs=md.getSchemas()){ while(rs.next()) ns++; }
        o.println("["+h+"] catalogs="+nc+" schemas="+ns);
        try(ResultSet rs=md.getTables(null,null,"JDBC_META_T",new String[]{"TABLE"})){
          while(rs.next()) o.println("["+h+"] table: "+rs.getString("TABLE_CAT")+"."+rs.getString("TABLE_SCHEM")+"."+rs.getString("TABLE_NAME")+" type="+rs.getString("TABLE_TYPE"));
        }
        try(ResultSet rs=md.getColumns(null,null,"JDBC_META_T","%")){
          while(rs.next()) o.println("["+h+"]   col "+rs.getInt("ORDINAL_POSITION")+": "+rs.getString("COLUMN_NAME")+" "+rs.getString("TYPE_NAME")+" jdbcType="+rs.getInt("DATA_TYPE")+" size="+rs.getString("COLUMN_SIZE")+" digits="+rs.getString("DECIMAL_DIGITS")+" nullable="+rs.getString("IS_NULLABLE"));
        }
        try(ResultSet rs=md.getPrimaryKeys(null,null,"JDBC_META_T")){
          while(rs.next()) o.println("["+h+"]   pk: "+rs.getString("COLUMN_NAME")+" seq="+rs.getString("KEY_SEQ")+" name="+rs.getString("PK_NAME"));
        }
        int nt=0; try(ResultSet rs=md.getTypeInfo()){ while(rs.next()) nt++; }
        o.println("["+h+"] typeInfo rows="+nt);
        try(Statement s=c.createStatement()){ s.execute("DROP TABLE jdbc_meta_t"); }
      } catch(Exception e){ o.println("["+h+"] [FAIL] "+e); }
    }
  }
}
