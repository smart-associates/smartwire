package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.time.LocalDateTime;
import java.util.Arrays;
import java.util.Optional;
import java.util.Properties;
import java.util.TimeZone;

/**
 * Live proof for #792 on each appliance (SMARTWIRE_TEST_HOSTS, _USER,
 * _PASSWORD, _DB default SWTEST). The JVM zone is Europe/Paris.
 * getObject of ST_GEOMETRY gives byte[] and the metadata says VARBINARY;
 * TIMESTAMP '2024-03-31 02:30:00' (in the Paris gap) reads through
 * getTimestamp and getObject, and LocalDateTime stays exact. Table T792_R,
 * dropped at the end. Exit 0 passed, 1 failed, 2 env.
 */
public class Read792E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        TimeZone.setDefault(TimeZone.getTimeZone("Europe/Paris"));
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER and _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        byte[] g = {1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, (byte) 0xF0, 0x3F, 0, 0, 0, 0, 0, 0, 0, 0x40};
        LocalDateTime gap = LocalDateTime.of(2024, 3, 31, 2, 30);
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "appliance " + (++n);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user, p);
                 Statement s = c.createStatement()) {
                s.execute("DROP TABLE T792_R IF EXISTS");
                s.execute("CREATE TABLE T792_R (g ST_GEOMETRY(64), ts TIMESTAMP)");
                s.execute("INSERT INTO T792_R VALUES (x'0101000000000000000000f03f0000000000000040', '2024-03-31 02:30:00')");
                try (ResultSet r = s.executeQuery("SELECT g, ts FROM T792_R")) {
                    r.next();
                    Object o = r.getObject(1);
                    check(label + ": getObject of ST_GEOMETRY is byte[] with the 21 bytes", o instanceof byte[] && Arrays.equals(g, (byte[]) o));
                    ResultSetMetaData m = r.getMetaData();
                    check(label + ": metadata VARBINARY, [B, ST_GEOMETRY", m.getColumnType(1) == Types.VARBINARY
                        && "[B".equals(m.getColumnClassName(1)) && "ST_GEOMETRY".equals(m.getColumnTypeName(1)));
                    Timestamp want = Timestamp.valueOf(gap);
                    check(label + ": getTimestamp in the gap = Timestamp.valueOf (" + r.getTimestamp(2) + ")", want.equals(r.getTimestamp(2)));
                    check(label + ": getObject in the gap", want.equals(r.getObject(2)));
                    check(label + ": LocalDateTime exact", gap.equals(r.getObject(2, LocalDateTime.class)));
                }
                try (PreparedStatement ps = c.prepareStatement("INSERT INTO T792_R VALUES (?, NULL)")) {
                    ps.setObject(1, new byte[]{1, 2, 3}, Types.VARBINARY);
                    check(label + ": the byte[] goes back in with setObject", ps.executeUpdate() == 1);
                }
                s.execute("DROP TABLE T792_R");
            } catch (SQLException e) { check(label + ": " + e, false); }
        }
        System.out.println(failed == 0 ? "PASS Read792E2E: " + passed + " checks" : "FAIL Read792E2E: " + failed + " failed");
        System.exit(failed == 0 ? 0 : 1);
    }

    static void check(String what, boolean ok) {
        if (ok) passed++; else failed++;
        System.out.println((ok ? "ok   " : "FAIL ") + what);
    }
}
