package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.CancelDrain188Test.Fake;

import java.sql.*;
import java.util.*;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Offline checks for the review of PR #208 (#188, F2 addendum 4): a lost
 * cancel is sent once more at half the drain deadline; the drain deadline
 * is armed only by a cancel that was really sent; close() and abort()
 * cancel and drain a statement that runs on another thread before they
 * close; the cancel dials the connected peer, not a new lookup of the host
 * name; cancel() between batch statements stops the batch and one timeout
 * covers the whole batch; the static threads have no context class loader;
 * the drain close runs off the timer thread and outside the cancel lock; a
 * cancel that hits COMMIT later in the text rolls back; a cancel inside a
 * manual transaction keeps 25P02 and 40000; a refused cancel connect lets
 * the statement run on.
 */
public class Review208Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        lostCancelIsSentAgain();
        refusedCancelArmsNothing();
        closeDuringAQuery();
        abortDuringAQuery();
        cancelDialsThePeer();
        batchCancelBetweenStatements();
        batchHasOneTimeout();
        threadsHaveNoContextLoader();
        drainCloseOffTheTimerThread();
        drainDeadlineDoesNotHitTheNextRun();
        cancelHitsALaterCommit();
        cancelInsideAManualTransaction();
        System.out.println("Review208Test: " + checks + " checks passed");
        System.exit(0);
    }

    /** The server ignores the first cancel and obeys the second. */
    static void lostCancelIsSentAgain() throws Exception {
        long old = SmartWireConnection.drainDeadlineMs;
        SmartWireConnection.drainDeadlineMs = 3000;
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            f.ignoreCancels = 1;
            s.setQueryTimeout(1);
            long t0 = System.nanoTime();
            try { s.execute("SLOW"); fail("SLOW returned"); }
            catch (SQLException e) {
                double sec = (System.nanoTime() - t0) / 1e9;
                expect("lost cancel: the call ends with the cancel error (timeout)", e instanceof SQLTimeoutException, e.toString());
                expect("lost cancel: the second request came at half the deadline (about 2.5 s)", sec > 2.0 && sec < 2.9, String.valueOf(sec));
            }
            expect("lost cancel: two CancelRequests", f.cancels.size() == 2, String.valueOf(f.cancels.size()));
            expect("lost cancel: the connection stays open", !c.isClosed(), "");
            s.setQueryTimeout(0);
            expect("lost cancel: SELECT 42 returns 42", CancelDrain188Test.one(s, "SELECT 42") == 42, "");
        } finally {
            SmartWireConnection.drainDeadlineMs = old;
        }
    }

    /** A refused cancel connect arms no drain deadline: the statement runs on to its end. */
    static void refusedCancelArmsNothing() throws Exception {
        long old = SmartWireConnection.drainDeadlineMs;
        SmartWireConnection.drainDeadlineMs = 1500;
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            f.srv.close();   // the session stays; a new (cancel) connection is refused
            s.setQueryTimeout(1);
            long t0 = System.nanoTime();
            try {
                s.execute("WAIT3000");
                double sec = (System.nanoTime() - t0) / 1e9;
                expect("refused cancel: the statement ran to its end", sec > 2.8, String.valueOf(sec));
            } catch (SQLException e) { fail("refused cancel: the statement failed: " + e); }
            expect("refused cancel: no close under the running query", !c.isClosed() && !f.closedWhileRunning, "");
            expect("refused cancel: SELECT 43 returns 43", CancelDrain188Test.one(s, "SELECT 43") == 43, "");
        } finally {
            SmartWireConnection.drainDeadlineMs = old;
        }
        // cancel() itself reports the refused connect.
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            f.srv.close();
            List<String> err = Collections.synchronizedList(new ArrayList<>());
            Thread t = new Thread(() -> {
                try { Thread.sleep(300); s.cancel(); err.add("none"); } catch (Exception e) { err.add(e.getMessage()); }
            });
            t.start();
            s.execute("WAIT1500");
            t.join();
            expect("refused cancel(): cancel() throws 'cancel failed'", err.size() == 1 && err.get(0).startsWith("cancel failed"), err.toString());
            expect("refused cancel(): the session stays open", !c.isClosed(), "");
        }
    }

    /** close() from another thread while a query runs: cancel, drain, then close. */
    static void closeDuringAQuery() throws Exception {
        try (Fake f = new Fake()) {
            SmartWireConnection c = f.connect();
            Statement s = c.createStatement();
            AtomicReference<SQLException> err = new AtomicReference<>();
            Thread t = new Thread(() -> {
                try { s.execute("SLOW"); } catch (SQLException e) { err.set(e); }
            });
            t.start();
            Thread.sleep(300);
            long t0 = System.nanoTime();
            c.close();
            double sec = (System.nanoTime() - t0) / 1e9;
            t.join(5000);
            expect("close(): one CancelRequest before the close", f.cancels.size() == 1, String.valueOf(f.cancels.size()));
            expect("close(): the running statement ends with the cancel error, not a closed socket",
                err.get() != null && "57014".equals(err.get().getSQLState()), String.valueOf(err.get()));
            expect("close(): no close under the running query", !f.closedWhileRunning, "");
            expect("close(): returns soon", sec < 2, String.valueOf(sec));
            expect("close(): the connection is closed", c.isClosed(), "");
        }
    }

    static void abortDuringAQuery() throws Exception {
        try (Fake f = new Fake()) {
            SmartWireConnection c = f.connect();
            Statement s = c.createStatement();
            AtomicReference<SQLException> err = new AtomicReference<>();
            Thread t = new Thread(() -> {
                try { s.execute("SLOW"); } catch (SQLException e) { err.set(e); }
            });
            t.start();
            Thread.sleep(300);
            java.util.concurrent.ExecutorService ex = java.util.concurrent.Executors.newSingleThreadExecutor();
            long t0 = System.nanoTime();
            c.abort(ex);
            expect("abort(): returns at once", (System.nanoTime() - t0) / 1e6 < 200, "");
            t.join(5000);
            ex.shutdown();
            ex.awaitTermination(5, java.util.concurrent.TimeUnit.SECONDS);
            expect("abort(): the running statement ends with the cancel error",
                err.get() != null && "57014".equals(err.get().getSQLState()), String.valueOf(err.get()));
            expect("abort(): the connection is closed", c.isClosed(), "");
            try { c.abort(null); fail("abort(null) did not throw"); }
            catch (SQLException e) { expect("abort(null) throws", true, ""); }
        }
    }

    /** The cancel dials the connected peer: a host name that no longer resolves does not matter. */
    static void cancelDialsThePeer() throws Exception {
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            c.wire().host = "no-such-host.invalid";
            Thread t = new Thread(() -> {
                try { Thread.sleep(300); s.cancel(); } catch (Exception e) { System.out.println("cancel: " + e); }
            });
            t.start();
            try { s.execute("SLOW"); fail("SLOW returned"); }
            catch (SQLException e) { expect("peer: the cancel reached the server (57014)", "57014".equals(e.getSQLState()), e.toString()); }
            t.join();
            expect("peer: one CancelRequest", f.cancels.size() == 1, String.valueOf(f.cancels.size()));
        }
    }

    /** cancel() between two batch statements stops the batch. */
    static void batchCancelBetweenStatements() throws Exception {
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            s.addBatch("INSERT 1");
            s.addBatch("INSERT 2");
            s.addBatch("INSERT 3");
            SmartWireStatement.afterQueryForTests = () -> {
                SmartWireStatement.afterQueryForTests = null;   // once, after statement 1
                Thread t = new Thread(() -> { try { s.cancel(); } catch (SQLException e) { System.out.println("cancel: " + e); } });
                t.start();
                try { t.join(); } catch (InterruptedException e) { Thread.currentThread().interrupt(); }
            };
            try { s.executeBatch(); fail("the cancelled batch ran on"); }
            catch (BatchUpdateException e) {
                expect("batch cancel: 57014", "57014".equals(e.getSQLState()), e.getSQLState() + " " + e.getMessage());
                expect("batch cancel: the counts of statement 1", Arrays.equals(e.getUpdateCounts(), new int[]{0}), Arrays.toString(e.getUpdateCounts()));
            } finally {
                SmartWireStatement.afterQueryForTests = null;
            }
            expect("batch cancel: statements 2 and 3 were not sent", f.queries.equals(List.of("INSERT 1")), f.queries.toString());
            expect("batch cancel: the next batch runs", runBatch(s, "INSERT 4") && f.queries.contains("INSERT 4"), f.queries.toString());
        }
    }

    static boolean runBatch(Statement s, String sql) throws SQLException {
        s.addBatch(sql);
        return s.executeBatch().length == 1;
    }

    /** One query timeout for the whole batch, not one per statement. */
    static void batchHasOneTimeout() throws Exception {
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            s.setQueryTimeout(1);
            for (int i = 0; i < 3; i++) s.addBatch("WAIT600");   // 1.8 s in all, 0.6 s each
            long t0 = System.nanoTime();
            try { s.executeBatch(); fail("the batch ran past its timeout"); }
            catch (BatchUpdateException e) {
                double sec = (System.nanoTime() - t0) / 1e9;
                expect("batch timeout: 57014", "57014".equals(e.getSQLState()), e.getSQLState() + " " + e.getMessage());
                expect("batch timeout: the counts of statement 1", e.getUpdateCounts().length == 1, Arrays.toString(e.getUpdateCounts()));
                expect("batch timeout: about 1 s", sec < 1.6, String.valueOf(sec));
            }
        }
    }

    static void threadsHaveNoContextLoader() throws Exception {
        AtomicReference<Object> timer = new AtomicReference<>("unset"), cancel = new AtomicReference<>("unset");
        java.util.concurrent.CountDownLatch done = new java.util.concurrent.CountDownLatch(2);
        SmartWireStatement.schedule(() -> { timer.set(Thread.currentThread().getContextClassLoader()); done.countDown(); }, 1);
        SmartWireStatement.async(() -> { cancel.set(Thread.currentThread().getContextClassLoader()); done.countDown(); });
        done.await(5, java.util.concurrent.TimeUnit.SECONDS);
        expect("timer thread: no context class loader", timer.get() == null, String.valueOf(timer.get()));
        expect("cancel thread: no context class loader", cancel.get() == null, String.valueOf(cancel.get()));
    }

    /** The drain close runs on a cancel thread, outside the cancel lock. */
    static void drainCloseOffTheTimerThread() throws Exception {
        long old = SmartWireConnection.drainDeadlineMs;
        SmartWireConnection.drainDeadlineMs = 1000;
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            AtomicReference<String> where = new AtomicReference<>();
            SmartWireConnection.beforeDrainCloseForTests = () ->
                where.set(Thread.currentThread().getName() + " lock=" + c.holdsCancelLockForTests());
            s.setQueryTimeout(1);
            try { s.execute("TRICKLE"); fail("TRICKLE returned"); } catch (SQLException e) { /* closed by the deadline */ }
            expect("drain close: on a cancel thread, outside the cancel lock",
                "smartwire-query-cancel lock=false".equals(where.get()), String.valueOf(where.get()));
        } finally {
            SmartWireConnection.beforeDrainCloseForTests = null;
            SmartWireConnection.drainDeadlineMs = old;
        }
    }

    /**
     * Security review of #208 (race): the drain deadline of run 1 fires, and
     * between its check and its close run 1 ends and run 2 starts. The close
     * is bound to run 1's query, so run 2 must not be aborted.
     */
    static void drainDeadlineDoesNotHitTheNextRun() throws Exception {
        long old = SmartWireConnection.drainDeadlineMs;
        SmartWireConnection.drainDeadlineMs = 1500;
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            f.ignoreCancels = 2;   // the first cancel and the second one at half the deadline
            SmartWireConnection.beforeDrainCloseForTests = () -> {
                SmartWireConnection.beforeDrainCloseForTests = null;
                f.trickleEnd.countDown();   // run 1 ends by itself now
                long until = System.currentTimeMillis() + 5000;
                while (!(f.running && f.queries.contains("WAIT1500")) && System.currentTimeMillis() < until) {
                    try { Thread.sleep(10); } catch (InterruptedException e) { return; }
                }
            };
            s.setQueryTimeout(1);
            try { s.execute("TRICKLEEND"); } catch (SQLException e) { System.out.println("run 1: " + e.getMessage()); }
            s.setQueryTimeout(0);
            try {
                s.execute("WAIT1500");   // run 2 starts while the drain task of run 1 waits in the hook
                expect("drain race: run 2 ends normally", true, "");
            } catch (SQLException e) { fail("drain race: the drain deadline of run 1 aborted run 2: " + e); }
            expect("drain race: the session stays open", !c.isClosed(), "");
        } finally {
            SmartWireConnection.beforeDrainCloseForTests = null;
            SmartWireConnection.drainDeadlineMs = old;
        }
    }

    /** "SELECT 1; COMMIT": the cancel hits the COMMIT; the first keyword is SELECT. */
    static void cancelHitsALaterCommit() throws Exception {
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            f.slow.add("SELECT 1; COMMIT");
            Thread t = new Thread(() -> {
                try { Thread.sleep(300); s.cancel(); } catch (Exception e) { System.out.println("cancel: " + e); }
            });
            t.start();
            try { s.execute("SELECT 1; COMMIT"); fail("returned"); }
            catch (SQLException e) {
                expect("later COMMIT: the outcome is not known", e.getMessage().contains("whether the COMMIT took effect is not known"), e.getMessage());
            }
            t.join();
            expect("later COMMIT: ROLLBACK sent", f.queries.get(f.queries.size() - 1).equals("ROLLBACK"), f.queries.toString());
            expect("lexer: a procedure body's END is not a COMMIT", biz.smartassociates.smartwire.jdbc.proto.SqlLexer.txControl(
                "CREATE PROCEDURE p() RETURNS INT LANGUAGE NZPLSQL AS BEGIN_PROC BEGIN RETURN 1; END; END_PROC") == null, "");
            expect("lexer: a quoted ';' does not start a statement",
                biz.smartassociates.smartwire.jdbc.proto.SqlLexer.txControl("SELECT ';COMMIT'") == null, "");
        }
    }

    /** A cancel inside a manual transaction: the #140 state stays (25P02, then 40000 on commit). */
    static void cancelInsideAManualTransaction() throws Exception {
        try (Fake f = new Fake(); SmartWireConnection c = f.connect(); Statement s = c.createStatement()) {
            c.setAutoCommit(false);
            s.execute("INSERT 1");
            s.setQueryTimeout(1);
            try { s.execute("SLOW"); fail("SLOW returned"); }
            catch (SQLTimeoutException e) { expect("manual tx: the timeout", true, ""); }
            s.setQueryTimeout(0);
            expect("manual tx: no ROLLBACK was sent by the driver", !f.queries.contains("ROLLBACK"), f.queries.toString());
            try { s.execute("SELECT 5"); fail("no 25P02"); }
            catch (SQLException e) { expect("manual tx: the next statement throws 25P02", "25P02".equals(e.getSQLState()), e.getSQLState()); }
            try { c.commit(); fail("no 40000"); }
            catch (SQLException e) { expect("manual tx: commit() throws 40000", "40000".equals(e.getSQLState()), e.getSQLState()); }
            expect("manual tx: after the failed commit, SELECT 6 runs", CancelDrain188Test.one(s, "SELECT 6") == 6, "");
            c.rollback();
        }
    }

    static void expect(String what, boolean ok, String detail) {
        if (!ok) fail(what + ": " + detail);
        checks++;
        System.out.println("[ok] " + what);
    }
    static void fail(String what) { System.out.println("[FAIL] " + what); System.exit(1); }
}
