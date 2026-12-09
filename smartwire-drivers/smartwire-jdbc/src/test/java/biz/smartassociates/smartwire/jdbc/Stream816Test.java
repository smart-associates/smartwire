package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.io.*;
import java.lang.reflect.Field;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.sql.*;

/**
 * #816: a result set streams from the socket in batches of the fetch size.
 * The pom runs this test in a JVM with -Xmx64m. Before the fix, the driver
 * read all 1,000,000 rows into memory before executeQuery returned: the heap
 * ran out, and the driver read the bytes of the whole answer before the
 * first next(). The checks:
 *   1. 1,000,000 one-column rows in -Xmx64m, with the default fetch size and with 1000;
 *   2. executeQuery reads only the first batch from the socket;
 *   3. close after 10 rows reads the rest of the answer, never closes the socket,
 *      and the next query reads its own answer;
 *   4. a second query while a set is open keeps the set readable (rest in memory);
 *   5. an error after some rows throws (with a SQLSTATE), never reads as the end;
 *   6. getMoreResults and getUpdateCount after a streamed set;
 *   7. Connection.close reads the rest of an open set before the socket closes;
 *   8. #740: a hostile row in a later batch still closes the session with an error.
 */
public class Stream816Test {
    static int fails;
    static void check(boolean ok, String what) {
        System.out.println((ok ? "PASS " : "FAIL ") + what);
        if (!ok) fails++;
    }

    public static void main(String[] a) throws Exception {
        bigResult(0);
        bigResult(1000);
        lazyAndEarlyClose();
        secondQueryWhileOpen();
        errorAfterRows();
        moreResults();
        connectionCloseDrains();
        hostileRowInLaterBatch();
        System.out.println(fails == 0 ? "Stream816Test: ALL PASS" : "Stream816Test: " + fails + " FAIL");
        if (fails != 0) System.exit(1);
    }

    // ---- 1: memory bound ---------------------------------------------------

    static final int BIG = 1_000_000;

    /** A server that sends P, T (one INT8 column), BIG 'D' rows, C, Z, made as the client reads. */
    static final class BigAnswer extends InputStream {
        private final byte[] head, tail;
        private byte[] cur;
        private int pos, row = -1;
        long served;
        BigAnswer() throws IOException {
            FakeWire h = new FakeWire().P().T(new String[]{"N"}, new int[]{20});
            head = h.serverBytes();
            tail = new FakeWire().C("SELECT").Z().serverBytes();
            cur = head;
        }
        @Override public int read() throws IOException {
            while (pos >= cur.length) {
                if (cur == tail) return -1;
                row++;
                if (row < BIG) cur = rowBytes(row); else cur = tail;
                pos = 0;
            }
            served++;
            return cur[pos++] & 0xFF;
        }
        @Override public int read(byte[] b, int o, int l) throws IOException {
            int n = 0;
            while (n < l) {
                int c = read();
                if (c < 0) return n == 0 ? -1 : n;
                b[o + n++] = (byte) c;
                if (pos >= cur.length) break;
            }
            return n;
        }
        @Override public int available() { return 0; }
        static byte[] rowBytes(int i) throws IOException {
            return new FakeWire().D(String.valueOf(1_000_000_000L + i)).serverBytes();
        }
    }

    static WireConnection wireOver(InputStream in) throws Exception {
        WireConnection w = new WireConnection();
        set(w, "sock", new Socket());
        set(w, "out", new ByteArrayOutputStream());
        set(w, "in", in);
        return w;
    }

    static void bigResult(int fetch) throws Exception {
        BigAnswer in = new BigAnswer();
        WireConnection w = wireOver(in);
        SmartWireConnection c = new SmartWireConnection(SmartWireConnection.wireSender(w), w);
        Statement st = c.createStatement();
        if (fetch > 0) st.setFetchSize(fetch);
        long rows = 0, sum = 0, peak = 0;
        Runtime rt = Runtime.getRuntime();
        String err = null;
        try (ResultSet rs = st.executeQuery("select n from t816_big")) {
            while (rs.next()) {
                rows++;
                sum += rs.getLong(1) - 1_000_000_000L;
                if ((rows & 0xFFFF) == 0) peak = Math.max(peak, rt.totalMemory() - rt.freeMemory());
            }
        } catch (SQLException e) { err = e.getMessage(); }
        long want = (long) BIG * (BIG - 1) / 2;
        check(err == null && rows == BIG && sum == want, "fetch " + fetch + ": 1,000,000 rows read in a "
            + (rt.maxMemory() >> 20) + " MB heap (rows " + rows + ", error " + err + ")");
        System.out.println("  peak used heap seen: " + (peak >> 20) + " MB");
        check(w.isOpen() && !w.hasOpenStream(), "fetch " + fetch + ": the session is in step after the end");
        st.close();
    }

    // ---- helpers for the scripted answers ----------------------------------

    static final int ROWS = 5000;

    /** One answer: ROWS 'D' rows of one int column, then C and Z. */
    static FakeWire big(FakeWire f) throws IOException {
        f.P().T("N");
        for (int i = 0; i < ROWS; i++) f.D(String.valueOf(i));
        return f.C("SELECT").Z();
    }

    /** Counts the bytes the driver read. */
    static final class Counting extends FilterInputStream {
        long n;
        Counting(InputStream in) { super(in); }
        @Override public int read() throws IOException { int c = super.read(); if (c >= 0) n++; return c; }
        @Override public int read(byte[] b, int o, int l) throws IOException { int r = super.read(b, o, l); if (r > 0) n += r; return r; }
    }

    static Counting count(WireConnection w) throws Exception {
        Field f = WireConnection.class.getDeclaredField("in"); f.setAccessible(true);
        Counting c = new Counting((InputStream) f.get(w));
        f.set(w, c);
        return c;
    }

    static SmartWireConnection conn(WireConnection w) {
        return new SmartWireConnection(SmartWireConnection.wireSender(w), w);
    }

    // ---- 2 and 3 -------------------------------------------------------------

    static void lazyAndEarlyClose() throws Exception {
        FakeWire f = big(new FakeWire());
        int firstEnd = f.size();
        f.select("X", "after").Z();
        WireConnection w = f.wire();
        Counting in = count(w);
        SmartWireConnection c = conn(w);
        Statement st = c.createStatement();
        st.setFetchSize(100);
        ResultSet rs = st.executeQuery("select n from t816_a");
        check(in.n < firstEnd / 10, "executeQuery read only the first batch (" + in.n + " of " + firstEnd + " bytes)");
        int got = 0;
        boolean order = true;
        while (got < 10 && rs.next()) { if (rs.getInt(1) != got) order = false; got++; }
        check(got == 10 && order && rs.getRow() == 10, "10 rows in order, getRow 10");
        rs.close();
        check(in.n == firstEnd, "close after 10 rows read the rest of the answer to its 'Z' (" + in.n + " of " + firstEnd + ")");
        check(w.isOpen(), "close after 10 rows did not close the socket (#188)");
        ResultSet r2 = st.executeQuery("select 'after'");
        check(r2.next() && "after".equals(r2.getString(1)), "the next query reads its own answer");
        c.close();
    }

    // ---- 4 -------------------------------------------------------------------

    static void secondQueryWhileOpen() throws Exception {
        FakeWire f = big(new FakeWire()).select("X", "other").Z();
        WireConnection w = f.wire();
        SmartWireConnection c = conn(w);
        Statement s1 = c.createStatement();
        s1.setFetchSize(50);
        ResultSet rs = s1.executeQuery("select n from t816_a");
        int got = 0;
        while (got < 10 && rs.next()) got++;
        Statement s2 = c.createStatement();
        ResultSet r2 = s2.executeQuery("select 'other'");
        check(r2.next() && "other".equals(r2.getString(1)), "a second query while a set is open gets its own answer");
        boolean order = true;
        while (rs.next()) { if (rs.getInt(1) != got) order = false; got++; }
        check(order && got == ROWS, "the open set still gives all " + ROWS + " rows in order (got " + got + ")");
        check(rs.isAfterLast() && !rs.next(), "the open set ends after its last row");
        c.close();
    }

    // ---- 5 -------------------------------------------------------------------

    static void errorAfterRows() throws Exception {
        FakeWire f = new FakeWire().P().T("N");
        for (int i = 0; i < 300; i++) f.D(String.valueOf(i));
        f.E("Divide by 0").Z().select("X", "ok").Z();
        WireConnection w = f.wire();
        SmartWireConnection c = conn(w);
        Statement st = c.createStatement();
        st.setFetchSize(100);
        ResultSet rs = st.executeQuery("select 1/(299-n) from t816_e");
        int got = 0;
        SQLException err = null;
        try { while (rs.next()) got++; } catch (SQLException e) { err = e; }
        check(err != null && got == 300, "an error after 300 rows throws after the rows (rows " + got + ", error "
            + (err == null ? "none" : err.getMessage()) + ")");
        check(err != null && err.getSQLState() != null, "the error has a SQLSTATE (" + (err == null ? null : err.getSQLState()) + ")");
        ResultSet r2 = st.executeQuery("select 'ok'");
        check(r2.next() && "ok".equals(r2.getString(1)) && w.isOpen(), "the session works after the error");
        c.close();
    }

    // ---- 6 -------------------------------------------------------------------

    static void moreResults() throws Exception {
        FakeWire f = new FakeWire().P().T("N");
        for (int i = 0; i < ROWS; i++) f.D(String.valueOf(i));
        f.C("SELECT").P().T("Y").D("second").C("SELECT").P().C("INSERT 0 3").Z();
        WireConnection w = f.wire();
        SmartWireConnection c = conn(w);
        Statement st = c.createStatement();
        st.setFetchSize(100);
        check(st.execute("select n from t816_a; select 'second'; insert into t816_b values (1),(2),(3)"), "execute: first result is a row set");
        ResultSet rs = st.getResultSet();
        rs.next();
        check(st.getUpdateCount() == -1, "getUpdateCount is -1 on the row set");
        check(st.getMoreResults(), "getMoreResults: the second row set");
        ResultSet r2 = st.getResultSet();
        check(r2.next() && "second".equals(r2.getString(1)) && !r2.next(), "the second set has its one row");
        check(!st.getMoreResults() && st.getUpdateCount() == 3, "then the INSERT count 3");
        check(!st.getMoreResults() && st.getUpdateCount() == -1, "then no more results");
        check(w.isOpen() && !w.hasOpenStream(), "the session is in step");
        c.close();
    }

    // ---- 7 -------------------------------------------------------------------

    static void connectionCloseDrains() throws Exception {
        FakeWire f = big(new FakeWire());
        int end = f.size();
        WireConnection w = f.wire();
        Counting in = count(w);
        SmartWireConnection c = conn(w);
        Statement st = c.createStatement();
        st.setFetchSize(100);
        ResultSet rs = st.executeQuery("select n from t816_a");
        rs.next();
        long before = in.n;
        c.close();
        check(before < end && in.n == end, "Connection.close read the rest of the open set before the close (" + in.n + " of " + end + ")");
    }

    // ---- 8 -------------------------------------------------------------------

    static void hostileRowInLaterBatch() throws Exception {
        FakeWire f = new FakeWire().P().T("N");
        for (int i = 0; i < 250; i++) f.D(String.valueOf(i));
        // #740: a 'D' row with bytes after its last value.
        f.msg('D', new byte[]{(byte) 0x80, 0, 0, 0, 5, '1', 9, 9});
        f.C("SELECT").Z();
        WireConnection w = f.wire();
        SmartWireConnection c = conn(w);
        Statement st = c.createStatement();
        st.setFetchSize(100);
        ResultSet rs = st.executeQuery("select n from t816_h");
        int got = 0;
        SQLException err = null;
        try { while (rs.next()) got++; } catch (SQLException e) { err = e; }
        check(err != null && got == 250 && err.getMessage().contains("malformed"),
            "a hostile row in a later batch throws (rows " + got + ", " + (err == null ? "no error" : err.getMessage()) + ")");
        check(!w.isOpen(), "and the session is closed (its read position is unknown)");
    }

    static void set(Object o, String f, Object v) throws Exception {
        Field fl = WireConnection.class.getDeclaredField(f); fl.setAccessible(true); fl.set(o, v);
    }

    @SuppressWarnings("unused")
    private static byte[] utf8(String s) { return s.getBytes(StandardCharsets.UTF_8); }
}
