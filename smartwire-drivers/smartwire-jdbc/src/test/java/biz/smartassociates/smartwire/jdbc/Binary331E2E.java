package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.Arrays;
import java.util.Optional;
import java.util.Properties;

/**
 * Live proof for #331: VARBINARY round trip without loss.
 *
 * Writes every byte value 0..255 with setBytes, alone (256 rows) and in one
 * 256-byte value, plus an empty array, a NULL and a setObject(byte[]).
 * Reads each back with getBytes, getObject and getString (hex), and checks the
 * server side with a hex literal compare, so the proof does not rest on the
 * read path alone. A VARCHAR with a LATIN9 character checks that text decode
 * did not change.
 *
 *   SMARTWIRE_TEST_HOSTS     comma-separated appliances
 *   SMARTWIRE_TEST_USER      NPS user
 *   SMARTWIRE_TEST_PASSWORD  password
 *   SMARTWIRE_TEST_DB        default SWTEST
 *
 * Table SW331_T, dropped at the end.
 * Exit: 0 all passed, 1 a check failed, 2 a variable is missing.
 */
public class Binary331E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || pwd == null) {
            System.out.println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD");
            System.exit(2);
        }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "appliance " + (++n);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user, p)) {
                try (Statement s = c.createStatement()) {
                    s.execute("DROP TABLE SW331_T IF EXISTS");
                    s.execute("CREATE TABLE SW331_T (id INT, v VARBINARY(300), t VARCHAR(20))");
                }
                try {
                    run(label, c);
                } finally {
                    try (Statement s = c.createStatement()) { s.execute("DROP TABLE SW331_T IF EXISTS"); }
                }
            }
        }
        System.out.println("Binary331E2E: passed " + passed + ", failed " + failed);
        System.exit(failed == 0 ? 0 : 1);
    }

    static void ok(String label, String what, boolean cond, String detail) {
        if (cond) { passed++; System.out.println("PASS [" + label + "] " + what); }
        else { failed++; System.out.println("FAIL [" + label + "] " + what + ": " + detail); }
    }

    static String hex(byte[] b) {
        StringBuilder sb = new StringBuilder();
        for (byte x : b) sb.append(String.format("%02X", x & 0xFF));
        return sb.toString();
    }

    static void run(String label, Connection c) throws SQLException {
        byte[] all = new byte[256];
        for (int i = 0; i < 256; i++) all[i] = (byte) i;
        try (PreparedStatement ps = c.prepareStatement("INSERT INTO SW331_T (id, v, t) VALUES (?, ?, ?)")) {
            for (int i = 0; i < 256; i++) { ps.setInt(1, i); ps.setBytes(2, new byte[]{(byte) i}); ps.setString(3, "café"); ps.executeUpdate(); }
            ps.setInt(1, 1000); ps.setBytes(2, all); ps.setString(3, null); ps.executeUpdate();
            ps.setInt(1, 1001); ps.setBytes(2, new byte[0]); ps.setString(3, null); ps.executeUpdate();
            ps.setInt(1, 1002); ps.setBytes(2, null); ps.setString(3, null); ps.executeUpdate();
            ps.setInt(1, 1003); ps.setObject(2, new byte[]{(byte) 0xff, 0, (byte) 0x80}); ps.setString(3, null); ps.executeUpdate();
        }
        int bad = 0; String first = "";
        try (Statement s = c.createStatement(); ResultSet r = s.executeQuery("SELECT id, v, t FROM SW331_T WHERE id < 256 ORDER BY id")) {
            ResultSetMetaData m = r.getMetaData();
            ok(label, "column class is byte[]", "[B".equals(m.getColumnClassName(2)), m.getColumnClassName(2));
            ok(label, "column type is VARBINARY", m.getColumnType(2) == Types.VARBINARY, "" + m.getColumnType(2));
            int rows = 0;
            while (r.next()) {
                rows++;
                int id = r.getInt(1);
                byte[] b = r.getBytes(2);
                Object o = r.getObject(2);
                boolean good = b != null && b.length == 1 && (b[0] & 0xFF) == id
                    && o instanceof byte[] && Arrays.equals(b, (byte[]) o)
                    && String.format("%02X", id).equals(r.getString(2));
                if (!good) { bad++; if (first.isEmpty()) first = "id " + id + " got " + (b == null ? "null" : hex(b)); }
                if (!"café".equals(r.getString(3))) { bad++; first = "text id " + id + " " + r.getString(3); }
            }
            ok(label, "256 single-byte rows read", rows == 256, "rows " + rows);
        }
        ok(label, "all 256 single bytes round trip (getBytes, getObject, getString hex, text unchanged)", bad == 0, first);
        try (Statement s = c.createStatement(); ResultSet r = s.executeQuery("SELECT id, v FROM SW331_T WHERE id >= 1000 ORDER BY id")) {
            r.next();
            ok(label, "256-byte value round trips", Arrays.equals(all, r.getBytes(2)), "differs");
            ok(label, "256-byte getString is hex of all bytes", hex(all).equals(r.getString(2)), "hex differs");
            r.next();
            byte[] e = r.getBytes(2);
            ok(label, "empty array reads back empty, not null", e != null && e.length == 0 && !r.wasNull(), "got " + (e == null ? "null" : "len " + e.length));
            r.next();
            ok(label, "NULL reads back null with wasNull", r.getBytes(2) == null && r.wasNull(), "not null");
            r.next();
            ok(label, "setObject(byte[]) round trips", Arrays.equals(new byte[]{(byte) 0xff, 0, (byte) 0x80}, r.getBytes(2)), "differs");
        }
        // Server side: the stored value equals the hex literal, so the write was binary and not text.
        try (Statement s = c.createStatement(); ResultSet r = s.executeQuery(
                "SELECT count(*) FROM SW331_T WHERE id = 1003 AND v = hex_to_binary('FF0080')")) {
            r.next();
            ok(label, "server compares the stored value equal to hex_to_binary('FF0080')", r.getInt(1) == 1, "count " + r.getInt(1));
        }
    }
}
