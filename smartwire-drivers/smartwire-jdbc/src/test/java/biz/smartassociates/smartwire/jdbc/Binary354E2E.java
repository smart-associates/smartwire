package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.Arrays;
import java.util.Optional;
import java.util.Properties;

/**
 * Live proof for #354 on each appliance (SMARTWIRE_TEST_HOSTS, _USER,
 * _PASSWORD, _DB default SWTEST): the ST_GEOMETRY OID is 2552; geometry bytes
 * from a table (dbos tuple) and from a cast (text row) read back exactly; a
 * 64000-byte VARBINARY goes in and back; 64001 bytes are refused before the
 * send. Table SW354_G, dropped at the end. Exit 0 passed, 1 failed, 2 env.
 */
public class Binary354E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER and _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        byte[] g = {1, (byte) 0xFF, (byte) 0x80, 0, 0x7F};
        byte[] big = new byte[64000];
        new java.util.Random(354).nextBytes(big);
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "appliance " + (++n);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user, p);
                 Statement s = c.createStatement()) {
                s.execute("DROP TABLE SW354_G IF EXISTS");
                s.execute("CREATE TABLE SW354_G (g ST_GEOMETRY(200), b VARBINARY(64000))");
                try (PreparedStatement ps = c.prepareStatement("INSERT INTO SW354_G VALUES (x'01FF80007F', ?)")) {
                    ps.setBytes(1, big);
                    check(label + ": 64000 bytes go in", ps.executeUpdate() == 1);
                    try { ps.setBytes(1, new byte[64001]); check(label + ": 64001 bytes refused", false); }
                    catch (SQLException e) { check(label + ": 64001 bytes refused with 22001", "22001".equals(e.getSQLState())); }
                }
                try (ResultSet r = s.executeQuery("SELECT g, b FROM SW354_G")) {
                    r.next();
                    check(label + ": ST_GEOMETRY OID is 2552", ((SmartWireResultSetMetaData) r.getMetaData()).oid(1) == 2552);
                    check(label + ": geometry from a table reads back (" + Arrays.toString(r.getBytes(1)) + ")", Arrays.equals(g, r.getBytes(1)));
                    check(label + ": 64000 bytes read back", Arrays.equals(big, r.getBytes(2)));
                    byte[] st = new byte[5];
                    check(label + ": getBinaryStream gives the bytes", r.getBinaryStream(1).read(st) == 5 && Arrays.equals(g, st));
                }
                try (ResultSet r = s.executeQuery("SELECT x'01FF80007F'::ST_GEOMETRY(20)")) {
                    r.next();
                    check(label + ": geometry from a cast reads back (" + Arrays.toString(r.getBytes(1)) + ")", Arrays.equals(g, r.getBytes(1)));
                }
                s.execute("DROP TABLE SW354_G");
            }
        }
        System.out.println(failed == 0 ? "PASS Binary354E2E: " + passed + " checks" : "FAIL Binary354E2E: " + failed + " failed");
        System.exit(failed == 0 ? 0 : 1);
    }

    static void check(String what, boolean ok) {
        if (ok) { passed++; System.out.println("ok   " + what); } else { failed++; System.out.println("FAIL " + what); }
    }
}
