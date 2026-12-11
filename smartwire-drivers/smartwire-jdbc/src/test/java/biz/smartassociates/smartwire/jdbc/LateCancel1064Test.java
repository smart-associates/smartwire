package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.io.ByteArrayOutputStream;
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

/**
 * Offline checks for #1064 (session-settings 9.10.1): no cancel request goes
 * out for an answer that is already complete in the client's buffers, and
 * the late answer of a cancel that crossed the 'Z' ('E' and 'Z' after the
 * answer) is never read as the answer of the next statement.
 *
 * The fake server acts as NPS 11.2 does (#1025): a cancel that is applied
 * while the session is idle in a transaction aborts the transaction, and the
 * server sends an extra 'E' ("Query was cancelled.") and 'Z'. Outside a
 * transaction an idle cancel does nothing.
 */
public class LateCancel1064Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        try {
            cancelAfterTheCompleteAnswerIsHeld();
            timeoutAfterTheCompleteAnswerIsHeld();
            probeMissSendsTheHeldCancel();
            readBoundSendsTheHeldCancel();
            pausedSetVoidsTheHeldCancel();
            pausedSetCapSendsAndTheLateErrorIsRead();
            lateErrorWithinTheWait();
            lateErrorFoundByTheNextStatement();
            lateErrorFoundByCommit();
            lateErrorAfterTheNextStatementWentOut();
            cancelBetweenBeginAndTheStatement();
            cancelWithNoQueryStopsTheRun();
            closeSendsTheHeldCancelFirst();
        } finally {
            WireConnection.afterSendForTests = null;
        }
        System.out.println("LateCancel1064Test: " + checks + " checks passed");
        System.exit(0);
    }

    /** cancel() when the whole answer is here but not parsed: no cancel request, the transaction lives. */
    static void cancelAfterTheCompleteAnswerIsHeld() throws Exception {
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            c.setAutoCommit(false);
            s.execute("INSERT 1");
            cancelOnceWritten(f, s, "ROWS 20");
            int n = 0;
            try (ResultSet r = s.executeQuery("ROWS 20")) { while (r.next()) n++; }
            WireConnection.afterSendForTests = null;
            expect("complete answer: all rows came", n == 20, String.valueOf(n));
            Thread.sleep(300);
            expect("complete answer: no cancel request went out", f.cancels.isEmpty(), String.valueOf(f.cancels.size()));
            expect("complete answer: the server did not abort the transaction", !f.aborted, "");
            s.execute("INSERT 2");
            c.commit();
            expect("complete answer: the COMMIT reached the server", f.queries.contains("COMMIT") && f.commits == 1, f.queries.toString());
        }
    }

    /** The same with the query timeout: the timer fires while the complete answer waits in the buffer. */
    static void timeoutAfterTheCompleteAnswerIsHeld() throws Exception {
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            c.setAutoCommit(false);
            s.execute("INSERT 1");
            s.setQueryTimeout(1);
            // The reader stays 1.4 s in the hook: the timer (1 s) fires with the answer complete and unread.
            WireConnection.afterSendForTests = sql -> {
                if (!sql.equals("ROWS 20")) return;
                await(f.written);
                sleep(1400);
            };
            int n = 0;
            try (ResultSet r = s.executeQuery("ROWS 20")) { while (r.next()) n++; }
            WireConnection.afterSendForTests = null;
            s.setQueryTimeout(0);
            expect("timer on a complete answer: all rows came, no timeout error", n == 20, String.valueOf(n));
            Thread.sleep(300);
            expect("timer on a complete answer: no cancel request went out", f.cancels.isEmpty(), String.valueOf(f.cancels.size()));
            expect("timer on a complete answer: the transaction is usable", one(s, "SELECT 5") == 5 && !f.aborted, "");
            c.rollback();
        }
    }

    /** The answer stops before its 'Z': the probe finds no byte, and the held cancel goes out. */
    static void probeMissSendsTheHeldCancel() throws Exception {
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            cancelOnceWritten(f, s, "PART 5");
            try { s.execute("PART 5"); fail("PART returned"); }
            catch (SQLException e) {
                expect("probe miss: 57014", "57014".equals(e.getSQLState()), e.getSQLState() + " " + e.getMessage());
            }
            WireConnection.afterSendForTests = null;
            expect("probe miss: one cancel request", f.cancels.size() == 1, String.valueOf(f.cancels.size()));
            expect("probe miss: the server applied it to the running query", f.cancelledRunning == 1, String.valueOf(f.cancelledRunning));
            expect("probe miss: the next SELECT returns its own answer", one(s, "SELECT 6") == 6 && !c.isClosed(), "");
        }
    }

    /**
     * A server that keeps sending with no 'Z': the read bounds send the held
     * cancel, first the byte bound, then the read-time bound. The probe time
     * is long here, so a pause of the flood cannot send the cancel.
     */
    static void readBoundSendsTheHeldCancel() throws Exception {
        long oldBytes = WireConnection.lateCancelMaxBytes, oldRead = WireConnection.lateCancelMaxReadMs;
        long oldProbe = WireConnection.lateCancelProbeMs;
        try {
            for (String bound : new String[]{"bytes", "read time"}) {
                WireConnection.lateCancelProbeMs = 15_000;
                WireConnection.lateCancelMaxBytes = bound.equals("bytes") ? 64 * 1024 : Long.MAX_VALUE / 4;
                WireConnection.lateCancelMaxReadMs = bound.equals("bytes") ? 600_000 : 300;
                try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
                    cancelOnceWritten(f, s, "FLOOD");
                    long t0 = System.nanoTime();
                    try { s.execute("FLOOD"); fail("FLOOD returned"); }
                    catch (SQLException e) {
                        expect("read bound (" + bound + "): 57014", "57014".equals(e.getSQLState()), e.getSQLState() + " " + e.getMessage());
                    }
                    WireConnection.afterSendForTests = null;
                    double sec = (System.nanoTime() - t0) / 1e9;
                    expect("read bound (" + bound + "): one cancel request, before the probe time", f.cancels.size() == 1 && sec < 10,
                        f.cancels.size() + " after " + sec + " s");
                    WireConnection.lateCancelProbeMs = oldProbe;
                    expect("read bound (" + bound + "): the next SELECT returns its own answer", one(s, "SELECT 8") == 8, "");
                }
            }
        } finally {
            WireConnection.afterSendForTests = null;
            WireConnection.lateCancelMaxBytes = oldBytes;
            WireConnection.lateCancelMaxReadMs = oldRead;
            WireConnection.lateCancelProbeMs = oldProbe;
        }
    }

    /** Statement.cancel() between two batches, the rest of the set is here: the 'Z' voids the cancel. */
    static void pausedSetVoidsTheHeldCancel() throws Exception {
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            c.setAutoCommit(false);
            s.setFetchSize(10);
            int n = 0;
            try (ResultSet r = s.executeQuery("ROWS 500")) {
                r.next(); n++;
                await(f.written);
                Thread.sleep(200);
                s.cancel();          // the consumer is paused; the whole set is in the buffers
                Thread.sleep(200);
                while (r.next()) n++;
            }
            expect("paused set: all rows came", n == 500, String.valueOf(n));
            Thread.sleep(300);
            expect("paused set: no cancel request went out", f.cancels.isEmpty(), String.valueOf(f.cancels.size()));
            expect("paused set: the transaction is usable", one(s, "SELECT 9") == 9 && !f.aborted, "");
            c.rollback();
        }
    }

    /**
     * The consumer stays paused: the wall-clock bound sends the held cancel.
     * It crosses the complete answer, and the server aborts the transaction.
     * The reader finds the late 'E' after the 'Z' of the set: 57014, a failed
     * transaction, an open connection, and no statement reads a wrong answer.
     */
    static void pausedSetCapSendsAndTheLateErrorIsRead() throws Exception {
        long oldCap = WireConnection.lateCancelCapMs;
        WireConnection.lateCancelCapMs = 400;
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            c.setAutoCommit(false);
            s.setFetchSize(10);
            int n = 0;
            SQLException got = null;
            try (ResultSet r = s.executeQuery("ROWS 500")) {
                r.next(); n++;
                await(f.written);
                s.cancel();
                long t0 = System.nanoTime();
                expect("paused set, bound: cancel() returns at once", true, "");
                for (int i = 0; i < 40 && f.cancels.isEmpty(); i++) Thread.sleep(50);
                double sec = (System.nanoTime() - t0) / 1e9;
                expect("paused set, bound: the cancel went out at the wall-clock bound with nobody reading",
                    f.cancels.size() == 1 && sec > 0.3 && sec < 1.8, f.cancels.size() + " after " + sec + " s");
                Thread.sleep(200);   // the late 'E' is on the socket now
                try { while (r.next()) n++; } catch (SQLException e) { got = e; }
            }
            expect("paused set, bound: the late error ends the read with 57014", got != null && "57014".equals(got.getSQLState()),
                String.valueOf(got));
            expect("paused set, bound: the connection is open", !c.isClosed() && !f.clientClosed, "");
            try { s.execute("INSERT 3"); fail("INSERT ran in the aborted transaction"); }
            catch (SQLException e) { expect("paused set, bound: the transaction is failed (25P02)", "25P02".equals(e.getSQLState()), e.toString()); }
            expect("paused set, bound: the INSERT was not sent", !f.queries.contains("INSERT 3"), f.queries.toString());
            try { c.commit(); fail("commit() returned"); }
            catch (SQLException e) { expect("paused set, bound: commit() gives 40000", "40000".equals(e.getSQLState()), e.toString()); }
            expect("paused set, bound: nothing was committed", f.commits == 0, "");
            expect("paused set, bound: the next SELECT returns its own answer", one(s, "SELECT 11") == 11, "");
        } finally {
            WireConnection.lateCancelCapMs = oldCap;
        }
    }

    /** A cancel crosses the 'Z' (the query ends as the cancel arrives): the late 'E' comes within the wait. */
    static void lateErrorWithinTheWait() throws Exception {
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            c.setAutoCommit(false);
            s.execute("INSERT 1");
            f.lateErrorDelayMs = 150; f.applyDelayMs = 80;
            s.setQueryTimeout(1);
            try { s.execute("QUICKEND"); fail("QUICKEND returned as a success in an aborted transaction"); }
            catch (SQLTimeoutException e) {
                expect("late 'E' within the wait: the timeout error, 57014", "57014".equals(e.getSQLState()), e.toString());
            }
            s.setQueryTimeout(0);
            expect("late 'E' within the wait: the connection is open", !c.isClosed() && !f.clientClosed, "");
            try { one(s, "SELECT 1"); fail("SELECT ran in the aborted transaction"); }
            catch (SQLException e) { expect("late 'E' within the wait: 25P02 until the rollback", "25P02".equals(e.getSQLState()), e.toString()); }
            c.rollback();
            expect("late 'E' within the wait: after the rollback each statement reads its own answer",
                one(s, "SELECT 12") == 12 && one(s, "SELECT 13") == 13, "");
            c.rollback();
        }
    }

    /** The late 'E' comes after the wait: the next statement reads it first and is not sent. */
    static void lateErrorFoundByTheNextStatement() throws Exception {
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            c.setAutoCommit(false);
            s.execute("INSERT 1");
            f.lateErrorDelayMs = 900; f.applyDelayMs = 80;   // past the 0.5 s wait
            Thread t = new Thread(() -> {
                try { f.quickEndStarted.await(5, TimeUnit.SECONDS); s.cancel(); }
                catch (Exception e) { System.out.println("cancel thread: " + e); }
            });
            t.start();
            s.execute("QUICKEND");   // returns: no late 'E' came within the wait
            t.join();
            Thread.sleep(700);
            try { one(s, "SELECT 14"); fail("the SELECT read the late 'E' as a success, or ran in the aborted transaction"); }
            catch (SQLException e) {
                expect("late 'E' before the next statement: 57014 with the server text",
                    "57014".equals(e.getSQLState()) && e.getMessage().contains("Query was cancelled"), e.toString());
            }
            expect("late 'E' before the next statement: the statement was not sent", !f.queries.contains("SELECT 14"), f.queries.toString());
            expect("late 'E' before the next statement: the connection is open", !c.isClosed() && !f.clientClosed, "");
            try { c.commit(); fail("commit() returned"); }
            catch (SQLException e) { expect("late 'E' before the next statement: commit() gives 40000", "40000".equals(e.getSQLState()), e.toString()); }
            expect("late 'E' before the next statement: nothing was committed", f.commits == 0, "");
            expect("late 'E' before the next statement: later statements read their own answers",
                one(s, "SELECT 15") == 15 && one(s, "SELECT 16") == 16, "");
            c.rollback();
        }
    }

    /** commit() finds the late 'E' first: 40000, never "committed". */
    static void lateErrorFoundByCommit() throws Exception {
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            c.setAutoCommit(false);
            s.execute("INSERT 1");
            f.lateErrorDelayMs = 900; f.applyDelayMs = 80;
            Thread t = new Thread(() -> {
                try { f.quickEndStarted.await(5, TimeUnit.SECONDS); s.cancel(); }
                catch (Exception e) { System.out.println("cancel thread: " + e); }
            });
            t.start();
            s.execute("QUICKEND");
            t.join();
            Thread.sleep(700);
            try { c.commit(); fail("commit() returned after the server aborted the transaction"); }
            catch (SQLException e) { expect("late 'E' before COMMIT: 40000", "40000".equals(e.getSQLState()), e.toString()); }
            expect("late 'E' before COMMIT: nothing was committed", f.commits == 0, "");
            expect("late 'E' before COMMIT: the connection is open and in step", !c.isClosed() && one(s, "SELECT 17") == 17, "");
            c.rollback();
        }
    }

    /**
     * The late 'E' is still on the way when the next statement goes out: it
     * comes as the first message of that answer, and the answer of the
     * statement follows. The driver reads both, so no later statement reads
     * the answer of the statement before it.
     */
    static void lateErrorAfterTheNextStatementWentOut() throws Exception {
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            c.setAutoCommit(false);
            s.execute("INSERT 1");
            f.lateWithNextAnswer = true; f.applyDelayMs = 80;
            Thread t = new Thread(() -> {
                try { f.quickEndStarted.await(5, TimeUnit.SECONDS); s.cancel(); }
                catch (Exception e) { System.out.println("cancel thread: " + e); }
            });
            t.start();
            s.execute("QUICKEND");
            t.join();
            try { s.execute("INSERT 2"); fail("the INSERT returned as a success in the aborted transaction"); }
            catch (SQLException e) {
                expect("late 'E' with the next answer: 57014 with the server text",
                    "57014".equals(e.getSQLState()) && e.getMessage().contains("Query was cancelled"), e.toString());
            }
            expect("late 'E' with the next answer: the connection is open", !c.isClosed() && !f.clientClosed, "");
            try { c.commit(); fail("commit() returned"); }
            catch (SQLException e) { expect("late 'E' with the next answer: commit() gives 40000", "40000".equals(e.getSQLState()), e.toString()); }
            expect("late 'E' with the next answer: nothing was committed", f.commits == 0, "");
            expect("late 'E' with the next answer: later statements read their own answers",
                one(s, "SELECT 22") == 22 && one(s, "SELECT 23") == 23, "");
            c.rollback();
        }
    }

    /** cancel() between the driver's BEGIN and the statement: the session is idle, so no cancel request. */
    static void cancelBetweenBeginAndTheStatement() throws Exception {
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            c.setAutoCommit(false);
            WireConnection.afterSendForTests = sql -> {
                if (!sql.equals("BEGIN")) return;
                await(f.written);
                sleep(100);
                try { s.cancel(); } catch (SQLException e) { System.out.println("cancel: " + e); }
            };
            try { s.execute("SLOW"); fail("SLOW returned"); }
            catch (SQLException e) {
                expect("cancel after BEGIN: 57014", "57014".equals(e.getSQLState()), e.toString());
            }
            WireConnection.afterSendForTests = null;
            expect("cancel after BEGIN: no cancel request reached the idle session", f.idleCancelsInTx == 0, String.valueOf(f.idleCancelsInTx));
            // Two correct outcomes: the driver did not send the statement (and
            // rolled back its BEGIN), or the statement went out first and the
            // cancel stopped it (the transaction is then failed). A rollback fits both.
            c.rollback();
            expect("cancel after BEGIN: the connection is open and in step", !c.isClosed() && one(s, "SELECT 18") == 18, "");
            c.rollback();
        }
    }

    /**
     * The timeout of a run fires while no query of the run waits for its 'Z'
     * (the session is idle): no cancel request goes out, and the run sends
     * nothing more. Its next query is refused as cancelled.
     */
    static void cancelWithNoQueryStopsTheRun() throws Exception {
        try (Fake f = new Fake(); SmartWireConnection c = f.connect()) {
            SmartWireStatement st = (SmartWireStatement) c.createStatement();
            long run = c.beginRun(st);
            try {
                expect("idle run: the cancel is accepted", c.cancelRun(run), "");
                try { c.statementQuery("SELECT 31"); fail("the stopped run sent its next query"); }
                catch (IOException e) {
                    expect("idle run: the next query of the run is refused as cancelled",
                        e.getMessage().contains("Query was cancelled") && e.getMessage().contains("did not send"), e.getMessage());
                }
                expect("idle run: the run counts as cancelled", c.wasCancelled(run), "");
            } finally {
                c.endRun(run);
            }
            Thread.sleep(200);
            expect("idle run: no cancel request went out, and the query was not sent", f.cancels.isEmpty() && !f.queries.contains("SELECT 31"),
                f.cancels.size() + " " + f.queries);
            try (Statement s = c.createStatement()) {
                expect("idle run: the next run works", one(s, "SELECT 32") == 32, "");
            }
        }
    }

    /** close() while a held cancel waits and the query has no 'Z': the cancel goes out before the socket closes. */
    static void closeSendsTheHeldCancelFirst() throws Exception {
        long oldBytes = WireConnection.lateCancelMaxBytes, oldRead = WireConnection.lateCancelMaxReadMs;
        long oldProbe = WireConnection.lateCancelProbeMs;
        try (Fake f = new Fake()) {
            WireConnection w = f.wire();
            // A long probe time: a pause of the flood on a loaded machine must not release the hold.
            WireConnection.lateCancelProbeMs = 10_000;
            // The bounds are far away, so the hold stays while the reader takes the flood.
            WireConnection.lateCancelMaxBytes = Long.MAX_VALUE / 4;
            WireConnection.lateCancelMaxReadMs = 600_000;
            f.floodIgnoresCancel = true;
            CountDownLatch held = new CountDownLatch(1);
            WireConnection.Hold[] hold = new WireConnection.Hold[1];
            WireConnection.afterSendForTests = sql -> {
                await(f.written);
                sleep(100);
                hold[0] = w.holdCancel(false);
                held.countDown();
            };
            Thread q = new Thread(() -> { try { w.query("FLOOD"); } catch (IOException e) { /* the close ends it */ } });
            q.setDaemon(true);
            q.start();
            held.await(5, TimeUnit.SECONDS);
            WireConnection.afterSendForTests = null;
            expect("close with a held cancel: the cancel is held", hold[0] != null && !hold[0].voided() && f.cancels.isEmpty(), "");
            Thread.sleep(100);
            w.close();
            expect("close with a held cancel: the cancel went out before the close", f.cancels.size() == 1 && !f.closedBeforeCancel,
                f.cancels.size() + " " + f.closedBeforeCancel);
        } finally {
            WireConnection.afterSendForTests = null;
            WireConnection.lateCancelMaxBytes = oldBytes;
            WireConnection.lateCancelMaxReadMs = oldRead;
            WireConnection.lateCancelProbeMs = oldProbe;
        }
    }

    // ---- helpers -------------------------------------------------------------

    /** Call s.cancel() on the query thread when the fake has written its answer of sql and before the driver reads it. */
    static void cancelOnceWritten(Fake f, Statement s, String sql) {
        WireConnection.afterSendForTests = q -> {
            if (!q.equals(sql)) return;
            await(f.written);
            sleep(150);   // the bytes are in the socket buffer of the client now
            try { s.cancel(); } catch (SQLException e) { System.out.println("cancel: " + e); }
        };
    }

    static void await(CountDownLatch[] l) {
        try { if (!l[0].await(5, TimeUnit.SECONDS)) fail("the fake server did not write its answer"); }
        catch (InterruptedException e) { fail("interrupted"); }
    }
    static void sleep(long ms) { try { Thread.sleep(ms); } catch (InterruptedException e) { fail("interrupted"); } }

    static int one(Statement s, String sql) throws SQLException {
        try (ResultSet r = s.executeQuery(sql)) { r.next(); return r.getInt(1); }
    }

    static void expect(String what, boolean ok, String detail) {
        if (!ok) fail(what + ": " + detail);
        checks++;
        System.out.println("[ok] " + what);
    }
    static void fail(String what) { System.out.println("[FAIL] " + what); System.exit(1); }

    // ---- a fake NPS 11.2: an idle cancel inside a transaction aborts it and sends a late 'E' and 'Z' ----

    static final class Fake implements AutoCloseable {
        static final int PID = 5151, KEY = 0x2A3B4C5D;
        final ServerSocket srv = new ServerSocket(0, 50, java.net.InetAddress.getLoopbackAddress());
        final List<String> queries = Collections.synchronizedList(new ArrayList<>());
        final List<byte[]> cancels = Collections.synchronizedList(new ArrayList<>());
        final CountDownLatch quickEndStarted = new CountDownLatch(1);
        final CountDownLatch cancelAccepted = new CountDownLatch(1);
        /** Opens when the answer of the current query is written (all of it, or the part before the stop). */
        final CountDownLatch[] written = {new CountDownLatch(1)};
        final Object lock = new Object();
        volatile boolean running, cancelFlag, inTx, aborted, clientClosed, closedBeforeCancel, floodIgnoresCancel;
        /** The late 'E' and 'Z' go out just before the answer of the next query (they were on the way). */
        volatile boolean lateWithNextAnswer, latePending;
        volatile int commits, idleCancelsInTx, cancelledRunning;
        volatile long lateErrorDelayMs, applyDelayMs;
        volatile Socket session;
        volatile OutputStream sessionOut;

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
            queries.clear();
            return c;
        }

        /** A bare wire session (no session setup queries). */
        WireConnection wire() throws Exception {
            WireConnection w = new WireConnection();
            w.connect("127.0.0.1", srv.getLocalPort(), "SALES", "u", "", 0);
            return w;
        }

        void cancel(Socket s) {
            try (Socket c = s) {
                c.setSoTimeout(2000);
                byte[] b = new DataInputStream(c.getInputStream()).readNBytes(16);
                if (clientClosed) closedBeforeCancel = true;
                cancels.add(b);
                cancelAccepted.countDown();
                if (applyDelayMs > 0) Thread.sleep(applyDelayMs);   // the server applies the cancel after the answer ended
                boolean late = false;
                synchronized (lock) {
                    if (running) { cancelFlag = true; lock.notifyAll(); }
                    else if (inTx && !aborted) { aborted = true; idleCancelsInTx++; late = true; }
                }
                if (late && lateWithNextAnswer) { latePending = true; late = false; }
                if (late) {
                    // NPS 11.2 (#1025): the session is idle in a transaction; the
                    // cancel aborts it, and an extra 'E' and 'Z' follow.
                    final OutputStream out = sessionOut;
                    final long delay = lateErrorDelayMs;
                    daemon(() -> {
                        try {
                            if (delay > 0) Thread.sleep(delay);
                            synchronized (out) {
                                msg(out, 'E', "ERROR:  Query was cancelled.");
                                out.write('Z'); out.write(new byte[8]);
                                out.flush();
                            }
                        } catch (Exception e) { /* the session ended */ }
                    });
                }
            } catch (Exception e) { cancels.add(new byte[0]); }
        }

        boolean awaitCancel(long ms) throws InterruptedException {
            long until = System.currentTimeMillis() + ms;
            synchronized (lock) {
                while (!cancelFlag) {
                    long left = until - System.currentTimeMillis();
                    if (left <= 0) return false;
                    lock.wait(left);
                }
                cancelFlag = false;
                cancelledRunning++;
                return true;
            }
        }

        static void msg(OutputStream o, char type, String body) throws IOException {
            byte[] b = body.getBytes(StandardCharsets.UTF_8);
            o.write(type); o.write(new byte[4]);
            o.write(new byte[]{(byte) (b.length >>> 24), (byte) (b.length >>> 16), (byte) (b.length >>> 8), (byte) b.length});
            o.write(b);
        }

        static void rows(OutputStream out, int from, int n) throws IOException {
            for (int i = from; i < from + n; i++) {
                byte[] vb = String.valueOf(i).getBytes(StandardCharsets.UTF_8);
                out.write('D'); out.write(new byte[4]);
                out.write(new byte[]{0, 0, 0, (byte) (vb.length + 5), (byte) 0x80, 0, 0, 0, (byte) (vb.length + 4)});
                out.write(vb);
            }
        }

        static void header(OutputStream out) throws IOException {
            out.write('T'); out.write(new byte[4]);
            byte[] t = {0, 1, 'x', 0, 0, 0, 0, 23, 0, 4, 0, 0, 0, 0, 0};
            out.write(new byte[]{0, 0, 0, (byte) t.length}); out.write(t);
        }

        void serve(Socket s) {
            try {
                DataInputStream in = new DataInputStream(s.getInputStream());
                OutputStream raw = s.getOutputStream();
                sessionOut = raw;
                while (true) {
                    int len = in.readInt();
                    byte[] body = in.readNBytes(len - 4);
                    int op = ((body[0] & 0xFF) << 8) | (body[1] & 0xFF);
                    if (op == 1000) break;
                    raw.write('N'); raw.flush();
                }
                raw.write('R'); raw.write(new byte[4]);
                raw.write('K'); raw.write(new byte[8]);
                raw.write(new byte[]{0, 0, (byte) (PID >>> 8), (byte) PID,
                    (byte) (KEY >>> 24), (byte) (KEY >>> 16), (byte) (KEY >>> 8), (byte) KEY});
                raw.write('Z'); raw.write(new byte[8]);
                raw.flush();
                while (true) {
                    int p = in.read();
                    if (p < 0) { clientClosed = true; return; }
                    in.readNBytes(4);
                    ByteArrayOutputStream q = new ByteArrayOutputStream();
                    int ch;
                    while ((ch = in.read()) > 0) q.write(ch);
                    String sql = q.toString(StandardCharsets.UTF_8);
                    queries.add(sql);
                    written[0] = new CountDownLatch(1);
                    // One answer goes out in one write, with its 'Z', as a fast server sends it.
                    ByteArrayOutputStream out = new ByteArrayOutputStream();
                    if (latePending) {
                        latePending = false;
                        msg(out, 'E', "ERROR:  Query was cancelled.");
                        out.write('Z'); out.write(new byte[8]);
                    }
                    boolean endTx = false;
                    synchronized (lock) { running = true; }
                    try {
                        if (aborted && !sql.equals("ROLLBACK") && !sql.equals("COMMIT")) {
                            msg(out, 'C', "*ABORT STATE*");
                        } else if (sql.equals("BEGIN")) {
                            inTx = true; msg(out, 'C', "BEGIN");
                        } else if (sql.equals("COMMIT")) {
                            if (aborted) msg(out, 'N', "NOTICE:  transaction is aborted, COMMIT ignored; now accepting queries");
                            else commits++;
                            msg(out, 'C', "COMMIT"); endTx = true;
                        } else if (sql.equals("ROLLBACK")) {
                            msg(out, 'C', "ROLLBACK"); endTx = true;
                        } else if (sql.equals("SLOW")) {
                            if (awaitCancel(20_000)) msg(out, 'E', "ERROR:  Query was cancelled.");
                            else msg(out, 'C', "SLOW");
                        } else if (sql.equals("QUICKEND")) {
                            quickEndStarted.countDown();
                            cancelAccepted.await(10, TimeUnit.SECONDS);   // ends by itself as the cancel arrives
                            synchronized (lock) { cancelFlag = false; running = false; }
                            msg(out, 'C', "SET VARIABLE");
                        } else if (sql.startsWith("ROWS ")) {
                            header(out);
                            rows(out, 0, Integer.parseInt(sql.substring(5)));
                            msg(out, 'C', "SELECT");
                        } else if (sql.startsWith("PART ")) {   // a part of the rows, then the server works on
                            ByteArrayOutputStream part = new ByteArrayOutputStream();
                            header(part);
                            rows(part, 0, Integer.parseInt(sql.substring(5)));
                            synchronized (raw) { raw.write(part.toByteArray()); raw.flush(); }
                            written[0].countDown();
                            if (awaitCancel(20_000)) msg(out, 'E', "ERROR:  Query was cancelled.");
                            else msg(out, 'C', "SELECT");
                        } else if (sql.equals("FLOOD")) {   // NOTICEs with no end until the cancel
                            byte[] n;
                            { ByteArrayOutputStream one = new ByteArrayOutputStream(); msg(one, 'N', "NOTICE:  " + "x".repeat(1000)); n = one.toByteArray(); }
                            boolean stop = false;
                            for (int i = 0; !stop; i++) {
                                synchronized (raw) { raw.write(n); }
                                if (i == 20) { raw.flush(); written[0].countDown(); }
                                if (i > 20 && i % 16 == 0) {
                                    raw.flush();
                                    stop = awaitCancel(1) && !floodIgnoresCancel;
                                }
                            }
                            msg(out, 'E', "ERROR:  Query was cancelled.");
                        } else if (sql.startsWith("SELECT ")) {
                            header(out);
                            byte[] vb = sql.substring(7).getBytes(StandardCharsets.UTF_8);
                            out.write('D'); out.write(new byte[4]);
                            out.write(new byte[]{0, 0, 0, (byte) (vb.length + 5), (byte) 0x80, 0, 0, 0, (byte) (vb.length + 4)});
                            out.write(vb);
                            msg(out, 'C', "SELECT");
                        } else {
                            msg(out, 'C', sql);
                        }
                    } finally {
                        synchronized (lock) { running = false; cancelFlag = false; if (endTx) { inTx = false; aborted = false; } }
                    }
                    out.write('Z'); out.write(new byte[8]);
                    synchronized (raw) { raw.write(out.toByteArray()); raw.flush(); }
                    written[0].countDown();
                }
            } catch (Exception e) { clientClosed = true; }
        }

        @Override public void close() throws IOException { srv.close(); if (session != null) session.close(); }
    }
}
