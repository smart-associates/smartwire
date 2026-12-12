package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;
import biz.smartassociates.smartwire.jdbc.proto.WireConnection.CharEncoding;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.sql.*;
import java.util.Properties;

/**
 * #956 part 3: the connection property char_varchar_encoding (latin9,
 * latin1, utf8, with the spellings of smartwire-python). Offline, no
 * appliance. Each check below fails when its guard is removed:
 * - an unknown value must fail before any network I/O (HY024);
 * - latin1 and utf8 must change the decode of a table CHAR or VARCHAR;
 * - utf8 must refuse bytes that are not UTF-8 (22021), never give U+FFFD,
 *   and the connection must stay in step for the next query;
 * - a row with no table ('D' text row) stays UTF-8 for every value.
 */
public class CharEncoding956Test {
    static int checks;
    static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError("FAIL " + what);
        checks++;
    }

    /** '\u20acuro \u0160 \u017e \u0153 \u0178' as NPS stores it (LATIN9), measured live on NPS 7.2 and 11.2. */
    static final byte[] LATIN9 = {(byte) 0xA4, 'u', 'r', 'o', ' ', (byte) 0xA6, ' ', (byte) 0xB8, ' ', (byte) 0xBD, ' ', (byte) 0xBE};
    static final String TEXT = "\u20acuro \u0160 \u017e \u0153 \u0178";
    /** The DBOS field type codes of WireConnection (package-private there). */
    static final int NZ_CHAR = 15, NZ_VARCHAR = 16, NZ_VARFIXEDCHAR = 21;

    public static void main(String[] a) throws Exception {
        spellings();
        unknownFailsAtConnect();
        propertyInfo();
        decode();
        transactions();
        System.out.println("[OK] CharEncoding956Test: " + checks + " checks passed");
    }

    static String parsed(String v) throws SQLException {
        Properties p = new Properties();
        if (v != null) p.setProperty("char_varchar_encoding", v);
        return SmartWireDriver.parse("jdbc:smartwire://h:5480/DB", p).charVarcharEncoding;
    }

    static void spellings() throws Exception {
        check("latin9".equals(parsed(null)), "default is latin9 (today's behaviour)");
        // #463 rule: an empty value (a tool template) is "not set".
        check("latin9".equals(parsed("")) && "latin9".equals(parsed("  ")), "an empty value is the default");
        for (String s : new String[]{"latin9", "LATIN9", "l9", "iso8859_15", "ISO-8859-15", "iso_8859_15", " Latin9 "})
            check("latin9".equals(parsed(s)), "spelling " + s + " gives latin9");
        for (String s : new String[]{"latin1", "latin", "Latin-1", "latin_1", "l1", "iso8859_1", "ISO-8859-1", "iso8859", "8859", "cp819", "ibm819"})
            check("latin1".equals(parsed(s)), "spelling " + s + " gives latin1");
        for (String s : new String[]{"utf8", "UTF-8", "utf_8", "u8", "utf", "cp65001"})
            check("utf8".equals(parsed(s)), "spelling " + s + " gives utf8");
        // URL key, matched without case like every other key.
        check("utf8".equals(SmartWireDriver.parse("jdbc:smartwire://h:5480/DB?CHAR_VARCHAR_ENCODING=utf-8", new Properties()).charVarcharEncoding),
            "URL key without case");
    }

    static void unknownFailsAtConnect() throws Exception {
        for (String bad : new String[]{"cp1252", "latin-9", "ascii", "utf16", "-"}) {
            Properties p = new Properties();
            p.setProperty("char_varchar_encoding", bad);
            p.setProperty("user", "u");
            long t0 = System.nanoTime();
            try {
                // Port 1 on loopback: a socket would fail with another error;
                // the refusal must come first, with no network I/O.
                new SmartWireDriver().connect("jdbc:smartwire://127.0.0.1:1/DB", p);
                check(false, "unknown value '" + bad + "' must fail at connect");
            } catch (SQLException e) {
                String m = String.valueOf(e.getMessage());
                check("HY024".equals(e.getSQLState()), "'" + bad + "': SQLSTATE HY024, got " + e.getSQLState() + " " + m);
                check(m.contains("char_varchar_encoding") && m.contains("latin9") && m.contains("latin1") && m.contains("utf8"),
                    "'" + bad + "': the message names the key and the values: " + m);
            }
            check((System.nanoTime() - t0) / 1_000_000 < 2000, "the refusal is fast (no socket)");
        }
    }

    static void propertyInfo() throws Exception {
        DriverPropertyInfo found = null;
        for (DriverPropertyInfo d : new SmartWireDriver().getPropertyInfo("jdbc:smartwire://h:5480/DB", new Properties()))
            if ("char_varchar_encoding".equals(d.name)) found = d;
        check(found != null && "latin9".equals(found.value) && found.choices != null
            && java.util.Arrays.asList(found.choices).equals(java.util.List.of("latin9", "latin1", "utf8")),
            "getPropertyInfo lists char_varchar_encoding with default latin9 and three choices");
    }

    // ---- #956 review: the transaction rule (coordinator decision) ----------

    /** The answer of a table SELECT of VARCHAR V with these rows, to its 'Z'. */
    static FakeWire rows(FakeWire f, byte[]... vals) throws Exception {
        f.P().T(new String[]{"V"}, new int[]{1043}).msg('X', descX(NZ_VARCHAR, 40, false));
        for (byte[] v : vals) f.msg('Y', rowY(v, false));
        return f.C("SELECT");
    }

    static final byte[] OK = {'o', 'k'};

    static SmartWireConnection utf8Conn(FakeWire f) throws Exception {
        WireConnection w = f.wire();
        w.charVarcharEncoding = CharEncoding.UTF8;
        return new SmartWireConnection(SmartWireConnection.wireSender(w), w);
    }

    static void transactions() throws Exception {
        // (1) 22021 inside a transaction: the server transaction is fine, so
        // the next statement and commit() work (no 25P02).
        {
            FakeWire f = new FakeWire().C("BEGIN").Z();
            rows(f, LATIN9).Z();
            f.P().T("N").D("1").C("SELECT").Z().C("COMMIT").Z();
            SmartWireConnection c = utf8Conn(f);
            c.setAutoCommit(false);
            try (Statement st = c.createStatement()) {
                try { st.executeQuery("SELECT V FROM T"); check(false, "tx: 22021 expected"); }
                catch (SQLDataException e) { check("22021".equals(e.getSQLState()), "tx: SQLSTATE 22021, got " + e.getSQLState()); }
                check(c.inTransaction() && !c.transactionFailed(), "tx: a decode error does not mark the transaction failed");
                try (ResultSet rs = st.executeQuery("SELECT 1")) { check(rs.next() && rs.getInt(1) == 1, "tx: the next statement runs"); }
            }
            c.commit();
            check(!c.inTransaction() && f.queries().equals(java.util.List.of("BEGIN", "SELECT V FROM T", "SELECT 1", "COMMIT")),
                "tx: commit() works after the decode error: " + f.queries());
        }
        // (1b) A server error after the decode error: the server SQLSTATE wins,
        // and the transaction is failed (25P02 until rollback()).
        {
            FakeWire f = new FakeWire().C("BEGIN").Z();
            rows(f, LATIN9).P().E("Divide by 0").Z();
            f.C("ROLLBACK").Z();
            SmartWireConnection c = utf8Conn(f);
            c.setAutoCommit(false);
            try (Statement st = c.createStatement()) {
                try { st.execute("SELECT V FROM T; SELECT 1/0"); check(false, "tx+E: an error expected"); }
                catch (SQLException e) { check("22012".equals(e.getSQLState()), "tx+E: the server SQLSTATE 22012 wins, got " + e.getSQLState()); }
                check(c.transactionFailed(), "tx+E: a server error marks the transaction failed");
                try { st.executeQuery("SELECT 1"); check(false, "tx+E: 25P02 expected"); }
                catch (SQLException e) { check("25P02".equals(e.getSQLState()), "tx+E: next statement 25P02, got " + e.getSQLState()); }
            }
            c.rollback();
            check(!c.inTransaction(), "tx+E: rollback() ends the transaction");
        }
        // (2) The reset of the decode error at each query: after
        // "SELECT bad; SELECT 1/0" the next query reads its own clean answer.
        {
            FakeWire f = rows(new FakeWire(), LATIN9).P().E("Divide by 0").Z();
            f.P().T("N").D("2").C("SELECT").Z();
            WireConnection w = f.wire();
            w.charVarcharEncoding = CharEncoding.UTF8;
            try { w.query("SELECT V FROM T; SELECT 1/0"); check(false, "reset: an error expected"); }
            catch (java.io.IOException e) {
                check(!(e instanceof WireConnection.CharDecodeFailure) && String.valueOf(e.getMessage()).contains("Divide by 0"),
                    "reset: the server error is reported: " + e);
            }
            check("2".equals(w.query("SELECT 2").rows.get(0)[0]), "reset: the next query has no old decode error");
        }
        // (3) MUST: an early close of a streamed set inside a transaction. The
        // drain reads a bad row that the caller never read: no error, no 25P02.
        {
            FakeWire f = new FakeWire().C("BEGIN").Z();
            rows(f, OK, OK, LATIN9, OK).Z();
            f.P().T("N").D("3").C("SELECT").Z().C("COMMIT").Z();
            SmartWireConnection c = utf8Conn(f);
            c.setAutoCommit(false);
            // The drain of a close logs an error of the rest of the set as a
            // WARNING. The bad row was never read, so no warning may name it.
            java.util.List<String> warnings = new java.util.ArrayList<>();
            java.util.logging.Handler h = new java.util.logging.Handler() {
                @Override public void publish(java.util.logging.LogRecord r) { warnings.add(r.getMessage()); }
                @Override public void flush() { }
                @Override public void close() { }
            };
            SmartWireConnection.LOG.addHandler(h);
            try (Statement st = c.createStatement()) {
                st.setFetchSize(1);
                ResultSet rs = st.executeQuery("SELECT V FROM T");
                check(rs.next() && "ok".equals(rs.getString(1)), "early close: the first row");
                rs.close();   // must not throw: the bad row was never read
                SmartWireConnection.LOG.removeHandler(h);
                check(warnings.stream().noneMatch(m -> String.valueOf(m).contains("UTF-8")),
                    "early close: the drain reports no decode error of a row never read: " + warnings);
                check(!c.transactionFailed(), "early close: the transaction is not failed");
                try (ResultSet r2 = st.executeQuery("SELECT 3")) { check(r2.next() && r2.getInt(1) == 3, "early close: the next statement runs"); }
            }
            c.commit();
            check(!c.inTransaction(), "early close: commit() works");
        }
        // (4) A second query while a streamed set holds a bad row (RESUME_BUFFER):
        // the driver buffers the rest, the new query runs, the transaction is
        // not failed, and the old set gives 22021 when it reaches the bad row.
        {
            FakeWire f = new FakeWire().C("BEGIN").Z();
            rows(f, OK, OK, LATIN9).Z();
            f.P().T("N").D("4").C("SELECT").Z().C("COMMIT").Z();
            SmartWireConnection c = utf8Conn(f);
            c.setAutoCommit(false);
            Statement s1 = c.createStatement();
            s1.setFetchSize(1);
            ResultSet rs = s1.executeQuery("SELECT V FROM T");
            check(rs.next() && "ok".equals(rs.getString(1)), "buffer: the first row");
            try (Statement s2 = c.createStatement(); ResultSet r2 = s2.executeQuery("SELECT 4")) {
                check(r2.next() && r2.getInt(1) == 4, "buffer: the second query reads its own answer");
            }
            check(!c.transactionFailed(), "buffer: a decode error alone does not mark the transaction failed");
            boolean threw = false;
            try { while (rs.next()) { /* the good rows */ } }
            catch (SQLDataException e) { threw = "22021".equals(e.getSQLState()); }
            check(threw, "buffer: the old set gives 22021 at the bad row");
            s1.close();
            c.commit();
            check(!c.inTransaction(), "buffer: commit() works");
        }
    }

    // ---- the decode of a table row (dbos 'X' descriptor and 'Y' tuple) ----

    /** dbos descriptor with one field of {@code type}: varying (index 0) or fixed at offset 2. */
    static byte[] descX(int type, int size, boolean fixed) {
        ByteBuffer b = ByteBuffer.allocate(36 + 36);
        b.putInt(0); b.putInt(0); b.putInt(0); b.putInt(0);
        b.putInt(fixed ? 1 : 0); b.putInt(fixed ? 0 : 1);
        b.putInt(fixed ? 2 + size : 2); b.putInt(2 + size + 2); b.putInt(1);
        b.putInt(type); b.putInt(size); b.putInt(size);
        b.putInt(fixed ? 2 : 0); b.putInt(0); b.putInt(0); b.putInt(0);
        b.putInt(fixed ? size : 0); b.putInt(0);
        return b.array();
    }

    /** dbos tuple: int32 record length, then 2 bytes, then the field. */
    static byte[] rowY(byte[] v, boolean fixed) {
        int fieldLen = fixed ? v.length : 2 + v.length;
        int rec = 2 + fieldLen + (fieldLen % 2);
        ByteBuffer b = ByteBuffer.allocate(4 + rec);
        b.putInt(rec); b.put((byte) 0).put((byte) 0);
        if (!fixed) { b.order(ByteOrder.LITTLE_ENDIAN).putShort((short) (2 + v.length)); b.order(ByteOrder.BIG_ENDIAN); }
        b.put(v);
        return b.array();
    }

    /** A table SELECT of one column: 'T' with the CHAR family OID, 'X', 'Y', 'C', 'Z'. */
    static FakeWire tableAnswer(FakeWire f, int oid, int type, int size, boolean fixed, byte[] v) throws Exception {
        return f.P().T(new String[]{"V"}, new int[]{oid}).msg('X', descX(type, size, fixed)).msg('Y', rowY(v, fixed)).C("SELECT").Z();
    }

    static String read(CharEncoding enc, int oid, int type, int size, boolean fixed, byte[] v) throws Exception {
        FakeWire f = tableAnswer(new FakeWire(), oid, type, size, fixed, v);
        WireConnection w = f.wire();
        w.charVarcharEncoding = enc;
        return w.query("SELECT V FROM T").rows.get(0)[0];
    }

    static void decode() throws Exception {
        // LATIN9 (default): the stored bytes give the text that was written.
        check(new WireConnection().charVarcharEncoding == CharEncoding.LATIN9, "the wire default is LATIN9");
        check(TEXT.equals(read(CharEncoding.LATIN9, 1043, NZ_VARCHAR, 40, false, LATIN9)), "latin9 VARCHAR");
        check(TEXT.equals(read(CharEncoding.LATIN9, 1042, NZ_CHAR, 12, true, LATIN9)), "latin9 CHAR");
        // LATIN1: the eight LATIN9 positions keep their ISO 8859-1 meaning.
        String l1 = "\u00a4uro \u00a6 \u00b8 \u00bd \u00be";
        check(l1.equals(read(CharEncoding.LATIN1, 1043, NZ_VARCHAR, 40, false, LATIN9)), "latin1 VARCHAR");
        check(l1.equals(read(CharEncoding.LATIN1, 1042, NZ_CHAR, 12, true, LATIN9)), "latin1 CHAR");
        // UTF8: UTF-8 bytes that a loader stored give their text.
        byte[] u8 = "\u20acuro \u0160".getBytes(StandardCharsets.UTF_8);
        check("\u20acuro \u0160".equals(read(CharEncoding.UTF8, 1043, NZ_VARCHAR, 40, false, u8)), "utf8 VARCHAR");
        // CHAR stored varying: the pad is in bytes up to the declared width,
        // so a 3-byte euro sign in CHAR(5) gets 2 spaces, not 4.
        check("\u20ac  ".equals(read(CharEncoding.UTF8, 1042, NZ_VARFIXEDCHAR, 5, false, "\u20ac".getBytes(StandardCharsets.UTF_8))),
            "utf8 CHAR stored varying pads in bytes");
        check("ab   ".equals(read(CharEncoding.LATIN9, 1042, NZ_VARFIXEDCHAR, 5, false, new byte[]{'a', 'b'})),
            "latin9 CHAR stored varying still pads to the width");

        // UTF8 with LATIN9 bytes: refused, never U+FFFD, and the session stays in step.
        FakeWire f = tableAnswer(new FakeWire(), 1043, NZ_VARCHAR, 40, false, LATIN9);
        f.P().T("N").D("7").C("SELECT").Z();
        WireConnection w = f.wire();
        w.charVarcharEncoding = CharEncoding.UTF8;
        try {
            String[] row = w.query("SELECT V FROM T").rows.get(0);
            check(false, "utf8 must refuse LATIN9 bytes, got " + row[0]);
        } catch (WireConnection.CharDecodeFailure e) {
            String m = String.valueOf(e.getMessage());
            check(m.contains("column 1 (V)") && m.contains("char_varchar_encoding") && m.contains("UTF-8"), "the error names the column and the key: " + m);
            check(!m.contains("\ufffd") && !m.contains("uro"), "the error does not show the value: " + m);
        }
        check(w.isOpen(), "the connection stays open after the decode error");
        check("7".equals(w.query("SELECT 7").rows.get(0)[0]), "the next query reads its own answer (the wire is in step)");

        // A row with no table ('D' text row) is UTF-8 for every value of the option.
        for (CharEncoding enc : CharEncoding.values()) {
            FakeWire d = new FakeWire();
            d.P().T(new String[]{"V"}, new int[]{1043}).D(TEXT).C("SELECT").Z();
            WireConnection dw = d.wire();
            dw.charVarcharEncoding = enc;
            FakeWire.set(dw, "utf8Session", true);   // connect() sets it after "set nz_encoding to 'utf8'"
            check(TEXT.equals(dw.query("SELECT 'x'").rows.get(0)[0]), "text row with " + enc + " decodes UTF-8");
        }

        // The JDBC API: SQLDataException 22021, and the Statement stays usable.
        FakeWire s = tableAnswer(new FakeWire(), 1043, NZ_VARCHAR, 40, false, LATIN9);
        s.P().T("N").D("8").C("SELECT").Z();
        SmartWireConnection c = s.connection();
        s.wire.charVarcharEncoding = CharEncoding.UTF8;
        try (Statement st = c.createStatement()) {
            try {
                st.executeQuery("SELECT V FROM T");
                check(false, "executeQuery must throw");
            } catch (SQLDataException e) {
                check("22021".equals(e.getSQLState()), "SQLSTATE 22021, got " + e.getSQLState());
            }
            try (ResultSet rs = st.executeQuery("SELECT 8")) {
                check(rs.next() && rs.getInt(1) == 8, "the connection runs the next statement");
            }
        }

        // A streamed set (#816, fetch size 1): the good rows come, then next()
        // throws 22021 at the bad row, and the connection stays in step.
        FakeWire g = new FakeWire().P().T(new String[]{"V"}, new int[]{1043}).msg('X', descX(NZ_VARCHAR, 40, false));
        g.msg('Y', rowY(new byte[]{'o', 'k'}, false)).msg('Y', rowY(new byte[]{'o', 'k'}, false)).msg('Y', rowY(LATIN9, false));
        g.msg('Y', rowY(new byte[]{'o', 'k'}, false)).C("SELECT").Z();
        g.P().T("N").D("9").C("SELECT").Z();
        WireConnection gw = g.wire();
        gw.charVarcharEncoding = CharEncoding.UTF8;
        SmartWireConnection gc = new SmartWireConnection(SmartWireConnection.wireSender(gw), gw);
        try (Statement st = gc.createStatement()) {
            st.setFetchSize(1);
            ResultSet rs = st.executeQuery("SELECT V FROM T");
            check(rs.next() && "ok".equals(rs.getString(1)) && rs.next() && "ok".equals(rs.getString(1)), "streamed: the good rows come first");
            try {
                rs.next();
                check(false, "streamed: next() at the bad row must throw, got " + rs.getString(1));
            } catch (SQLDataException e) {
                check("22021".equals(e.getSQLState()), "streamed: SQLSTATE 22021, got " + e.getSQLState());
            }
            check(gw.isOpen(), "streamed: the connection stays open");
            try (ResultSet r2 = st.executeQuery("SELECT 9")) {
                check(r2.next() && r2.getInt(1) == 9, "streamed: the next statement reads its own answer");
            }
        }
    }
}
