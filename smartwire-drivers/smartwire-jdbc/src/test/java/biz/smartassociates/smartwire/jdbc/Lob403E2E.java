package biz.smartassociates.smartwire.jdbc;

import java.io.*;
import java.sql.*;
import java.util.*;

/**
 * Live proof for #403 on each appliance (SMARTWIRE_TEST_HOSTS, _USER,
 * _PASSWORD, _DB default SWTEST): values written with setCharacterStream,
 * setBinaryStream, setClob (createClob) and setBlob (createBlob) read back
 * with getCharacterStream, getClob, getBlob and getBinaryStream. Table
 * SW403_L, dropped at the end. Exit 0 passed, 1 failed, 2 env missing.
 */
public class Lob403E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER and _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        String text = "café € it's " + "x".repeat(2000);
        byte[] bin = new byte[300];
        for (int i = 0; i < bin.length; i++) bin[i] = (byte) i;
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "appliance " + (++n);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user, p);
                 Statement s = c.createStatement()) {
                s.execute("DROP TABLE SW403_L IF EXISTS");
                s.execute("CREATE TABLE SW403_L (id INT, t NVARCHAR(4000), b VARBINARY(1000))");
                try (PreparedStatement ps = c.prepareStatement("INSERT INTO SW403_L VALUES (?, ?, ?)")) {
                    ps.setInt(1, 1);
                    ps.setCharacterStream(2, new StringReader(text));
                    ps.setBinaryStream(3, new ByteArrayInputStream(bin), bin.length);
                    ps.executeUpdate();
                    Clob cl = c.createClob(); cl.setString(1, text);
                    Blob bl = c.createBlob(); bl.setBytes(1, bin);
                    ps.setInt(1, 2); ps.setClob(2, cl); ps.setBlob(3, bl);
                    ps.executeUpdate();
                }
                try (ResultSet r = s.executeQuery("SELECT id, t, b FROM SW403_L ORDER BY id")) {
                    while (r.next()) {
                        String id = label + " row " + r.getInt(1);
                        check(id + ": getCharacterStream", text.equals(Lobs.read(r.getCharacterStream(2), -1)));
                        Clob cl = r.getClob(2);
                        check(id + ": getClob", cl.length() == text.length() && text.equals(cl.getSubString(1, text.length())));
                        Blob bl = r.getBlob(3);
                        check(id + ": getBlob", Arrays.equals(bin, bl.getBytes(1, (int) bl.length())));
                        check(id + ": getBinaryStream", Arrays.equals(bin, Lobs.read(r.getBinaryStream(3), -1)));
                    }
                }
                s.execute("DROP TABLE SW403_L");
            }
        }
        System.out.println(failed == 0 ? "PASS Lob403E2E: " + passed + " checks" : "FAIL Lob403E2E: " + failed + " failed");
        System.exit(failed == 0 ? 0 : 1);
    }

    static void check(String what, boolean ok) {
        if (ok) { passed++; System.out.println("ok   " + what); } else { failed++; System.out.println("FAIL " + what); }
    }
}
