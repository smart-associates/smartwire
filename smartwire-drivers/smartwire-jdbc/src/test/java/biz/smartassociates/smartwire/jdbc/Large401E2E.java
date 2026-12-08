package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/** Live proof for #401: the Large methods run on each appliance. Env as Props348E2E. */
public class Large401E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "appliance " + (++n);
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/SWTEST?user=" + user, p);
                 Statement s = c.createStatement()) {
                s.execute("CREATE TABLE SW401_T (A INTEGER) DISTRIBUTE ON RANDOM");
                try {
                    check(label, "executeLargeUpdate insert 1", s.executeLargeUpdate("INSERT INTO SW401_T VALUES (1)") == 1L);
                    s.executeUpdate("INSERT INTO SW401_T VALUES (2)");
                    check(label, "executeLargeUpdate update 2", s.executeLargeUpdate("UPDATE SW401_T SET A = A") == 2L);
                    try (PreparedStatement ps = c.prepareStatement("UPDATE SW401_T SET A = A WHERE A > ?")) {
                        ps.setInt(1, 0);
                        check(label, "ps.executeLargeUpdate 2", ps.executeLargeUpdate() == 2L);
                    }
                    s.addBatch("INSERT INTO SW401_T VALUES (3)");
                    s.addBatch("UPDATE SW401_T SET A = A");
                    check(label, "executeLargeBatch [1,3]", Arrays.equals(s.executeLargeBatch(), new long[]{1, 3}));
                    s.setLargeMaxRows(2);
                    int rows = 0;
                    try (ResultSet rs = s.executeQuery("SELECT A FROM SW401_T")) { while (rs.next()) rows++; }
                    check(label, "setLargeMaxRows(2) limits to 2 rows (got " + rows + ")", rows == 2 && s.getLargeMaxRows() == 2L);
                } finally { s.execute("DROP TABLE SW401_T"); }
            }
        }
        System.out.println("Large401E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }
    static void check(String h, String what, boolean ok) {
        if (ok) { passed++; System.out.println("  ok  " + h + " " + what); } else { failed++; System.out.println("FAIL " + h + " " + what); }
    }
}
