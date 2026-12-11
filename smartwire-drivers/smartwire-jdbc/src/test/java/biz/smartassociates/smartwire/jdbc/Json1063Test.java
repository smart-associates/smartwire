package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;
import biz.smartassociates.smartwire.jdbc.proto.WireConnection.JsonEncoding;

import java.nio.charset.StandardCharsets;
import java.sql.*;
import java.util.Properties;

/**
 * #1063 (session-settings 9.11): a JSON, JSONB or JSONPATH value has no fixed
 * wire encoding. NPS 11.2 sends LATIN9 bytes when every character exists in
 * LATIN9, and the UTF-8 bytes of the whole value otherwise. The driver reads
 * UTF-8 and, when the bytes are not valid UTF-8, LATIN9; it never raises
 * 22021 for these types. The option json_encoding forces one decode.
 * The byte values are the ones measured on NPS 11.2 (issue #1063).
 */
public class Json1063Test {
    static int checks;
    static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError("FAIL " + what);
        checks++;
    }

    static final int NZ_NVARCHAR = 26, NZ_JSON = 30, NZ_JSONB = 31, NZ_JSONPATH = 32;
    static final int OID_JSON = 2652, OID_JSONB = 2653, OID_JSONPATH = 2654;
    /** {"a":"é€"} as the server sends it when all characters exist in LATIN9: e9 a4. */
    static final byte[] L9 = {'{', '"', 'a', '"', ':', '"', (byte) 0xE9, (byte) 0xA4, '"', '}'};
    static final String L9_TEXT = "{\"a\":\"é€\"}";
    /** {"a":"é€ż"}: one character is not in LATIN9, so the whole value is UTF-8. */
    static final String U8_TEXT = "{\"a\":\"é€ż\"}";
    static final byte[] U8 = U8_TEXT.getBytes(StandardCharsets.UTF_8);

    public static void main(String[] a) throws Exception {
        tablePath();
        textRowPath();
        forcedModes();
        option();
        System.out.println("[OK] Json1063Test: " + checks + " checks passed");
    }

    static WireConnection table(int type, JsonEncoding mode, byte[]... vals) throws Exception {
        FakeWire f = Utf8Strict996Test.table(new FakeWire(), 2530, type, 60, vals);
        f.P().T("N").D("7").C("SELECT").Z();
        WireConnection w = f.wire();
        w.jsonEncoding = mode;
        return w;
    }

    static void tablePath() throws Exception {
        int[] types = {NZ_JSON, NZ_JSONB, NZ_JSONPATH};
        for (int t : types) {
            java.util.List<String[]> rows = table(t, JsonEncoding.AUTO, L9, U8, "{}".getBytes()).query("SELECT V FROM T").rows;
            check(L9_TEXT.equals(rows.get(0)[0]), "table, type " + t + ": LATIN9 bytes read as their characters, got " + rows.get(0)[0]);
            check(U8_TEXT.equals(rows.get(1)[0]), "table, type " + t + ": UTF-8 bytes read as their characters, got " + rows.get(1)[0]);
            check("{}".equals(rows.get(2)[0]), "table, type " + t + ": ASCII");
        }
        // The limit of the server (documented): LATIN9 bytes that are also valid UTF-8 read as UTF-8.
        byte[] both = {(byte) 0xC3, (byte) 0xA9};
        check("é".equals(table(NZ_JSON, JsonEncoding.AUTO, both).query("SELECT V FROM T").rows.get(0)[0]), "auto: c3a9 reads as the UTF-8 character");
        // NVARCHAR stays strict: the same LATIN9 bytes fail there.
        try {
            table(NZ_NVARCHAR, JsonEncoding.AUTO, L9).query("SELECT V FROM T");
            check(false, "NVARCHAR must stay strict UTF-8");
        } catch (WireConnection.CharDecodeFailure e) { check(true, "NVARCHAR stays strict"); }
    }

    static void textRowPath() throws Exception {
        int[] oids = {OID_JSON, OID_JSONB, OID_JSONPATH};
        for (int oid : oids) for (boolean utf8 : new boolean[]{true, false}) {
            FakeWire f = new FakeWire();
            f.P().T(new String[]{"A", "B"}, new int[]{oid, oid}).msg('D', Utf8Strict996Test.rawD(L9, U8)).C("SELECT").Z();
            WireConnection w = f.wire();
            FakeWire.set(w, "utf8Session", utf8);
            String[] row = w.query("SELECT a, b").rows.get(0);
            check(L9_TEXT.equals(row[0]) && U8_TEXT.equals(row[1]),
                "text row, OID " + oid + ", utf8Session=" + utf8 + ": both encodings read, got " + row[0] + " " + row[1]);
        }
        // Another type in a text row keeps the strict rule.
        FakeWire f = new FakeWire();
        f.P().T(new String[]{"B"}, new int[]{25}).msg('D', Utf8Strict996Test.rawD(L9)).C("SELECT").Z();
        WireConnection w = f.wire();
        FakeWire.set(w, "utf8Session", true);
        try { w.query("SELECT b"); check(false, "a TEXT value in a text row must stay strict"); }
        catch (WireConnection.CharDecodeFailure e) { check(true, "TEXT in a text row stays strict"); }
    }

    static void forcedModes() throws Exception {
        // latin9: every byte is one LATIN9 character, also for UTF-8 bytes.
        String forced = table(NZ_JSON, JsonEncoding.LATIN9, U8).query("SELECT V FROM T").rows.get(0)[0];
        check(forced.length() == U8.length && !forced.equals(U8_TEXT), "json_encoding=latin9 decodes each byte as LATIN9");
        check(L9_TEXT.equals(table(NZ_JSON, JsonEncoding.LATIN9, L9).query("SELECT V FROM T").rows.get(0)[0]), "json_encoding=latin9 reads LATIN9");
        // utf8: valid UTF-8 reads; other bytes are 22021, and the session stays in step.
        check(U8_TEXT.equals(table(NZ_JSONB, JsonEncoding.UTF8, U8).query("SELECT V FROM T").rows.get(0)[0]), "json_encoding=utf8 reads UTF-8");
        WireConnection w = table(NZ_JSON, JsonEncoding.UTF8, L9);
        try { w.query("SELECT V FROM T"); check(false, "json_encoding=utf8 must refuse LATIN9 bytes"); }
        catch (WireConnection.CharDecodeFailure e) {
            String m = String.valueOf(e.getMessage());
            check(m.contains("column 1 (V)") && m.contains("JSON"), "json_encoding=utf8: the error names the column and the type: " + m);
        }
        check(w.isOpen() && "7".equals(w.query("SELECT 7").rows.get(0)[0]), "json_encoding=utf8: the next query reads its own answer");
        // Through JDBC: 22021, and the transaction stays usable (decode-error rule).
        FakeWire f = new FakeWire().C("BEGIN").Z();
        Utf8Strict996Test.table(f, 2530, NZ_JSON, 60, L9);
        f.P().T("N").D("1").C("SELECT").Z();
        WireConnection fw = f.wire();
        fw.jsonEncoding = JsonEncoding.UTF8;
        SmartWireConnection c = new SmartWireConnection(SmartWireConnection.wireSender(fw), fw);
        c.setAutoCommit(false);
        try (Statement st = c.createStatement()) {
            try { st.executeQuery("SELECT V FROM T"); check(false, "JDBC, json_encoding=utf8: 22021 expected"); }
            catch (SQLDataException e) { check("22021".equals(e.getSQLState()), "JDBC, json_encoding=utf8: SQLSTATE 22021"); }
            check(c.inTransaction() && !c.transactionFailed(), "JDBC: the decode error does not mark the transaction failed");
        }
        // The static rule.
        check(L9_TEXT.equals(WireConnection.decodeJson(L9, JsonEncoding.AUTO)) && U8_TEXT.equals(WireConnection.decodeJson(U8, JsonEncoding.AUTO)),
            "decodeJson auto");
    }

    static void option() throws Exception {
        String url = "jdbc:smartwire://h:5480/DB";
        check("auto".equals(SmartWireDriver.parse(url, new Properties()).jsonEncoding), "the default is auto");
        String[][] ok = {{"auto", "auto"}, {"AUTO", "auto"}, {"utf8", "utf8"}, {"UTF-8", "utf8"}, {"latin9", "latin9"},
            {"ISO-8859-15", "latin9"}, {"", "auto"}};
        for (String[] kv : ok) {
            Properties p = new Properties();
            p.setProperty("json_encoding", kv[0]);
            check(kv[1].equals(SmartWireDriver.parse(url, p).jsonEncoding), "json_encoding=" + kv[0] + " is " + kv[1]);
        }
        check("latin9".equals(SmartWireDriver.parse(url + "?JSON_ENCODING=latin9", new Properties()).jsonEncoding), "URL key without case");
        for (String bad : new String[]{"latin1", "cp1252", "utf16", "-"}) {
            Properties p = new Properties();
            p.setProperty("json_encoding", bad);
            p.setProperty("user", "u");
            try {
                new SmartWireDriver().connect("jdbc:smartwire://127.0.0.1:1/DB", p);
                check(false, "unknown value '" + bad + "' must fail at connect");
            } catch (SQLException e) {
                String m = String.valueOf(e.getMessage());
                check("HY024".equals(e.getSQLState()), "'" + bad + "': SQLSTATE HY024, got " + e.getSQLState() + " " + m);
                check(m.contains("json_encoding") && m.contains("auto") && m.contains("utf8") && m.contains("latin9") && !m.contains(bad + " "),
                    "'" + bad + "': the message names the key and the values: " + m);
            }
        }
        DriverPropertyInfo found = null;
        for (DriverPropertyInfo d : new SmartWireDriver().getPropertyInfo(url, new Properties()))
            if ("json_encoding".equals(d.name)) found = d;
        check(found != null && "auto".equals(found.value) && found.choices != null
            && java.util.Arrays.asList(found.choices).equals(java.util.List.of("auto", "utf8", "latin9")),
            "getPropertyInfo lists json_encoding with default auto and three choices");
    }
}
