package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.sql.ResultSetMetaData;
import java.sql.Types;

/**
 * #281: ResultSetMetaData precision, scale and display size come from the
 * type modifier (typmod) of the row descriptor ('T').
 *
 * The typmods below are the values that live NPS sent for
 * NUMERIC(12,3), NUMERIC(38,0), VARCHAR(20), CHAR(7), NCHAR(9), NVARCHAR(11)
 * and VARBINARY(13) (raw-wire probe, 2026-12-08). The modifier carries a
 * server header: 16 on NPS 11.2, 12 on NPS 7.2. The driver measures the
 * header once per session (a VARCHAR(1) column in the session setup), so the
 * test runs both header values and checks that both give the same answer.
 *
 * Run:
 *   java -cp target/classes:target/test-classes biz.smartassociates.smartwire.jdbc.Meta281Test
 */
public class Meta281Test {
    static int checks;

    static final String[] NAMES = {"N1", "N2", "N3", "V", "C", "NC", "NV", "VB", "TS", "D", "T", "TZ",
        "I", "BI", "SI", "B", "R", "F", "BO", "NX"};
    static final int[] OIDS = {1700, 1700, 1700, 1043, 1042, 2522, 2530, 2568, 1184, 1082, 1083, 1266,
        23, 20, 21, 2500, 700, 701, 16, 1700};

    public static void main(String[] args) throws Exception {
        for (int header : new int[]{16, 12}) {
            int[] mods = {
                (12 << 16) + 3 + header, (38 << 16) + header, (5 << 16) + 5 + header,
                20 + header, 7 + header, 9 + header, 11 + header, 13 + header,
                -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
                -1,                                // a NUMERIC with no modifier (computed)
            };
            ResultSetMetaData m = new SmartWireResultSetMetaData(new WireConnection.Result(NAMES, OIDS, mods, header));
            String h = "header " + header + ": ";
            col(m, h, 1, 12, 3, 14);       // NUMERIC(12,3): sign, 12 digits, point
            col(m, h, 2, 38, 0, 39);       // NUMERIC(38,0): sign, 38 digits
            col(m, h, 3, 5, 5, 7);         // NUMERIC(5,5)
            col(m, h, 4, 20, 0, 20);       // VARCHAR(20)
            col(m, h, 5, 7, 0, 7);         // CHAR(7)
            col(m, h, 6, 9, 0, 9);         // NCHAR(9)
            col(m, h, 7, 11, 0, 11);       // NVARCHAR(11)
            col(m, h, 8, 13, 0, 13);       // VARBINARY(13)
            col(m, h, 9, 26, 6, 26);       // TIMESTAMP: yyyy-mm-dd hh:mm:ss.ffffff
            col(m, h, 10, 10, 0, 10);      // DATE
            col(m, h, 11, 15, 6, 15);      // TIME: hh:mm:ss.ffffff
            col(m, h, 12, 21, 6, 21);      // TIMETZ: hh:mm:ss.ffffff+hh:mm
            col(m, h, 13, 10, 0, 11);      // INTEGER
            col(m, h, 14, 19, 0, 20);      // BIGINT
            col(m, h, 15, 5, 0, 6);        // SMALLINT
            col(m, h, 16, 3, 0, 4);        // BYTEINT
            col(m, h, 17, 7, 0, 15);       // REAL (#506: 7, as getColumns)
            col(m, h, 18, 15, 0, 25);      // DOUBLE PRECISION (#506: 15, as getColumns)
            col(m, h, 19, 1, 0, 1);        // BOOLEAN
            col(m, h, 20, 0, 0, 0);        // NUMERIC with no modifier: not known
            expect(h + "VARBINARY reads as VARBINARY", m.getColumnType(8) == Types.VARBINARY, "" + m.getColumnType(8));
            expect(h + "isNullable stays unknown (the row descriptor has no flag)",
                m.isNullable(1) == ResultSetMetaData.columnNullableUnknown, "" + m.isNullable(1));
        }
        // No measured header (an old session, or the probe failed): no guess.
        int[] raw = {(12 << 16) + 3 + 16, 20 + 16};
        ResultSetMetaData u = new SmartWireResultSetMetaData(new WireConnection.Result(
            new String[]{"N", "V"}, new int[]{1700, 1043}, raw, -1));
        expect("unknown header: NUMERIC precision 0 (not known)", u.getPrecision(1) == 0, "" + u.getPrecision(1));
        expect("unknown header: VARCHAR length 0 (not known)", u.getPrecision(2) == 0, "" + u.getPrecision(2));

        // The session probe: a VARCHAR(1) column gives the header.
        expect("probe: typmod 17 gives header 16", WireConnection.typmodHeaderOf(new WireConnection.Result(
            new String[]{"P"}, new int[]{1043}, new int[]{17}, -1)) == 16, "");
        expect("probe: typmod 13 gives header 12", WireConnection.typmodHeaderOf(new WireConnection.Result(
            new String[]{"P"}, new int[]{1043}, new int[]{13}, -1)) == 12, "");
        expect("probe: no modifier gives no header", WireConnection.typmodHeaderOf(new WireConnection.Result(
            new String[]{"P"}, new int[]{1043}, new int[]{-1}, -1)) == -1, "");
        expect("probe: no result gives no header", WireConnection.typmodHeaderOf(null) == -1, "");

        // The session setup: one round trip sets DateStyle and measures the header.
        FakeWire ok = new FakeWire();
        ok.C("SET VARIABLE").T(new String[]{"SW_TYPMOD_PROBE"}, new int[]{1043}, new int[]{13}).D("").C("SELECT").Z()
          .T(new String[]{"V"}, new int[]{1043}, new int[]{32}).C("SELECT").Z();
        WireConnection w = ok.wire();
        probe(w);
        WireConnection.Result after = w.query("SELECT V FROM T");
        expect("setup: the header of a 7.2-style probe gives VARCHAR(20)",
            new SmartWireResultSetMetaData(after).getPrecision(1) == 20, "" + new SmartWireResultSetMetaData(after).getPrecision(1));
        String sent = new String(ok.sentBytes(), java.nio.charset.StandardCharsets.UTF_8);
        expect("setup: DateStyle and the probe go in one query", sent.contains("set DateStyle to 'ISO'; SELECT CAST('' AS VARCHAR(1))"), sent);

        // The server refuses the probe text: the connect goes on, DateStyle is set alone, no header.
        FakeWire no = new FakeWire();
        no.E("syntax error").Z().C("SET VARIABLE").Z()
          .T(new String[]{"V"}, new int[]{1043}, new int[]{32}).C("SELECT").Z();
        WireConnection w2 = no.wire();
        probe(w2);
        String sent2 = new String(no.sentBytes(), java.nio.charset.StandardCharsets.UTF_8);
        expect("refused probe: DateStyle is sent again alone", sent2.contains("set DateStyle to 'ISO'\0"), sent2);
        WireConnection.Result after2 = w2.query("SELECT V FROM T");
        expect("refused probe: the session works, precision 0 (not known)",
            new SmartWireResultSetMetaData(after2).getPrecision(1) == 0, "" + new SmartWireResultSetMetaData(after2).getPrecision(1));

        // The metadata survives close() of the result set (rows dropped, shape kept).
        WireConnection.Result r = new WireConnection.Result(new String[]{"V"}, new int[]{1043}, new int[]{36}, 16);
        r.rows.add(new String[]{"x"});
        SmartWireResultSet rs = new SmartWireResultSet(null, r);
        rs.close();
        expect("after close(): getPrecision still 20", rs.getMetaData().getPrecision(1) == 20, "" + rs.getMetaData().getPrecision(1));
        System.out.println("[OK] Meta281Test: " + checks + " checks passed");
    }

    static void probe(WireConnection w) throws Exception {
        java.lang.reflect.Method m = WireConnection.class.getDeclaredMethod("setDateStyleAndProbeTypmod");
        m.setAccessible(true);
        m.invoke(w);
    }

    static void col(ResultSetMetaData m, String h, int c, int p, int s, int d) throws Exception {
        String n = h + m.getColumnName(c) + " (" + m.getColumnTypeName(c) + ")";
        expect(n + " precision " + p, m.getPrecision(c) == p, "" + m.getPrecision(c));
        expect(n + " scale " + s, m.getScale(c) == s, "" + m.getScale(c));
        expect(n + " display size " + d, m.getColumnDisplaySize(c) == d, "" + m.getColumnDisplaySize(c));
    }

    static void expect(String what, boolean ok, String got) {
        checks++;
        if (!ok) { System.out.println("FAIL " + what + ": " + got); System.exit(1); }
        System.out.println("  ok  " + what);
    }
}
