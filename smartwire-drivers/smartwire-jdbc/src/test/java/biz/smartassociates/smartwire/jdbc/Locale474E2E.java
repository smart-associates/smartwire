package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.*;

/**
 * Live proof for #474: under the ar-SA and th-TH-TH default locales a TIME
 * with milliseconds, a BC DATE and a BC TIMESTAMP bind, and DATE, TIME,
 * TIMETZ and TIMESTAMP values read back. Env as Escape400E2E. No table.
 */
public class Locale474E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        if (hosts == null || user == null || pwd == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD"); System.exit(2); }
        Properties p = new Properties();
        p.setProperty("password", pwd);
        int n = 0;
        for (String h : hosts.split(",")) {
            String l = "appliance " + (++n);
            for (Locale loc : new Locale[]{new Locale("ar", "SA"), new Locale("th", "TH", "TH")}) {
                Locale saved = Locale.getDefault();
                Locale.setDefault(loc);
                String L = l + " " + loc;
                try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/SWTEST?user=" + user, p)) {
                    try (PreparedStatement ps = c.prepareStatement("SELECT ?::varchar(40)")) {
                        ps.setTime(1, new Time(Time.valueOf("13:45:06").getTime() + 5));
                        try (ResultSet rs = ps.executeQuery()) { rs.next(); check(L, "setTime ms -> " + rs.getString(1), "13:45:06.005".equals(rs.getString(1))); }
                    }
                    try (PreparedStatement ps = c.prepareStatement("SELECT ?::varchar(40), ?::varchar(40)")) {
                        GregorianCalendar g = new GregorianCalendar(1, Calendar.FEBRUARY, 3, 4, 5, 6);
                        g.set(Calendar.ERA, GregorianCalendar.BC);
                        ps.setDate(1, new java.sql.Date(g.getTimeInMillis()));
                        ps.setTimestamp(2, new Timestamp(g.getTimeInMillis()));
                        try (ResultSet rs = ps.executeQuery()) {
                            rs.next();
                            check(L, "BC date -> " + rs.getString(1), "0001-02-03 BC".equals(rs.getString(1)));
                            // The server prints this BC value as "0001-02-03 04:05 BC" (also for a
                            // literal under en-US); only the BC era and the date are checked here.
                            check(L, "BC timestamp -> " + rs.getString(2), rs.getString(2).startsWith("0001-02-03 04:05") && rs.getString(2).endsWith(" BC"));
                        }
                    }
                    try (Statement s = c.createStatement();
                         ResultSet rs = s.executeQuery("SELECT '2024-01-02'::date, '03:04:05.123'::time, '03:04:05+02'::timetz, '2024-01-02 03:04:05.5'::timestamp")) {
                        rs.next();
                        String all = rs.getString(1) + "|" + rs.getString(2) + "|" + rs.getString(3) + "|" + rs.getString(4);
                        check(L, "read " + all, "2024-01-02|03:04:05.123|03:04:05+02|2024-01-02 03:04:05.5".equals(all));
                        check(L, "getTimestamp", Timestamp.valueOf("2024-01-02 03:04:05.5").equals(rs.getTimestamp(4)));
                    }
                } finally { Locale.setDefault(saved); }
            }
        }
        System.out.println("Locale474E2E: " + passed + " passed, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }

    static void check(String l, String what, boolean ok) {
        System.out.println((ok ? "  ok  " : "  FAIL ") + l + " " + what);
        if (ok) passed++; else failed++;
    }
}
