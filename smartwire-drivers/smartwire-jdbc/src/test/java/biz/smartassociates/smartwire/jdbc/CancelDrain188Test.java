package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.io.DataInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.sql.*;
import java.util.*;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Offline checks for #188 (rule F2 and its addenda): on cancel() or a query
 * timeout the driver sends the 16-byte CancelRequest on a new socket, reads
 * that socket to EOF within one 5 s deadline, drains the session to 'Z'
 * within one drain deadline, and closes the session only when that fails.
 * A cancel never reaches the next statement, and a cancel that hits BEGIN or
 * COMMIT leaves no transaction open. The live proof is CancelDrainE2E.
 */
public class CancelDrain188Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        midQueryCancelFromAnotherThread();
        timeoutWithTheBlockAbortedText();
        lateCancelFromAnotherThread();
        lateTimerCancel();
        tricklingServerHitsTheDrainDeadline();
        watchdogAfterTheEndKeepsTheSocket();
        cancelHitsBegin();
        cancelHitsCommit();
        cancelSocketNeverCloses();
        commitHitsTheDrainDeadline();
        System.out.println("CancelDrain188Test: " + checks + " checks passed");
        System.exit(0);
    }

    /** cancel() from another thread: no connection lock, the right key, a drain, a usable session. */
    static void midQueryCancelFromAnotherThread() throws Exception {
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            f.answerDelayMs = 700;   // the server answers 0.7 s after the cancel
            AtomicBoolean cancelReturned = new AtomicBoolean();
            AtomicBoolean queryEnded = new AtomicBoolean();
            Thread t = new Thread(() -> {
                try { Thread.sleep(300); s.cancel(); cancelReturned.set(!queryEnded.get()); }
                catch (Exception e) { System.out.println("cancel thread: " + e); }
            });
            t.start();
            try { s.execute("SLOW"); fail("SLOW returned"); }
            catch (SQLException e) {
                queryEnded.set(true);
                expect("mid-query cancel: SQLState 57014", "57014".equals(e.getSQLState()), e.getSQLState() + " " + e.getMessage());
                expect("mid-query cancel: the server text", e.getMessage().contains("Query was cancelled"), e.getMessage());
                expect("mid-query cancel: not a timeout", !(e instanceof SQLTimeoutException), e.toString());
            }
            t.join();
            expect("cancel() returned while the query still ran (no connection lock)", cancelReturned.get(), "");
            expect("one CancelRequest", f.cancels.size() == 1, String.valueOf(f.cancels.size()));
            java.nio.ByteBuffer b = java.nio.ByteBuffer.wrap(f.cancels.get(0));
            expect("CancelRequest = 16, 80877102, pid, key", f.cancels.get(0).length == 16 && b.getInt() == 16
                && b.getInt() == 80877102 && b.getInt() == Fake.PID && b.getInt() == Fake.KEY, Arrays.toString(f.cancels.get(0)));
            expect("mid-query cancel: the session stays open", !c.isClosed() && !f.clientClosed, "");
            expect("mid-query cancel: the next SELECT returns its own answer", one(s, "SELECT 42") == 42, "");
        }
    }

    /** A cancel inside NZPLSQL gives "Current transaction block is aborted": still a timeout. */
    static void timeoutWithTheBlockAbortedText() throws Exception {
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            f.blockText = true;
            s.setQueryTimeout(1);
            try { s.execute("SLOW"); fail("SLOW returned"); }
            catch (SQLTimeoutException e) {
                expect("block-aborted text: SQLTimeoutException 57014", "57014".equals(e.getSQLState()), e.getMessage());
                expect("block-aborted text: the server text", e.getMessage().contains("Current transaction block is aborted"), e.getMessage());
            }
            s.setQueryTimeout(0);
            expect("block-aborted text: the next SELECT returns its own answer", one(s, "SELECT 43") == 43, "");
            expect("block-aborted text: no client close", !f.clientClosed, "");
        }
    }

    /**
     * F2 addendum 3, two threads: cancel() fires just as the query ends by
     * itself. The server applies the cancel 0.8 s late. The next statement
     * must return its own answer: the end of the call waits for the cancel
     * socket to close.
     */
    static void lateCancelFromAnotherThread() throws Exception {
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            f.applyDelayMs = 800;
            Thread t = new Thread(() -> {
                try { f.quickEndStarted.await(5, TimeUnit.SECONDS); s.cancel(); }
                catch (Exception e) { System.out.println("cancel thread: " + e); }
            });
            t.start();
            s.execute("QUICKEND");   // ends by itself as soon as the cancel socket is accepted
            t.join();
            long workSent = System.nanoTime();
            try {
                s.execute("WORK");
                expect("late cancel(): the next statement returns its own answer", true, "");
            } catch (SQLException e) { fail("late cancel(): the cancel reached the next statement: " + e); }
            expect("late cancel(): the next statement went out after the cancel socket closed",
                f.cancelClosedAt > 0 && f.cancelClosedAt <= workSent, f.cancelClosedAt + " vs " + workSent);
            expect("late cancel(): the server applied the cancel to no statement", !f.workCancelled, "");
        }
    }

    /** The same race with the query-timeout timer. */
    static void lateTimerCancel() throws Exception {
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            f.applyDelayMs = 800;
            s.setQueryTimeout(1);
            s.execute("QUICKEND");   // the timer fires at 1 s; the query ends when its cancel arrives
            s.setQueryTimeout(0);
            try {
                s.execute("WORK");
                expect("late timer: the next statement returns its own answer", true, "");
            } catch (SQLException e) { fail("late timer: the cancel reached the next statement: " + e); }
            expect("late timer: one CancelRequest", f.cancels.size() == 1, String.valueOf(f.cancels.size()));
            expect("late timer: the server applied the cancel to no statement", !f.workCancelled, "");
        }
    }

    /** A server that ignores the cancel and trickles NOTICEs: one absolute deadline, then close. */
    static void tricklingServerHitsTheDrainDeadline() throws Exception {
        long old = SmartWireConnection.drainDeadlineMs;
        SmartWireConnection.drainDeadlineMs = 2000;
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            c.setAutoCommit(false);
            s.setQueryTimeout(1);
            long t0 = System.nanoTime();
            try { s.execute("TRICKLE"); fail("TRICKLE returned"); }
            catch (SQLException e) {
                double sec = (System.nanoTime() - t0) / 1e9;
                expect("trickle: 08006", "08006".equals(e.getSQLState()), e.getSQLState() + " " + e.getMessage());
                expect("trickle: the message names the drain deadline", e.getMessage().contains("did not end within 2.0 s after the cancel"), e.getMessage());
                expect("trickle: one deadline, not reset by each NOTICE (about 3 s)", sec > 2.7 && sec < 4.5, String.valueOf(sec));
            }
            expect("trickle: the connection is closed", c.isClosed(), "");
            expect("trickle: no transaction is open", !c.inTransaction(), "");
            expect("trickle: the server saw the client close", f.waitClientClosed(), "");
        } finally {
            SmartWireConnection.drainDeadlineMs = old;
        }
    }

    /**
     * S2 (review of #278, #249): a text COMMIT that the server does not end
     * after the cancel: the drain deadline closes the connection, and the
     * outcome of the COMMIT is unknown (08007), never only "closed" (08006).
     */
    static void commitHitsTheDrainDeadline() throws Exception {
        long old = SmartWireConnection.drainDeadlineMs;
        SmartWireConnection.drainDeadlineMs = 2000;
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            c.setAutoCommit(false);
            s.execute("INSERT 1");
            f.trickle.add("COMMIT");
            s.setQueryTimeout(1);
            try { s.execute("COMMIT"); fail("COMMIT returned"); }
            catch (SQLException e) {
                expect("drain deadline in COMMIT: 08007", "08007".equals(e.getSQLState()), e.getSQLState() + " " + e.getMessage());
                expect("drain deadline in COMMIT: the outcome is not known", e.getMessage().contains("whether the COMMIT took effect is not known"), e.getMessage());
            }
            expect("drain deadline in COMMIT: the connection is closed", c.isClosed(), "");
        } finally {
            SmartWireConnection.drainDeadlineMs = old;
        }
    }

    /** A drain deadline that comes after the 'Z' must not close the healthy socket. */
    static void watchdogAfterTheEndKeepsTheSocket() throws Exception {
        long old = SmartWireConnection.drainDeadlineMs;
        SmartWireConnection.drainDeadlineMs = 400;
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            Thread t = new Thread(() -> {
                try { f.quickEndStarted.await(5, TimeUnit.SECONDS); s.cancel(); }
                catch (Exception e) { System.out.println("cancel thread: " + e); }
            });
            t.start();
            s.execute("QUICKEND");
            t.join();
            Thread.sleep(800);   // past the 0.4 s deadline
            expect("watchdog after 'Z': the session is open", !c.isClosed() && !f.clientClosed, "");
            expect("watchdog after 'Z': the next SELECT works", one(s, "SELECT 44") == 44, "");
        } finally {
            SmartWireConnection.drainDeadlineMs = old;
        }
    }

    /** Manual commit: the cancel hits the driver's BEGIN; the driver rolls back. */
    static void cancelHitsBegin() throws Exception {
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            c.setAutoCommit(false);
            f.slow.add("BEGIN");
            s.setQueryTimeout(1);
            try { s.executeQuery("SELECT 1"); fail("SELECT returned"); }
            catch (SQLTimeoutException e) {
                expect("cancel in BEGIN: a timeout", "57014".equals(e.getSQLState()), e.getMessage());
                expect("cancel in BEGIN: the message says ROLLBACK", e.getMessage().contains("cancel hit BEGIN") && e.getMessage().contains("ROLLBACK"), e.getMessage());
            }
            expect("cancel in BEGIN: BEGIN, then ROLLBACK; the statement was not sent",
                f.queries.equals(List.of("BEGIN", "ROLLBACK")), f.queries.toString());
            expect("cancel in BEGIN: no transaction is open", !c.inTransaction(), "");
            f.slow.clear();
            s.setQueryTimeout(0);
            expect("cancel in BEGIN: the next statement opens a new transaction and runs", one(s, "SELECT 45") == 45
                && f.queries.subList(2, 4).equals(List.of("BEGIN", "SELECT 45")), f.queries.toString());
            c.rollback();
        }
    }

    /** Auto-commit, SQL text COMMIT: the outcome is not known; the driver rolls back. */
    static void cancelHitsCommit() throws Exception {
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            s.execute("BEGIN");
            expect("COMMIT case: the SQL BEGIN opened a transaction", c.inTransaction(), "");
            f.slow.add("COMMIT");
            Thread t = new Thread(() -> {
                try { Thread.sleep(300); s.cancel(); } catch (Exception e) { System.out.println("cancel thread: " + e); }
            });
            t.start();
            try { s.execute("COMMIT"); fail("COMMIT returned"); }
            catch (SQLException e) {
                expect("cancel in COMMIT: the outcome is not known", e.getMessage().contains("whether the COMMIT took effect is not known"), e.getMessage());
            }
            t.join();
            expect("cancel in COMMIT: ROLLBACK sent", f.queries.get(f.queries.size() - 1).equals("ROLLBACK"), f.queries.toString());
            expect("cancel in COMMIT: no transaction is open", !c.inTransaction(), "");
            expect("cancel in COMMIT: the next SELECT works", one(s, "SELECT 46") == 46, "");
        }
    }

    /** A cancel socket that the server never closes: one deadline, then the call ends. */
    static void cancelSocketNeverCloses() throws Exception {
        int old = WireConnection.cancelDeadlineMs;
        WireConnection.cancelDeadlineMs = 1000;
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            f.holdCancelSocketMs = 4000;
            List<String> cancelErr = Collections.synchronizedList(new ArrayList<>());
            Thread t = new Thread(() -> {
                try { Thread.sleep(300); s.cancel(); } catch (SQLException e) { cancelErr.add(e.getMessage()); }
                catch (InterruptedException e) { /* end */ }
            });
            t.start();
            long t0 = System.nanoTime();
            try { s.execute("SLOW"); fail("SLOW returned"); } catch (SQLException e) { /* cancelled */ }
            double sec = (System.nanoTime() - t0) / 1e9;
            t.join();
            expect("held cancel socket: cancel() fails after the one deadline", cancelErr.size() == 1
                && cancelErr.get(0).contains("did not close the cancel socket within 1000 ms"), cancelErr.toString());
            expect("held cancel socket: the call ends within about the deadline", sec < 2.5, String.valueOf(sec));
            expect("held cancel socket: the next SELECT works", one(s, "SELECT 47") == 47, "");
        } finally {
            WireConnection.cancelDeadlineMs = old;
        }
    }

    static int one(Statement s, String sql) throws SQLException {
        try (ResultSet r = s.executeQuery(sql)) { r.next(); return r.getInt(1); }
    }

    static void expect(String what, boolean ok, String detail) {
        if (!ok) fail(what + ": " + detail);
        checks++;
        System.out.println("[ok] " + what);
    }
    static void fail(String what) { System.out.println("[FAIL] " + what); System.exit(1); }

    // ---- a fake NPS with a cancel that it applies like the server ----------

    static final class Fake implements AutoCloseable {
        static final int PID = 4343, KEY = 0x1D2C3B4A;
        final ServerSocket srv = new ServerSocket(0, 50, java.net.InetAddress.getLoopbackAddress());
        final List<String> queries = Collections.synchronizedList(new ArrayList<>());
        final List<byte[]> cancels = Collections.synchronizedList(new ArrayList<>());
        final Set<String> slow = Collections.synchronizedSet(new HashSet<>());
        /** S2: these texts trickle NOTICEs and never end, as TRICKLE does. */
        final Set<String> trickle = Collections.synchronizedSet(new HashSet<>());
        final CountDownLatch quickEndStarted = new CountDownLatch(1);
        final CountDownLatch cancelAccepted = new CountDownLatch(1);
        /** TRICKLEEND sends notices until this opens, then ends normally. */
        final CountDownLatch trickleEnd = new CountDownLatch(1);
        final Object lock = new Object();
        volatile boolean running, cancelFlag, blockText, workCancelled, clientClosed, closedWhileRunning;
        /** Review #208: the server ignores this many cancel requests (a lost cancel). */
        volatile int ignoreCancels;
        volatile long applyDelayMs, answerDelayMs, holdCancelSocketMs, cancelClosedAt;
        volatile Socket session;

        Fake() throws IOException {
            Thread t = new Thread(() -> {
                try {
                    while (true) {
                        Socket s = srv.accept();
                        if (session == null) { session = s; daemon(() -> serve(s)); }
                        else daemon(() -> cancel(s));
                    }
                } catch (IOException closed) { /* done */ }
            });
            t.setDaemon(true);
            t.start();
        }

        static void daemon(Runnable r) { Thread t = new Thread(r); t.setDaemon(true); t.start(); }

        SmartWireConnection connect() throws SQLException {
            SmartWireConnection c = new SmartWireConnection(SmartWireDriver.parse("jdbc:smartwire://127.0.0.1:" + srv.getLocalPort() + "/SALES?user=u", new Properties()));
            queries.clear();   // the session setup queries
            return c;
        }

        /** Like NPS: the cancel acts on the query that runs when it is applied, and does nothing when idle. */
        void cancel(Socket s) {
            try (Socket c = s) {
                c.setSoTimeout(2000);
                byte[] b = new DataInputStream(c.getInputStream()).readNBytes(16);
                cancels.add(b);
                cancelAccepted.countDown();
                if (applyDelayMs > 0) Thread.sleep(applyDelayMs);
                synchronized (lock) {
                    if (ignoreCancels > 0) ignoreCancels--;
                    else if (running) { cancelFlag = true; lock.notifyAll(); }
                }
                if (holdCancelSocketMs > 0) Thread.sleep(holdCancelSocketMs);
                cancelClosedAt = System.nanoTime();   // before the close: the client sees EOF after it
            } catch (Exception e) { cancels.add(new byte[0]); }
        }

        /** Wait up to ms for an applied cancel; true when one came. */
        boolean awaitCancel(long ms) throws InterruptedException {
            long until = System.currentTimeMillis() + ms;
            synchronized (lock) {
                while (!cancelFlag) {
                    long left = until - System.currentTimeMillis();
                    if (left <= 0) return false;
                    lock.wait(left);
                }
                cancelFlag = false;
                return true;
            }
        }

        static void msg(OutputStream o, char type, String body) throws IOException {
            byte[] b = body.getBytes(StandardCharsets.UTF_8);
            o.write(type); o.write(new byte[4]);
            o.write(new byte[]{(byte) (b.length >>> 24), (byte) (b.length >>> 16), (byte) (b.length >>> 8), (byte) b.length});
            o.write(b);
        }

        void cancelled(OutputStream out) throws Exception {
            if (answerDelayMs > 0) Thread.sleep(answerDelayMs);
            if (blockText) {
                msg(out, 'N', "NOTICE:  Error occurred while executing PL/pgSQL function SWJ_LOOP");
                msg(out, 'E', "ERROR:  Current transaction block is aborted. Must issue ROLLBACK to continue.");
            } else msg(out, 'E', "ERROR:  Query was cancelled.");
        }

        void serve(Socket s) {
            try {
                DataInputStream in = new DataInputStream(s.getInputStream());
                OutputStream out = s.getOutputStream();
                while (true) {   // handshake: 'N' to every frame until CLIENT_DONE
                    int len = in.readInt();
                    byte[] body = in.readNBytes(len - 4);
                    int op = ((body[0] & 0xFF) << 8) | (body[1] & 0xFF);
                    if (op == 1000) break;
                    out.write('N'); out.flush();
                }
                out.write('R'); out.write(new byte[4]);
                out.write('K'); out.write(new byte[8]);
                out.write(new byte[]{0, 0, (byte) (PID >>> 8), (byte) PID,
                    (byte) (KEY >>> 24), (byte) (KEY >>> 16), (byte) (KEY >>> 8), (byte) KEY});
                out.write('Z'); out.write(new byte[8]);
                out.flush();
                while (true) {
                    int p = in.read();
                    if (p < 0) { clientClosed = true; return; }
                    in.readNBytes(4);
                    java.io.ByteArrayOutputStream q = new java.io.ByteArrayOutputStream();
                    int ch;
                    while ((ch = in.read()) > 0) q.write(ch);
                    String sql = q.toString(StandardCharsets.UTF_8);
                    queries.add(sql);
                    synchronized (lock) { running = true; }
                    try {
                        if (sql.equals("SLOW") || slow.contains(sql)) {
                            if (awaitCancel(20_000)) cancelled(out);
                            else msg(out, 'C', sql);
                        } else if (sql.equals("QUICKEND")) {
                            quickEndStarted.countDown();
                            cancelAccepted.await(10, TimeUnit.SECONDS);   // ends by itself as the cancel arrives
                            msg(out, 'C', "SET VARIABLE");
                        } else if (sql.equals("WORK")) {
                            if (awaitCancel(1500)) { workCancelled = true; cancelled(out); }
                            else msg(out, 'C', "SET VARIABLE");
                        } else if (sql.startsWith("WAIT")) {   // ends by itself after n ms unless cancelled
                            if (awaitCancel(Long.parseLong(sql.substring(4)))) cancelled(out);
                            else msg(out, 'C', "SET VARIABLE");
                        } else if (sql.equals("TRICKLEEND")) {
                            for (int i = 0; !trickleEnd.await(100, TimeUnit.MILLISECONDS); i++) {
                                msg(out, 'N', "NOTICE:  still running " + i); out.flush();
                            }
                            msg(out, 'C', "SET VARIABLE");
                        } else if (sql.equals("TRICKLE") || trickle.contains(sql)) {
                            for (int i = 0; ; i++) { msg(out, 'N', "NOTICE:  still running " + i); out.flush(); Thread.sleep(300); }
                        } else if (sql.startsWith("SELECT ")) {
                            String v = sql.substring(7);
                            out.write('T'); out.write(new byte[4]);
                            byte[] t = {0, 1, 'x', 0, 0, 0, 0, 23, 0, 4, 0, 0, 0, 0, 0};
                            out.write(new byte[]{0, 0, 0, (byte) t.length}); out.write(t);
                            byte[] vb = v.getBytes(StandardCharsets.UTF_8);
                            out.write('D'); out.write(new byte[4]);
                            out.write(new byte[]{0, 0, 0, (byte) (vb.length + 5), (byte) 0x80, 0, 0, 0, (byte) (vb.length + 4)});
                            out.write(vb);
                            msg(out, 'C', "SELECT");
                        } else {
                            msg(out, 'C', sql);   // BEGIN, COMMIT, ROLLBACK, ...
                        }
                    } catch (IOException e) {
                        closedWhileRunning = true;   // the client closed the socket under a running query
                        throw e;
                    } finally {
                        synchronized (lock) { running = false; }
                    }
                    out.write('Z'); out.write(new byte[8]);
                    out.flush();
                }
            } catch (Exception e) { clientClosed = true; }
        }

        boolean waitClientClosed() throws InterruptedException {
            for (int i = 0; i < 50 && !clientClosed; i++) Thread.sleep(50);
            return clientClosed;
        }

        @Override public void close() throws IOException { srv.close(); if (session != null) session.close(); }
    }
}
