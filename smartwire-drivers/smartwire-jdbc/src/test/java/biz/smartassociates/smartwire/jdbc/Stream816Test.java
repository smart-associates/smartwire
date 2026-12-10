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
 *   8. #740: a hostile row in a later batch still closes the session with an error;
 *   9. the query timeout counts only server wait: a slow reader of a fast server reads every row;
 *  10. a server stall in a later batch still times out (57014), and the server text stays in the message;
 *  11. the timeout is per batch read: many fast batches whose total wait exceeds it still read every row;
 *  12. Statement.cancel() between two batches sends the cancel; the next read throws 57014;
 *  13. #828: an early close in auto-commit mode of one SELECT sends no cancel; it drains, with no error;
 *  14. an early close inside a transaction sends no cancel (a cancel would abort the transaction).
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
        slowReaderKeepsRows();
        stallInBatchTimesOut();
        manyFastBatchesUnderTimeout();
        cancelBetweenBatches();
        earlyCloseAutoCommitCancels();
        earlyCloseInTransactionDoesNotCancel();
        connectionCloseSendsNoCancel(false);
        connectionCloseSendsNoCancel(true);
        connectionCloseDeadServerIsAnError();
        connectionCloseSlowServerNoError();
        drainTimeoutProperty();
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

    // ---- 9 and 10: query timeout -----------------------------------------------

    static void slowReaderKeepsRows() throws Exception {
        FakeWire f = new FakeWire().P().T("N");
        for (int i = 0; i < 60; i++) f.D(String.valueOf(i));
        f.C("SELECT").Z();
        WireConnection w = f.wire();
        set(w, "haveBackendKey", true);   // a timeout needs a cancel key
        SmartWireConnection c = conn(w);
        Statement st = c.createStatement();
        st.setQueryTimeout(1);
        st.setFetchSize(10);
        int got = 0;
        SQLException err = null;
        try (ResultSet rs = st.executeQuery("select n from t816_slow")) {
            while (rs.next()) { got++; Thread.sleep(30); }   // 60 x 30 ms = 1.8 s, past the 1 s timeout
        } catch (SQLException e) { err = e; }
        check(err == null && got == 60, "a slow reader (1.8 s) with a 1 s timeout reads all 60 rows (rows " + got
            + ", error " + (err == null ? "none" : err.getMessage()) + ")");
        c.close();
    }

    static void stallInBatchTimesOut() throws Exception {
        FakeWire f = new FakeWire().P().T("N");
        for (int i = 0; i < 10; i++) f.D(String.valueOf(i));
        int gateAt = f.size();
        for (int i = 10; i < 15; i++) f.D(String.valueOf(i));
        f.E("Query was cancelled.").Z();
        java.util.concurrent.CountDownLatch reached = new java.util.concurrent.CountDownLatch(1);
        java.util.concurrent.CountDownLatch open = new java.util.concurrent.CountDownLatch(1);
        f.gate(gateAt, reached, open);
        // The cancel socket: the "server" applies the cancel (opens the gate) and closes.
        java.net.ServerSocket cancelSrv = new java.net.ServerSocket(0, 5, java.net.InetAddress.getLoopbackAddress());
        Thread t = new Thread(() -> {
            try (Socket s = cancelSrv.accept()) { s.getInputStream().read(new byte[16]); open.countDown(); }
            catch (IOException ignore) { }
        });
        t.setDaemon(true); t.start();
        WireConnection w = f.wire();
        set(w, "haveBackendKey", true);
        set(w, "peerAddr", cancelSrv.getInetAddress());
        set(w, "peerPort", cancelSrv.getLocalPort());
        SmartWireConnection c = conn(w);
        Statement st = c.createStatement();
        st.setQueryTimeout(1);
        st.setFetchSize(10);
        int got = 0;
        SQLException err = null;
        long t0 = System.nanoTime();
        try (ResultSet rs = st.executeQuery("select n from t816_stall")) {
            while (rs.next()) got++;
        } catch (SQLException e) { err = e; }
        long ms = (System.nanoTime() - t0) / 1_000_000;
        check(err instanceof SQLTimeoutException && "57014".equals(err.getSQLState()) && got == 15,
            "a server stall in a later batch times out with 57014 after " + ms + " ms (rows " + got + ", "
            + (err == null ? "no error" : err.getClass().getSimpleName() + " " + err.getSQLState() + ": " + err.getMessage()) + ")");
        check(err != null && err.getMessage().contains("ERROR:  Query was cancelled."), "the server text stays in the message unchanged");
        check(w.isOpen(), "the session stays open after the cancel and drain");
        cancelSrv.close();
        c.close();
    }

    /** A cancel socket: counts each CancelRequest that arrives. */
    static final class CancelServer implements AutoCloseable {
        final java.net.ServerSocket srv;
        final java.util.concurrent.atomic.AtomicInteger seen = new java.util.concurrent.atomic.AtomicInteger();
        CancelServer() throws IOException {
            srv = new java.net.ServerSocket(0, 5, java.net.InetAddress.getLoopbackAddress());
            Thread t = new Thread(() -> {
                while (!srv.isClosed()) {
                    try (Socket s = srv.accept()) { s.getInputStream().read(new byte[16]); seen.incrementAndGet(); }
                    catch (IOException ignore) { }
                }
            });
            t.setDaemon(true); t.start();
        }
        void attach(WireConnection w) throws Exception {
            set(w, "haveBackendKey", true);
            set(w, "peerAddr", srv.getInetAddress());
            set(w, "peerPort", srv.getLocalPort());
        }
        @Override public void close() throws IOException { srv.close(); }
    }

    static void manyFastBatchesUnderTimeout() throws Exception {
        FakeWire f = new FakeWire().P().T("N");
        java.util.List<Integer> starts = new java.util.ArrayList<>();
        for (int i = 0; i < 300; i++) { if (i % 10 == 0) starts.add(f.size()); f.D(String.valueOf(i)); }
        f.C("SELECT").Z();
        WireConnection w = f.wire();
        // The server waits 100 ms before each batch: 30 x 100 ms = 3 s of server wait in all.
        Field fi = WireConnection.class.getDeclaredField("in"); fi.setAccessible(true);
        InputStream raw = (InputStream) fi.get(w);
        fi.set(w, new InputStream() {
            int pos;
            @Override public int read() throws IOException {
                if (starts.contains(pos)) { try { Thread.sleep(100); } catch (InterruptedException e) { throw new IOException(e); } }
                int c = raw.read(); if (c >= 0) pos++; return c;
            }
            @Override public int read(byte[] b, int o, int l) throws IOException {
                if (l == 0) return 0; int c = read(); if (c < 0) return -1; b[o] = (byte) c; return 1;
            }
        });
        set(w, "haveBackendKey", true);
        SmartWireConnection c = conn(w);
        Statement st = c.createStatement();
        st.setQueryTimeout(1);
        st.setFetchSize(10);
        int got = 0; SQLException err = null;
        try (ResultSet rs = st.executeQuery("select n from t816_fast")) { while (rs.next()) got++; }
        catch (SQLException e) { err = e; }
        check(err == null && got == 300, "30 batches with 3 s of server wait in all, 1 s timeout per read: all 300 rows (rows "
            + got + ", error " + (err == null ? "none" : err.getMessage()) + ")");
        c.close();
    }

    static void cancelBetweenBatches() throws Exception {
        FakeWire f = new FakeWire().P().T("N");
        for (int i = 0; i < 15; i++) f.D(String.valueOf(i));
        f.E("Query was cancelled.").Z().select("X", "ok").Z();
        WireConnection w = f.wire();
        try (CancelServer cs = new CancelServer()) {
            cs.attach(w);
            SmartWireConnection c = conn(w);
            Statement st = c.createStatement();
            st.setFetchSize(10);
            ResultSet rs = st.executeQuery("select n from t816_c");
            rs.next();
            st.cancel();
            check(cs.seen.get() == 1, "Statement.cancel() between batches sent the cancel request (seen " + cs.seen.get() + ")");
            int got = 1; SQLException err = null;
            try { while (rs.next()) got++; } catch (SQLException e) { err = e; }
            check(err != null && "57014".equals(err.getSQLState()), "the read after the cancel throws 57014 ("
                + (err == null ? "no error, rows " + got : err.getSQLState() + ": " + err.getMessage()) + ")");
            ResultSet r2 = st.executeQuery("select 'ok'");
            check(r2.next() && "ok".equals(r2.getString(1)) && w.isOpen(), "the session works after the cancel");
            c.close();
        }
    }

    static void earlyCloseAutoCommitCancels() throws Exception {
        // #828 (owner rule): an early close never cancels, also in auto-commit
        // mode with one SELECT. It reads the rest of the answer and drops it.
        FakeWire f = new FakeWire().P().T("N");
        for (int i = 0; i < 25; i++) f.D(String.valueOf(i));
        f.C("SELECT").Z();
        int end = f.size();
        f.select("X", "ok").Z();
        WireConnection w = f.wire();
        Counting in = count(w);
        try (CancelServer cs = new CancelServer()) {
            cs.attach(w);
            SmartWireConnection c = conn(w);
            Statement st = c.createStatement();
            st.setFetchSize(10);
            ResultSet rs = st.executeQuery("select n from t816_c");
            for (int i = 0; i < 3; i++) rs.next();
            SQLException err = null;
            try { rs.close(); check(!st.getMoreResults() && st.getUpdateCount() == -1, "no further result after the close"); }
            catch (SQLException e) { err = e; }
            Thread.sleep(200);
            check(cs.seen.get() == 0 && err == null && in.n == end, "#828: an early close in auto-commit mode sends no cancel (seen "
                + cs.seen.get() + "), reads the rest (" + in.n + " of " + end + ") and gives no error ("
                + (err == null ? "none" : err.getMessage()) + ")");
            ResultSet r2 = st.executeQuery("select 'ok'");
            check(r2.next() && "ok".equals(r2.getString(1)) && w.isOpen(), "the session works after the close");
            c.close();
        }
    }

    static void earlyCloseInTransactionDoesNotCancel() throws Exception {
        FakeWire f = new FakeWire().P().C("BEGIN").Z().P().T("N");
        for (int i = 0; i < 25; i++) f.D(String.valueOf(i));
        f.C("SELECT").Z();
        WireConnection w = f.wire();
        try (CancelServer cs = new CancelServer()) {
            cs.attach(w);
            SmartWireConnection c = conn(w);
            c.setAutoCommit(false);
            Statement st = c.createStatement();
            st.setFetchSize(10);
            ResultSet rs = st.executeQuery("select n from t816_c");
            rs.next();
            rs.close();
            Thread.sleep(200);
            check(cs.seen.get() == 0 && w.isOpen() && !w.hasOpenStream(),
                "an early close inside a transaction reads the rest and sends no cancel (seen " + cs.seen.get() + ")");
        }
    }

    /**
     * #828 (owner rule, 2026-12-09): Connection.close() with an open streamed
     * set sends no cancel, in and out of a transaction. It reads the rest of
     * the answer to the 'Z' and closes without an error.
     */
    static void connectionCloseSendsNoCancel(boolean inTx) throws Exception {
        FakeWire f = new FakeWire();
        if (inTx) f.P().C("BEGIN").Z();
        f.P().T("N");
        for (int i = 0; i < 25; i++) f.D(String.valueOf(i));
        f.C("SELECT").Z();
        int end = f.size();
        WireConnection w = f.wire();
        Counting in = count(w);
        try (CancelServer cs = new CancelServer()) {
            cs.attach(w);
            SmartWireConnection c = conn(w);
            if (inTx) c.setAutoCommit(false);
            Statement st = c.createStatement();
            st.setFetchSize(10);
            ResultSet rs = st.executeQuery("select n from t828c_a");
            for (int i = 0; i < 3; i++) rs.next();
            SQLException err = null;
            try { c.close(); } catch (SQLException e) { err = e; }
            Thread.sleep(200);
            check(cs.seen.get() == 0 && err == null && in.n == end && !w.isOpen(),
                "#828: Connection.close with an open stream " + (inTx ? "in a transaction" : "in auto-commit mode")
                + " sends no cancel (seen " + cs.seen.get() + "), reads the rest (" + in.n + " of " + end
                + ") and gives no error (" + (err == null ? "none" : err.getMessage()) + ")");
        }
    }

    /** #828: a WireConnection over a real loopback socket; the test writes the server side. */
    static final class Loop implements AutoCloseable {
        final java.net.ServerSocket srv = new java.net.ServerSocket(0, 1, java.net.InetAddress.getLoopbackAddress());
        final Socket client = new Socket(srv.getInetAddress(), srv.getLocalPort());
        final Socket peer = srv.accept();
        final WireConnection w = new WireConnection();
        Loop() throws Exception {
            set(w, "sock", client);
            set(w, "in", new java.io.BufferedInputStream(client.getInputStream()));
            set(w, "out", new ByteArrayOutputStream());
        }
        void send(byte[] b) throws IOException { peer.getOutputStream().write(b); peer.getOutputStream().flush(); }
        @Override public void close() throws IOException { peer.close(); client.close(); srv.close(); }
    }

    /** Runs a close on a worker thread, so a missing guard fails the check instead of a hang. */
    static Object closeWithin(long ms, java.util.concurrent.Callable<Void> close) throws Exception {
        final Object[] out = {"no result: the close did not end within " + ms + " ms (a hang)"};
        Thread t = new Thread(() -> {
            try { close.call(); out[0] = null; } catch (Throwable e) { out[0] = e; }
        }, "t828-close");
        t.setDaemon(true);
        t.start();
        t.join(ms);
        return out[0];
    }

    static byte[] rows(int from, int to) throws IOException {
        FakeWire f = new FakeWire();
        for (int i = from; i < to; i++) f.D(String.valueOf(i));
        return f.serverBytes();
    }

    /**
     * #828: a close mid-stream when the server sends nothing more (a dead
     * peer). The drain stops at the no-data limit (drainTimeout), the driver
     * closes the socket and the close throws 08006. It never hangs: the close
     * runs on a worker thread with a join timeout. Connection.close and
     * ResultSet.close (the #829 path) are both checked.
     */
    static void connectionCloseDeadServerIsAnError() throws Exception {
        for (String how : new String[]{"Connection.close", "ResultSet.close"}) {
            try (Loop lp = new Loop(); CancelServer cs = new CancelServer()) {
                lp.send(new FakeWire().P().T("N").serverBytes());
                lp.send(rows(0, 25));   // then silence: no 'C', no 'Z'
                cs.attach(lp.w);
                SmartWireConnection c = conn(lp.w);
                c.drainTimeoutMs = 300;
                Statement st = c.createStatement();
                st.setFetchSize(10);
                ResultSet rs = st.executeQuery("select n from t828c_dead");
                rs.next();
                long t0 = System.nanoTime();
                Object r = closeWithin(5000, () -> { if (how.startsWith("Conn")) c.close(); else rs.close(); return null; });
                long ms = (System.nanoTime() - t0) / 1_000_000;
                boolean ok;
                if (how.startsWith("Conn")) {
                    SQLException e = r instanceof SQLException ? (SQLException) r : null;
                    ok = e != null && "08006".equals(e.getSQLState())
                        && e.getMessage().contains("may still run the statement")
                        && e.getMessage().contains("rolls back an open transaction");
                } else {
                    ok = r == null;   // ResultSet.close logs the error; the session is closed
                }
                check(ok && !lp.w.isOpen() && cs.seen.get() == 0,
                    "#828: " + how + " on a silent server ends after " + ms + " ms, closes the socket and sends no cancel ("
                    + (r == null ? "no error" : r instanceof SQLException ? ((SQLException) r).getSQLState() + ": "
                    + ((SQLException) r).getMessage() : String.valueOf(r)) + ", seen " + cs.seen.get() + ")");
            }
        }
    }

    /**
     * #828: a slow but live server. Each gap is shorter than the no-data
     * limit, the total is longer than it: the close reads to the 'Z' with no error.
     */
    static void connectionCloseSlowServerNoError() throws Exception {
        for (String how : new String[]{"Connection.close", "ResultSet.close"}) {
            try (Loop lp = new Loop(); CancelServer cs = new CancelServer()) {
                lp.send(new FakeWire().P().T("N").serverBytes());
                lp.send(rows(0, 20));
                cs.attach(lp.w);
                SmartWireConnection c = conn(lp.w);
                c.drainTimeoutMs = 400;
                Thread feeder = new Thread(() -> {
                    try {
                        for (int k = 0; k < 8; k++) { Thread.sleep(150); lp.send(rows(20 + k * 5, 25 + k * 5)); }
                        Thread.sleep(150);
                        lp.send(new FakeWire().C("SELECT").Z().serverBytes());
                    } catch (Exception ignore) { }
                });
                feeder.setDaemon(true);
                Statement st = c.createStatement();
                st.setFetchSize(10);
                ResultSet rs = st.executeQuery("select n from t828c_slow");
                rs.next();
                feeder.start();
                long t0 = System.nanoTime();
                Object r = closeWithin(10000, () -> { if (how.startsWith("Conn")) c.close(); else rs.close(); return null; });
                long ms = (System.nanoTime() - t0) / 1_000_000;
                boolean inStep = how.startsWith("Conn") ? !lp.w.isOpen() : lp.w.isOpen() && !lp.w.hasOpenStream();
                check(r == null && ms > 400 && inStep && cs.seen.get() == 0,
                    "#828: " + how + " on a slow server (gaps 150 ms, limit 400 ms) reads to the end in " + ms
                    + " ms with no error (" + (r == null ? "none" : String.valueOf(r)) + ", seen " + cs.seen.get() + ")");
            }
        }
    }

    /** #828: drainTimeout (seconds) from the URL and from Properties; the default is 60. */
    static void drainTimeoutProperty() throws Exception {
        java.util.Properties none = new java.util.Properties();
        int def = SmartWireDriver.parse("jdbc:smartwire://h:5480/D", none).drainTimeoutSeconds;
        int url = SmartWireDriver.parse("jdbc:smartwire://h:5480/D?drainTimeout=7", none).drainTimeoutSeconds;
        java.util.Properties p = new java.util.Properties();
        p.setProperty("drainTimeout", "9");
        int prop = SmartWireDriver.parse("jdbc:smartwire://h:5480/D", p).drainTimeoutSeconds;
        boolean refused = false;
        try { SmartWireDriver.parse("jdbc:smartwire://h:5480/D?drainTimeout=0", none); }
        catch (SQLException | IllegalArgumentException e) { refused = true; }
        check(def == 60 && url == 7 && prop == 9 && refused,
            "#828: drainTimeout default " + def + ", URL " + url + ", Properties " + prop + ", 0 refused " + refused);
    }

    static void set(Object o, String f, Object v) throws Exception {
        Field fl = WireConnection.class.getDeclaredField(f); fl.setAccessible(true); fl.set(o, v);
    }

    @SuppressWarnings("unused")
    private static byte[] utf8(String s) { return s.getBytes(StandardCharsets.UTF_8); }
}
