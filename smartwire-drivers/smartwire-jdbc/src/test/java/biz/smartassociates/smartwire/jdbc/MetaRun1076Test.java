package biz.smartassociates.smartwire.jdbc;

import java.sql.Connection;
import java.sql.SQLException;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Offline checks for #1076: every query that the driver sends is a run, also
 * a metadata query and commit() or rollback(). close() and abort() from
 * another thread, and the close of a pooled connection, then send a cancel
 * request and read the answer to its 'Z' before they close the socket
 * (session-settings 9.10). Before, they closed the socket under the running
 * query; NPS 7.2 restarts when a client does that (#188).
 *
 * The fake server of CancelDrain188Test holds the answer of a query until a
 * cancel request arrives, as a long catalog query does.
 */
public class MetaRun1076Test {
    static int checks;

    interface Call { void run(SmartWireConnection c) throws Exception; }
    interface Closer { void close(SmartWireConnection c) throws Exception; }

    public static void main(String[] args) throws Exception {
        closeUnder("a metadata query, close()", "SELECT version()", c -> c.getMetaData().getDatabaseProductVersion(), Connection::close, false);
        closeUnder("a metadata query, abort()", "SELECT version()", c -> c.getMetaData().getDatabaseProductVersion(),
            c -> { c.abort(Runnable::run); }, false);
        closeUnder("a metadata query, the close of the pooled connection", "SELECT version()",
            c -> c.getMetaData().getDatabaseProductVersion(), c -> new SmartWirePooledConnection(c).close(), false);
        closeUnder("getSchema(), close()", "SELECT CURRENT_SCHEMA", SmartWireConnection::getSchema, Connection::close, false);
        closeUnder("rollback(), close()", "ROLLBACK", SmartWireConnection::rollback, Connection::close, true);
        handleCloseUnderMetadata();
        System.out.println("MetaRun1076Test: " + checks + " checks passed");
        System.exit(0);
    }

    /** One thread runs call (its query sql waits on the server); the main thread closes the connection. */
    static void closeUnder(String what, String sql, Call call, Closer closer, boolean inTx) throws Exception {
        try (CancelDrain188Test.Fake f = new CancelDrain188Test.Fake()) {
            SmartWireConnection c = f.connect();
            if (inTx) { c.setAutoCommit(false); c.createStatement().execute("INSERT 1"); }
            f.slow.add(sql);
            AtomicReference<Throwable> err = new AtomicReference<>();
            Thread t = new Thread(() -> {
                try { call.run(c); } catch (Throwable e) { err.set(e); }
            });
            t.start();
            for (int i = 0; i < 100 && !f.queries.contains(sql); i++) Thread.sleep(20);
            expect(what + ": the query runs on the server", f.queries.contains(sql), f.queries.toString());
            Thread.sleep(100);
            closer.close(c);
            t.join(15_000);
            expect(what + ": one cancel request went out", f.cancels.size() == 1, String.valueOf(f.cancels.size()));
            expect(what + ": the driver read the answer of the cancelled query before the close",
                err.get() != null && String.valueOf(err.get().getMessage()).contains("Query was cancelled"), String.valueOf(err.get()));
            expect(what + ": the socket did not close under the running query", !f.closedWhileRunning, "");
            expect(what + ": the connection is closed afterwards", c.isClosed() && f.waitClientClosed(), "");
        }
    }

    /** The close of a pooled handle while its metadata query runs: cancel, wait, and keep the physical connection. */
    static void handleCloseUnderMetadata() throws Exception {
        try (CancelDrain188Test.Fake f = new CancelDrain188Test.Fake()) {
            SmartWireConnection phys = f.connect();
            SmartWirePooledConnection pc = new SmartWirePooledConnection(phys);
            Connection h = pc.getConnection();
            f.slow.add("SELECT version()");
            AtomicReference<Throwable> err = new AtomicReference<>();
            Thread t = new Thread(() -> {
                try { h.getMetaData().getDatabaseProductVersion(); } catch (Throwable e) { err.set(e); }
            });
            t.start();
            for (int i = 0; i < 100 && !f.queries.contains("SELECT version()"); i++) Thread.sleep(20);
            Thread.sleep(100);
            long t0 = System.nanoTime();
            h.close();
            double sec = (System.nanoTime() - t0) / 1e9;
            t.join(15_000);
            expect("handle close under a metadata query: one cancel request", f.cancels.size() == 1, String.valueOf(f.cancels.size()));
            expect("handle close under a metadata query: the close did not wait for the whole query", sec < 5, String.valueOf(sec));
            expect("handle close under a metadata query: the physical connection stays open", !phys.isClosed() && !f.clientClosed, "");
            f.slow.clear();
            try (Connection h2 = pc.getConnection(); java.sql.Statement s = h2.createStatement()) {
                expect("handle close under a metadata query: the next handle reads its own answer", CancelDrain188Test.one(s, "SELECT 21") == 21, "");
            }
            pc.close();
        }
    }

    static void expect(String what, boolean ok, String detail) {
        if (!ok) { System.out.println("[FAIL] " + what + ": " + detail); System.exit(1); }
        checks++;
        System.out.println("[ok] " + what);
    }
}
