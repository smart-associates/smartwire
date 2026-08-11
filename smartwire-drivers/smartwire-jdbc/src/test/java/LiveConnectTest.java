import biz.smartassociates.smartwire.jdbc.proto.WireConnection;
public class LiveConnectTest {
  public static void main(String[] a) throws Exception {
    // Hosts come from the environment so no lab address is committed.
    //   SMARTWIRE_TEST_HOSTS="hostA,hostB" java LiveConnectTest
    String hostsEnv=System.getenv("SMARTWIRE_TEST_HOSTS");
    if(hostsEnv==null||hostsEnv.isEmpty()){
      System.out.println("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances");
      System.exit(2);
    }
    for (String h : hostsEnv.split(",")) {
      WireConnection c = new WireConnection();
      try { c.connect(h,"DEVELOPMENT","admin","password");
            System.out.println("[OK] packaged WireConnection live on "+h+" (open="+c.isOpen()+")"); }
      finally { c.close(); }
    }
  }
}
