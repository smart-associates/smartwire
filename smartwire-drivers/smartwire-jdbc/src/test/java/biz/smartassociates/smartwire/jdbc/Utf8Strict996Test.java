package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.io.ByteArrayOutputStream;
import java.io.DataOutputStream;
import java.nio.charset.StandardCharsets;
import java.sql.*;

/**
 * #996: NCHAR, NVARCHAR and text-format ('D') values are UTF-8 on the
 * wire. Bytes that are not UTF-8 must fail the statement with SQLSTATE 22021
 * and the column name, never become U+FFFD in silence. The driver reads the
 * answer to its 'Z' first, so the connection stays in step. Offline, no
 * appliance (both NPS releases refuse to store such bytes in NVARCHAR, so a
 * live run cannot make them). Each check below fails without the #996 guard.
 */
public class Utf8Strict996Test {
    static int checks;
    static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError("FAIL " + what);
        checks++;
    }

    /** The DBOS field type codes of WireConnection (package-private there). */
    static final int NZ_NCHAR = 25, NZ_NVARCHAR = 26;
    /** LATIN9 bytes of "€uro": 0xA4 is not a valid UTF-8 start byte. */
    static final byte[] BAD = {(byte) 0xA4, 'u', 'r', 'o'};
    /** A truncated 3-byte sequence (the first two bytes of the euro sign). */
    static final byte[] TRUNC = {'a', (byte) 0xE2, (byte) 0x82};
    static final byte[] OK = {'o', 'k'};

    public static void main(String[] a) throws Exception {
        tableTypes();
        textRows();
        jdbcApi();
        System.out.println("[OK] Utf8Strict996Test: " + checks + " checks passed");
    }

    /** A table SELECT of column V (type, varying) with these values, to its 'Z'. */
    static FakeWire table(FakeWire f, int oid, int type, int size, byte[]... vals) throws Exception {
        f.P().T(new String[]{"V"}, new int[]{oid}).msg('X', CharEncoding956Test.descX(type, size, false));
        for (byte[] v : vals) f.msg('Y', CharEncoding956Test.rowY(v, false));
        return f.C("SELECT").Z();
    }

    /** One 'D' text row with these raw value bytes. */
    static byte[] rawD(byte[]... vals) throws Exception {
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        DataOutputStream d = new DataOutputStream(b);
        byte[] bm = new byte[(vals.length + 7) / 8];
        for (int i = 0; i < vals.length; i++) bm[i / 8] |= (byte) (0x80 >> (i % 8));
        d.write(bm);
        for (byte[] v : vals) { d.writeInt(v.length + 4); d.write(v); }
        return b.toByteArray();
    }

    static void refused(WireConnection w, String sql, String type, String col) throws Exception {
        try {
            String[] row = w.query(sql).rows.get(0);
            check(false, type + ": bytes that are not UTF-8 must fail, got " + row[0]);
        } catch (WireConnection.CharDecodeFailure e) {
            String m = String.valueOf(e.getMessage());
            check(m.contains(col) && m.contains(type) && m.contains("UTF-8"), type + ": the error names the column and the type: " + m);
            check(!m.contains("�") && !m.contains("uro"), type + ": the error does not show the value: " + m);
            check(!m.contains("char_varchar_encoding"), type + ": the CHAR/VARCHAR option is not the advice for a UTF-8 type: " + m);
        }
        check(w.isOpen(), type + ": the connection stays open");
    }

    static void tableTypes() throws Exception {
        // Valid UTF-8 still reads unchanged (the live values of the issue).
        String t1 = "€uro Š ž œ Ÿ", t2 = "café ż €";
        FakeWire ok = table(new FakeWire(), 2530, NZ_NVARCHAR, 40,
            t1.getBytes(StandardCharsets.UTF_8), t2.getBytes(StandardCharsets.UTF_8));
        java.util.List<String[]> rows = ok.wire().query("SELECT V FROM T").rows;
        check(t1.equals(rows.get(0)[0]) && t2.equals(rows.get(1)[0]), "valid NVARCHAR reads unchanged");

        // #1063: JSON and JSONB left this list. They have no fixed wire
        // encoding (session-settings 9.11); Json1063Test has their rule.
        int[][] cases = {{NZ_NVARCHAR, 40}, {NZ_NCHAR, 10}};
        String[] names = {"NVARCHAR", "NCHAR"};
        for (int k = 0; k < cases.length; k++) {
            for (byte[] bad : new byte[][]{BAD, TRUNC}) {
                // A good row, the bad row, a good row: no row is returned, the
                // error comes at the 'Z', and the next query reads its own answer.
                FakeWire f = table(new FakeWire(), 2530, cases[k][0], cases[k][1], OK, bad, OK);
                f.P().T("N").D("7").C("SELECT").Z();
                WireConnection w = f.wire();
                refused(w, "SELECT V FROM T", names[k], "column 1 (V)");
                check("7".equals(w.query("SELECT 7").rows.get(0)[0]), names[k] + ": the next query reads its own answer");
            }
        }
    }

    static void textRows() throws Exception {
        // A text row ('D'): every value is UTF-8 on a UTF-8 session, and a
        // non-CHAR value is UTF-8 on any session.
        for (boolean utf8 : new boolean[]{true, false}) {
            FakeWire f = new FakeWire();
            f.P().T(new String[]{"A", "B"}, new int[]{23, 25}).msg('D', rawD("1".getBytes(), BAD)).C("SELECT").Z();
            f.P().T("N").D("8").C("SELECT").Z();
            WireConnection w = f.wire();
            FakeWire.set(w, "utf8Session", utf8);
            refused(w, "SELECT 1, x", "text-format", "column 2 (B)");
            check("8".equals(w.query("SELECT 8").rows.get(0)[0]), "text row (utf8Session=" + utf8 + "): the next query reads its own answer");
        }
        // The static decode used by tests and by the 'D' path is strict too.
        try {
            WireConnection.decodeCell(25, TRUNC, true);
            check(false, "decodeCell must refuse bytes that are not UTF-8");
        } catch (Exception e) { check(e instanceof java.nio.charset.CharacterCodingException, "decodeCell: a CharacterCodingException, got " + e); }
        check("€".equals(WireConnection.decodeCell(25, "€".getBytes(StandardCharsets.UTF_8), true)), "decodeCell: valid UTF-8");
        // A CHAR family value on a LATIN9 session keeps its LATIN9 decode (no refusal).
        check("€uro".equals(WireConnection.decodeCell(1043, BAD, false)), "decodeCell: VARCHAR on a LATIN9 session is LATIN9");
        // Rows past setMaxRows are read and dropped: the caller never gets them, so they never fail.
        FakeWire m = new FakeWire();
        m.P().T(new String[]{"B"}, new int[]{25}).msg('D', rawD(OK)).msg('D', rawD(BAD)).C("SELECT").Z();
        WireConnection mw = m.wire();
        FakeWire.set(mw, "utf8Session", true);
        mw.maxRows = 1;
        check("ok".equals(mw.query("SELECT x").rows.get(0)[0]), "maxRows: a dropped bad row does not fail the query");
    }

    static void jdbcApi() throws Exception {
        // 22021 inside a transaction: the server is fine, so the transaction stays usable.
        {
            FakeWire f = new FakeWire().C("BEGIN").Z();
            table(f, 2530, NZ_NVARCHAR, 40, BAD);
            f.P().T("N").D("1").C("SELECT").Z().C("COMMIT").Z();
            WireConnection fw = f.wire();
            SmartWireConnection c = new SmartWireConnection(SmartWireConnection.wireSender(fw), fw);
            c.setAutoCommit(false);
            try (Statement st = c.createStatement()) {
                try { st.executeQuery("SELECT V FROM T"); check(false, "tx: 22021 expected"); }
                catch (SQLDataException e) {
                    check("22021".equals(e.getSQLState()), "tx: SQLSTATE 22021, got " + e.getSQLState());
                    check(String.valueOf(e.getMessage()).contains("column 1 (V)"), "tx: the message names the column: " + e.getMessage());
                }
                check(c.inTransaction() && !c.transactionFailed(), "tx: a decode error does not mark the transaction failed");
                try (ResultSet rs = st.executeQuery("SELECT 1")) { check(rs.next() && rs.getInt(1) == 1, "tx: the next statement runs"); }
            }
            c.commit();
            check(!c.inTransaction(), "tx: commit() works after the decode error");
        }
        // A server error after the decode error: the server SQLSTATE wins.
        {
            FakeWire f = new FakeWire().C("BEGIN").Z();
            f.P().T(new String[]{"V"}, new int[]{2530}).msg('X', CharEncoding956Test.descX(NZ_NVARCHAR, 40, false))
                .msg('Y', CharEncoding956Test.rowY(BAD, false)).C("SELECT").P().E("Divide by 0").Z();
            f.C("ROLLBACK").Z();
            WireConnection fw = f.wire();
            SmartWireConnection c = new SmartWireConnection(SmartWireConnection.wireSender(fw), fw);
            c.setAutoCommit(false);
            try (Statement st = c.createStatement()) {
                try { st.execute("SELECT V FROM T; SELECT 1/0"); check(false, "tx+E: an error expected"); }
                catch (SQLException e) { check("22012".equals(e.getSQLState()), "tx+E: the server SQLSTATE wins, got " + e.getSQLState()); }
                check(c.transactionFailed(), "tx+E: a server error marks the transaction failed");
            }
            c.rollback();
        }
        // A streamed text-row set: the good rows come, next() throws 22021 at
        // the bad row, and the next statement reads its own answer.
        {
            FakeWire f = new FakeWire();
            f.P().T(new String[]{"B"}, new int[]{25}).msg('D', rawD(OK)).msg('D', rawD(OK)).msg('D', rawD(BAD)).msg('D', rawD(OK)).C("SELECT").Z();
            f.P().T("N").D("9").C("SELECT").Z();
            WireConnection w = f.wire();
            FakeWire.set(w, "utf8Session", true);
            SmartWireConnection c = new SmartWireConnection(SmartWireConnection.wireSender(w), w);
            try (Statement st = c.createStatement()) {
                st.setFetchSize(1);
                ResultSet rs = st.executeQuery("SELECT x");
                check(rs.next() && "ok".equals(rs.getString(1)) && rs.next() && "ok".equals(rs.getString(1)), "streamed text: the good rows first");
                try { rs.next(); check(false, "streamed text: next() at the bad row must throw"); }
                catch (SQLDataException e) { check("22021".equals(e.getSQLState()), "streamed text: 22021, got " + e.getSQLState()); }
                try (ResultSet r2 = st.executeQuery("SELECT 9")) { check(r2.next() && r2.getInt(1) == 9, "streamed text: the next statement runs"); }
            }
        }
        // An early close of a streamed text-row set: the drain reads a bad row
        // that the caller never read. No error, and the next statement runs.
        {
            FakeWire f = new FakeWire().C("BEGIN").Z();
            f.P().T(new String[]{"B"}, new int[]{25}).msg('D', rawD(OK)).msg('D', rawD(OK)).msg('D', rawD(BAD)).C("SELECT").Z();
            f.P().T("N").D("3").C("SELECT").Z().C("COMMIT").Z();
            WireConnection w = f.wire();
            FakeWire.set(w, "utf8Session", true);
            SmartWireConnection c = new SmartWireConnection(SmartWireConnection.wireSender(w), w);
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
                ResultSet rs = st.executeQuery("SELECT x");
                check(rs.next() && "ok".equals(rs.getString(1)), "early close: the first row");
                rs.close();   // must not throw: the bad row was never read
                SmartWireConnection.LOG.removeHandler(h);
                check(warnings.stream().noneMatch(m -> String.valueOf(m).contains("UTF-8")),
                    "early close: the drain reports no decode error of a row never read: " + warnings);
                check(!c.transactionFailed(), "early close: the transaction is not failed");
                try (ResultSet r2 = st.executeQuery("SELECT 3")) { check(r2.next() && r2.getInt(1) == 3, "early close: the next statement runs"); }
            } finally { SmartWireConnection.LOG.removeHandler(h); }
            c.commit();
            check(!c.inTransaction(), "early close: commit() works");
        }
    }
}
