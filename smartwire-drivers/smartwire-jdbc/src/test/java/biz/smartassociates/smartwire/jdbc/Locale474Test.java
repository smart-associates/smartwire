package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.Locale;

/**
 * #474: a value that becomes SQL text must not use the digits of the default
 * locale. Under ar-SA and th-TH-TH String.format wrote Arabic-Indic or Thai
 * digits, and NPS refused the TIME literal. Live proof: Locale474E2E.
 */
public class Locale474Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        Locale saved = Locale.getDefault();
        try {
            for (Locale loc : new Locale[]{new Locale("ar", "SA"), new Locale("th", "TH", "TH"), new Locale("hi", "IN")}) {
                Locale.setDefault(loc);
                FakeWire f = new FakeWire();
                f.P().T("V").D("x").C("SELECT").Z();
                try (PreparedStatement p = f.connection().prepareStatement("SELECT ?")) {
                    p.setTime(1, new Time(Time.valueOf("13:45:06").getTime() + 5));
                    p.executeQuery().close();
                }
                eq(loc + " TIME literal", f.queries().get(0), "SELECT TIME '13:45:06.005'");
                // #359 BC texts (Temporal).
                Timestamp bc = Timestamp.valueOf("0001-02-03 04:05:06.7");
                java.util.GregorianCalendar g = new java.util.GregorianCalendar();
                g.setTimeInMillis(bc.getTime()); g.set(java.util.Calendar.ERA, java.util.GregorianCalendar.BC);
                Timestamp t = new Timestamp(g.getTimeInMillis()); t.setNanos(700000000);
                String ts = Temporal.timestampText(t);
                ascii(loc + " BC timestamp " + ts, ts);
                String d = Temporal.dateText(new Date(g.getTimeInMillis()));
                ascii(loc + " BC date " + d, d);
            }
        } finally { Locale.setDefault(saved); }
        System.out.println("[OK] Locale474Test: " + checks + " checks");
    }

    static void ascii(String l, String s) {
        for (char ch : s.toCharArray()) if (ch > 0x7E) throw new AssertionError(l + ": non-ASCII digit in " + s);
        checks++;
    }

    static void eq(String l, Object got, Object want) {
        if (!java.util.Objects.equals(got, want)) throw new AssertionError(l + ": got " + got + ", want " + want);
        checks++;
    }
}
