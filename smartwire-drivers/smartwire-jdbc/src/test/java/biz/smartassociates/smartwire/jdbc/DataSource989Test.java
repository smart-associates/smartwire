package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.sql.*;
import java.util.ArrayList;
import java.util.List;
import javax.sql.ConnectionEvent;
import javax.sql.ConnectionEventListener;
import javax.sql.PooledConnection;

/**
 * #989: SmartWireDataSource, SmartWireConnectionPoolDataSource and
 * SmartWirePooledConnection. Offline, no appliance (the pooled connection
 * runs on a scripted wire). Each check fails when its guard is removed:
 * - the data source refuses a url together with serverName (one host source);
 * - the data source passes its properties to the driver checks;
 * - the close of a logical handle drains an open streamed set (#816, #188),
 *   rolls back an open transaction, and sets auto-commit on again;
 * - Statement.getConnection gives the handle, never the physical connection;
 * - a connection-class error and a failed cleanup send connectionErrorOccurred.
 */
public class DataSource989Test {
    static int checks;
    static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError("FAIL " + what);
        checks++;
    }

    public static void main(String[] a) throws Exception {
        dataSource();
        pooled();
        System.out.println("[OK] DataSource989Test: " + checks + " checks passed");
    }

    static String state(ThrowingRunnable r) {
        try { r.run(); return "no error"; }
        catch (SQLException e) { return e.getSQLState(); }
        catch (Exception e) { return e.toString(); }
    }
    interface ThrowingRunnable { void run() throws Exception; }

    static void dataSource() throws Exception {
        SmartWireDataSource ds = new SmartWireDataSource();
        check("08001".equals(state(ds::getConnection)), "no serverName and no url: 08001");
        ds.setServerName("nps.example");
        check("jdbc:smartwire://nps.example:5480/".equals(ds.target()), "serverName with the default port: " + ds.target());
        ds.setPortNumber(5481);
        check("jdbc:smartwire://nps.example:5481/".equals(ds.target()), "portNumber: " + ds.target());
        ds.setPortNumber(70000);
        check("HY024".equals(state(ds::target)), "portNumber out of range: HY024");
        ds.setPortNumber(0);
        ds.setServerName("::1");
        check("jdbc:smartwire://[::1]:5480/".equals(ds.target()), "an IPv6 serverName goes in brackets: " + ds.target());
        // url and serverName together: one of them would win in silence.
        ds.setUrl("jdbc:smartwire://other:5480/DB");
        check("08001".equals(state(ds::target)), "url and serverName together: 08001");
        ds.setServerName(null);
        check("jdbc:smartwire://other:5480/DB".equals(ds.target()), "url alone is used as written");
        ds.setUrl("jdbc:postgresql://h/db");
        check("08001".equals(state(ds::getConnection)), "a url of another driver: 08001, never null");

        // The properties reach the driver checks, before any socket opens.
        SmartWireDataSource p = new SmartWireDataSource();
        p.setServerName("127.0.0.1");
        p.setPortNumber(1);
        p.setDatabaseName("DB");
        p.setUser("u");
        p.setPassword("secret");
        p.setProperty("char_varchar_encoding", "cp1252");
        check("HY024".equals(state(p::getConnection)), "a bad property value fails with HY024");
        p.setProperty("char_varchar_encoding", null);
        p.setProperty("nosuchKey", "1");
        check("HY024".equals(state(p::getConnection)), "an unknown property fails with HY024");
        p.setProperty("nosuchKey", null);
        // The loginTimeout bean goes to the driver: a URL value that differs is a duplicate.
        SmartWireDataSource t = new SmartWireDataSource();
        t.setUrl("jdbc:smartwire://127.0.0.1:1/DB?loginTimeout=5");
        t.setUser("u");
        t.setLoginTimeout(7);
        check("HY024".equals(state(t::getConnection)), "the loginTimeout bean reaches the driver");
        check("HY024".equals(state(() -> t.setLoginTimeout(-1))), "a negative login timeout: HY024");
        // #1031 N2: the exact key loginTimeout from setProperty with another value is a conflict too.
        SmartWireDataSource k = new SmartWireDataSource();
        k.setUrl("jdbc:smartwire://127.0.0.1:1/DB");
        k.setUser("u");
        k.setProperty("loginTimeout", "5");
        k.setLoginTimeout(7);
        check("HY024".equals(state(k::getConnection)), "setProperty(loginTimeout) and setLoginTimeout differ: HY024");
        k.setLoginTimeout(5);
        String same = state(k::getConnection);
        check(same != null && same.startsWith("08"), "the same value in both: no conflict, the connect runs, got " + same);
        // The password never comes back out of the bean.
        check(p.getProperty("password") == null && p.getProperty("PASSWORD") == null, "getProperty never gives the password");
        check("u".equals(p.getUser()) && "DB".equals(p.getDatabaseName()), "user and databaseName beans");
        boolean hasGetPassword = false;
        for (java.lang.reflect.Method m : SmartWireDataSource.class.getMethods()) if (m.getName().equals("getPassword")) hasGetPassword = true;
        check(!hasGetPassword, "no getPassword method");
        check(!(p instanceof java.io.Serializable), "the data source is not Serializable (it holds the password)");
        // A refused connect to a closed port is an error with SQLSTATE class 08, not null.
        p.setProperty("loginTimeout", "2");
        String s = state(p::getConnection);
        check(s != null && s.startsWith("08"), "a refused connect gives class 08, got " + s);
        check(p.isWrapperFor(javax.sql.DataSource.class) && p.unwrap(SmartWireDataSource.class) == p, "unwrap");
        check(new SmartWireConnectionPoolDataSource() instanceof javax.sql.ConnectionPoolDataSource, "ConnectionPoolDataSource");
    }

    static final class Events implements ConnectionEventListener {
        final List<String> got = new ArrayList<>();
        @Override public void connectionClosed(ConnectionEvent e) { got.add("closed"); }
        @Override public void connectionErrorOccurred(ConnectionEvent e) { got.add("error " + e.getSQLException().getSQLState()); }
    }

    static PooledConnection pool(FakeWire f, Events ev) throws Exception {
        WireConnection w = f.wire();
        f.wire = w;
        PooledConnection pc = new SmartWirePooledConnection(new SmartWireConnection(SmartWireConnection.wireSender(w), w));
        pc.addConnectionEventListener(ev);
        return pc;
    }

    static void pooled() throws Exception {
        // (1) Close of a handle: the physical connection stays open, the event fires,
        // and the next handle runs a statement.
        {
            FakeWire f = new FakeWire().select("A", "1").Z().select("A", "2").Z();
            Events ev = new Events();
            PooledConnection pc = pool(f, ev);
            Connection h = pc.getConnection();
            try (Statement st = h.createStatement(); ResultSet rs = st.executeQuery("SELECT 1")) {
                check(rs.next() && rs.getInt(1) == 1, "handle 1 runs a statement");
                check(st.getConnection() == h, "Statement.getConnection gives the handle");
                check(h.getMetaData().getConnection() == h, "DatabaseMetaData.getConnection gives the handle");
                check(h.unwrap(Connection.class) == h, "unwrap(Connection) gives the handle, not the physical connection");
                check(h.unwrap(SmartWireConnection.class) != null, "unwrap(SmartWireConnection) still reaches the driver class");
            }
            h.close();
            check(h.isClosed() && !h.isValid(1), "the handle is closed");
            check("08003".equals(state(h::createStatement)), "a closed handle refuses calls with 08003");
            check(ev.got.equals(List.of("closed")), "connectionClosed fired: " + ev.got);
            h.close();
            check(ev.got.size() == 1, "a second close fires nothing");
            Connection h2 = pc.getConnection();
            try (Statement st = h2.createStatement(); ResultSet rs = st.executeQuery("SELECT 2")) {
                check(rs.next() && rs.getInt(1) == 2, "handle 2 runs on the same physical connection");
                // A close through Statement.getConnection closes the handle, not the physical connection.
                st.getConnection().close();
            }
            check(f.wire.isOpen(), "the physical connection stays open");
            pc.close();
            check(!f.wire.isOpen(), "PooledConnection.close closes the physical connection");
            check("08003".equals(state(pc::getConnection)), "a closed pooled connection refuses getConnection");
        }
        // (2) An open transaction at the handle close is rolled back, and auto-commit is on again.
        {
            FakeWire f = new FakeWire().C("BEGIN").Z().C("INSERT 0 1").Z().C("ROLLBACK").Z();
            f.C("INSERT 0 1").Z();
            Events ev = new Events();
            PooledConnection pc = pool(f, ev);
            Connection h = pc.getConnection();
            h.setAutoCommit(false);
            try (Statement st = h.createStatement()) { st.executeUpdate("INSERT INTO T VALUES (1)"); }
            h.close();
            check(f.queries().equals(List.of("BEGIN", "INSERT INTO T VALUES (1)", "ROLLBACK")), "the close rolls back: " + f.queries());
            Connection h2 = pc.getConnection();
            check(h2.getAutoCommit(), "the next handle has auto-commit on");
            try (Statement st = h2.createStatement()) { st.executeUpdate("INSERT INTO T VALUES (2)"); }
            check(f.queries().size() == 4 && "INSERT INTO T VALUES (2)".equals(f.queries().get(3)), "no BEGIN for the next borrower: " + f.queries());
            check(ev.got.equals(List.of("closed")), "events: " + ev.got);
        }
        // (3) An open streamed set at the handle close: the statement reads the
        // rest and drops it (never a socket close, never a buffer for the next borrower).
        {
            FakeWire f = new FakeWire();
            f.P().T("A").D("1").D("2").D("3").C("SELECT").Z();
            f.select("B", "9").Z();
            Events ev = new Events();
            PooledConnection pc = pool(f, ev);
            Connection h = pc.getConnection();
            Statement st = h.createStatement();
            st.setFetchSize(1);
            ResultSet rs = st.executeQuery("SELECT A");
            check(rs.next() && rs.getInt(1) == 1, "streamed: the first row");
            check(f.wire.hasOpenStream(), "streamed: rows are still on the socket");
            h.close();
            check(!f.wire.hasOpenStream() && f.wire.isOpen(), "the handle close drained the set and kept the socket");
            check(st.isClosed(), "the handle close closed its statement");
            try (Connection h2 = pc.getConnection(); Statement s2 = h2.createStatement(); ResultSet r2 = s2.executeQuery("SELECT 9")) {
                check(r2.next() && r2.getInt(1) == 9, "the next borrower reads its own answer");
            }
        }
        // (4) A second getConnection closes the old handle (with its cleanup, no event).
        {
            FakeWire f = new FakeWire();
            Events ev = new Events();
            PooledConnection pc = pool(f, ev);
            Connection h1 = pc.getConnection();
            Connection h2 = pc.getConnection();
            check(h1.isClosed() && !h2.isClosed(), "the old handle is closed");
            check(ev.got.isEmpty(), "no event for the replaced handle: " + ev.got);
        }
        // (5) A connection-class error sends connectionErrorOccurred: the answer
        // ends before its 'Z' (the server went away).
        {
            FakeWire f = new FakeWire();
            f.P().T("A");   // no 'Z': the read hits the end of the stream
            Events ev = new Events();
            PooledConnection pc = pool(f, ev);
            Connection h = pc.getConnection();
            try (Statement st = h.createStatement()) {
                st.executeQuery("SELECT 1");
                check(false, "a broken answer must throw");
            } catch (SQLException e) {
                check(String.valueOf(e.getSQLState()).startsWith("08"), "broken answer: class 08, got " + e.getSQLState());
            }
            check(ev.got.size() >= 1 && ev.got.get(0).startsWith("error 08"), "connectionErrorOccurred fired: " + ev.got);
            check(!ev.got.contains("closed"), "no connectionClosed for a broken connection: " + ev.got);
        }
        // (6) A failed cleanup (the ROLLBACK cannot be read) sends
        // connectionErrorOccurred instead of connectionClosed.
        {
            FakeWire f = new FakeWire().C("BEGIN").Z().C("INSERT 0 1").Z();   // no answer for the ROLLBACK
            Events ev = new Events();
            PooledConnection pc = pool(f, ev);
            Connection h = pc.getConnection();
            h.setAutoCommit(false);
            try (Statement st = h.createStatement()) { st.executeUpdate("INSERT INTO T VALUES (1)"); }
            // #1031 S3: the pool hears first, then close() throws to the application.
            String closeState = state(h::close);
            check(ev.got.size() == 1 && ev.got.get(0).startsWith("error"), "failed cleanup: connectionErrorOccurred, got " + ev.got);
            check(!"no error".equals(closeState) && ev.got.get(0).equals("error " + closeState),
                "failed cleanup: close() throws the error of the event, got " + closeState);
        }
        // (7) The ROLLBACK answer does not end the transaction (no ROLLBACK tag):
        // auto-commit on would COMMIT it, so the handle close must not switch it
        // on; the pool must drop the connection.
        {
            FakeWire f = new FakeWire().C("BEGIN").Z().C("INSERT 0 1").Z().C("SELECT").Z();
            Events ev = new Events();
            PooledConnection pc = pool(f, ev);
            Connection h = pc.getConnection();
            h.setAutoCommit(false);
            try (Statement st = h.createStatement()) { st.executeUpdate("INSERT INTO T VALUES (1)"); }
            check("25000".equals(state(h::close)), "transaction left open: close() throws 25000");
            check(!f.queries().contains("COMMIT"), "a transaction left open is never committed: " + f.queries());
            check(ev.got.equals(List.of("error 25000")), "transaction left open: connectionErrorOccurred, got " + ev.got);
            // #1031 M2: no new handle on the dirty session. Its commit() would
            // commit the work of the previous borrower.
            check("08003".equals(state(pc::getConnection)), "getConnection after a failed cleanup: 08003");
            check(!f.queries().contains("COMMIT"), "no COMMIT after the refused getConnection: " + f.queries());
        }
        // (7b) #1031 M2: the same failure inside getConnection (the pool asks
        // for a new handle while the old one holds a transaction).
        {
            FakeWire f = new FakeWire().C("BEGIN").Z().C("INSERT 0 1").Z().C("SELECT").Z().C("COMMIT").Z();
            Events ev = new Events();
            PooledConnection pc = pool(f, ev);
            Connection h = pc.getConnection();
            h.setAutoCommit(false);
            try (Statement st = h.createStatement()) { st.executeUpdate("INSERT INTO T VALUES (1)"); }
            check("08003".equals(state(pc::getConnection)), "getConnection whose cleanup of the old handle fails: 08003");
            check(h.isClosed() && ev.got.equals(List.of("error 25000")), "the old handle is closed, the pool heard: " + ev.got);
            check("08003".equals(state(pc::getConnection)), "the next getConnection is refused too");
            check(!f.queries().contains("COMMIT"), "no COMMIT: " + f.queries());
        }
        closeDuringRun();
        // (9) #1031 S1, N1: no object of a handle reaches the physical
        // connection, and the metadata of a closed handle runs nothing.
        {
            FakeWire f = new FakeWire().select("X", "1").Z();
            Events ev = new Events();
            PooledConnection pc = pool(f, ev);
            Connection h = pc.getConnection();
            DatabaseMetaData md = h.getMetaData();
            check(md.unwrap(DatabaseMetaData.class) == md, "DatabaseMetaData.unwrap gives the proxy");
            Statement st = h.createStatement();
            check(st.unwrap(Statement.class) == st, "Statement.unwrap(Statement) gives the proxy");
            try (ResultSet rs = st.executeQuery("SELECT 1")) {
                check(rs.getStatement().getConnection() == h, "ResultSet.getStatement().getConnection() gives the handle");
                check(rs.getStatement() == st, "#1031 N-e: ResultSet.getStatement() gives the statement of the handle");
            }
            h.close();
            Connection h2 = pc.getConnection();
            check("08003".equals(state(md::getCatalogs)), "metadata of a closed handle: 08003");
            check("08003".equals(state(md::getConnection)), "metadata getConnection of a closed handle: 08003");
            check(f.queries().equals(List.of("SELECT 1")), "the metadata of the closed handle sent nothing: " + f.queries());
            check(!h2.isClosed(), "the next handle stays open");
        }
        sessionRestore();
        secondReview();
        closeAbortBothOrders();
        // (12) #1031 N4: abort() through the handle. The physical close waits on
        // the executor (here it never runs), and getConnection must already refuse.
        {
            FakeWire f = new FakeWire();
            Events ev = new Events();
            PooledConnection pc = pool(f, ev);
            Connection h = pc.getConnection();
            List<Runnable> queued = new ArrayList<>();
            h.abort(queued::add);
            check(queued.size() == 1 && h.isClosed(), "abort queued the physical close and closed the handle");
            check(ev.got.equals(List.of("error 08003")), "abort: connectionErrorOccurred, got " + ev.got);
            check("08003".equals(state(pc::getConnection)), "abort: getConnection refused before the physical close ran");
            queued.get(0).run();
            check(!f.wire.isOpen(), "the queued close closed the physical connection");
        }
    }

    /**
     * (10) #1031 S2: read-only, catalog, schema and ApplicationName that a
     * borrower set through the Connection API are restored at the handle
     * close. Before, the next borrower was read-only and queried another
     * database, with no error. (11) A failed restore makes the connection broken.
     */
    static boolean waitFor(java.util.function.BooleanSupplier c, long ms) throws InterruptedException {
        long until = System.currentTimeMillis() + ms;
        while (!c.getAsBoolean()) { if (System.currentTimeMillis() > until) return false; Thread.sleep(20); }
        return true;
    }

    /**
     * (14b) The race of case (14), forced in both orders. The handle close
     * fails its cleanup (HYT00) while abort() of the same handle waits for the
     * pool monitor. Both send connectionErrorOccurred, and only the first one
     * gets out. Rule: the event is once-only, but close() always throws the
     * error of its own failed cleanup. Before, close() threw HYT00 only when
     * its event got out first, and returned with no error when abort() won.
     */
    static void closeAbortBothOrders() throws Exception {
        for (boolean abortFirst : new boolean[]{false, true}) {
            String order = abortFirst ? "abort event first" : "close event first";
            long oldDrain = SmartWireConnection.drainDeadlineMs;
            int oldCancel = WireConnection.cancelDeadlineMs;
            SmartWireConnection.drainDeadlineMs = 1000;
            WireConnection.cancelDeadlineMs = 500;
            java.util.concurrent.CountDownLatch closeEvent = new java.util.concurrent.CountDownLatch(1);
            java.util.concurrent.CountDownLatch abortEvent = new java.util.concurrent.CountDownLatch(1);
            java.util.concurrent.CountDownLatch open = new java.util.concurrent.CountDownLatch(1);
            try {
                FakeWire f = new FakeWire();
                f.C("INSERT 0 1").Z();
                java.util.concurrent.CountDownLatch reached = new java.util.concurrent.CountDownLatch(1);
                f.gate(0, reached, open);
                List<String> events = new java.util.concurrent.CopyOnWriteArrayList<>();
                WireConnection w = f.wire();
                f.wire = w;
                SmartWirePooledConnection pc = new SmartWirePooledConnection(new SmartWireConnection(SmartWireConnection.wireSender(w), w));
                pc.addConnectionEventListener(new ConnectionEventListener() {
                    @Override public void connectionClosed(ConnectionEvent e) { events.add("closed"); }
                    @Override public void connectionErrorOccurred(ConnectionEvent e) {
                        String st = e.getSQLException().getSQLState();
                        events.add("error " + st);
                        (("HYT00".equals(st)) ? closeEvent : abortEvent).countDown();
                    }
                });
                // abort event first: the close thread waits before its event until
                // the abort event went out.
                if (abortFirst) SmartWirePooledConnection.beforeCloseErrorEventForTests = () -> {
                    try { abortEvent.await(10, java.util.concurrent.TimeUnit.SECONDS); } catch (InterruptedException ignore) { }
                };
                Connection h = pc.getConnection();
                Statement st = h.createStatement();
                Thread b = new Thread(() -> { try { st.executeUpdate("INSERT INTO T VALUES (1)"); } catch (SQLException ignore) { } });
                b.setDaemon(true);
                b.start();
                check(reached.await(10, java.util.concurrent.TimeUnit.SECONDS), order + ": thread B is in its run");
                List<String> closeState = new java.util.concurrent.CopyOnWriteArrayList<>();
                Thread a = new Thread(() -> closeState.add(state(h::close)));
                a.setDaemon(true);
                a.start();
                check(waitFor(() -> { try { return h.isClosed(); } catch (SQLException e) { return false; } }, 5000), order + ": the close started");
                // close event first: the executor of abort() holds the abort thread
                // (before it takes the pool monitor) until the close event went out.
                List<Runnable> queued = new java.util.concurrent.CopyOnWriteArrayList<>();
                java.util.concurrent.Executor ex = r -> {
                    queued.add(r);
                    if (!abortFirst) {
                        try { closeEvent.await(10, java.util.concurrent.TimeUnit.SECONDS); } catch (InterruptedException ignore) { }
                    }
                };
                List<String> abortState = new java.util.concurrent.CopyOnWriteArrayList<>();
                Thread c = new Thread(() -> abortState.add(state(() -> h.abort(ex))));
                c.setDaemon(true);
                c.start();
                a.join(10000);
                c.join(10000);
                check(!a.isAlive() && !c.isAlive(), order + ": the close and the abort end");
                check(abortState.equals(List.of("no error")) && queued.size() == 1, order + ": abort() during the cleanup is allowed: " + abortState);
                check(events.equals(List.of(abortFirst ? "error 08003" : "error HYT00")), order + ": one connectionErrorOccurred, from the expected thread: " + events);
                check(closeState.equals(List.of("HYT00")), order + ": the close fails with HYT00 in both orders: " + closeState);
                check("08003".equals(state(pc::getConnection)), order + ": getConnection is refused after the failed close");
            } finally {
                SmartWirePooledConnection.beforeCloseErrorEventForTests = null;
                SmartWireConnection.drainDeadlineMs = oldDrain;
                WireConnection.cancelDeadlineMs = oldCancel;
                open.countDown();
                closeEvent.countDown();
                abortEvent.countDown();
            }
        }
    }

    /** Second review of PR #1031 (probes T2 to T5): bounded close, events, races. */
    static void secondReview() throws Exception {
        // (13) SHOULD-1: the handle close cancels a statement of the handle that
        // runs on another thread (#188 cancel request), so it does not wait for
        // the end of the query. The fake server runs SLOW for 20 s unless a
        // cancel request comes.
        try (SessionSettingsTest.FakeServer srv = new SessionSettingsTest.FakeServer()) {
            SmartWireConnection phys = SessionSettingsTest.connect(srv, java.util.Collections.emptyMap(), null);
            Events ev = new Events();
            SmartWirePooledConnection pc = new SmartWirePooledConnection(phys);
            pc.addConnectionEventListener(ev);
            Connection h = pc.getConnection();
            Statement st = h.createStatement();
            List<String> bErr = new java.util.concurrent.CopyOnWriteArrayList<>();
            Thread b = new Thread(() -> { try { st.execute("SLOW"); bErr.add("no error"); } catch (SQLException e) { bErr.add(String.valueOf(e.getSQLState())); } });
            b.start();
            check(waitFor(() -> srv.queries.contains("SLOW"), 10000), "SLOW runs on thread B");
            long t0 = System.nanoTime();
            h.close();
            long ms = (System.nanoTime() - t0) / 1_000_000L;
            b.join(10000);
            check(ms < 10000, "the handle close cancelled the run and did not wait for it: " + ms + " ms");
            check(srv.cancels.size() >= 1, "a cancel request went to the server: " + srv.cancels.size());
            check(ev.got.equals(List.of("closed")), "the cleanup after the cancel succeeded: " + ev.got + ", thread B: " + bErr);
            try (Connection h2 = pc.getConnection(); Statement s2 = h2.createStatement(); ResultSet rs = s2.executeQuery("SELECT 1")) {
                check(rs.next(), "the next handle works");
            }
            pc.close();
        }
        // (14) SHOULD-1 with no cancel key: the close waits at most the cancel and
        // drain deadlines, then fails (the pool drops the connection). abort() is
        // allowed during that wait. The socket stays open. The close throws HYT00
        // whichever thread sends the one error event (both orders: 14b).
        long oldDrain = SmartWireConnection.drainDeadlineMs;
        int oldCancel = biz.smartassociates.smartwire.jdbc.proto.WireConnection.cancelDeadlineMs;
        SmartWireConnection.drainDeadlineMs = 1000;
        biz.smartassociates.smartwire.jdbc.proto.WireConnection.cancelDeadlineMs = 500;
        try {
            FakeWire f = new FakeWire();
            f.C("INSERT 0 1").Z();
            java.util.concurrent.CountDownLatch reached = new java.util.concurrent.CountDownLatch(1);
            java.util.concurrent.CountDownLatch open = new java.util.concurrent.CountDownLatch(1);
            f.gate(0, reached, open);
            Events ev = new Events();
            PooledConnection pc = pool(f, ev);
            Connection h = pc.getConnection();
            Statement st = h.createStatement();
            Thread b = new Thread(() -> { try { st.executeUpdate("INSERT INTO T VALUES (1)"); } catch (SQLException ignore) { } });
            // A failed check must end the test with its FAIL line. Thread B waits
            // at the gate: as a normal thread it kept the JVM alive after a failed
            // check, and the CI job hung with no output.
            b.setDaemon(true);
            b.start();
            check(reached.await(10, java.util.concurrent.TimeUnit.SECONDS), "thread B is in its run");
            List<String> closeState = new java.util.concurrent.CopyOnWriteArrayList<>();
            Thread a = new Thread(() -> closeState.add(state(h::close)));
            a.start();
            check(waitFor(() -> { try { return h.isClosed(); } catch (SQLException e) { return false; } }, 5000), "the close started");
            List<Runnable> queued = new ArrayList<>();
            String ab = state(() -> h.abort(queued::add));
            check("no error".equals(ab) && queued.size() == 1, "abort() during the cleanup is allowed: " + ab);
            a.join(10000);
            check(!a.isAlive(), "the handle close ends within the deadlines");
            check(closeState.equals(List.of("HYT00")), "the close fails with HYT00: " + closeState);
            check(ev.got.size() == 1 && ev.got.get(0).startsWith("error"), "one connectionErrorOccurred: " + ev.got);
            check("08003".equals(state(pc::getConnection)), "getConnection is refused after the failed close");
            check(f.wire.isOpen(), "the socket stays open under the running query");
            open.countDown();
            b.join(10000);
        } finally {
            SmartWireConnection.drainDeadlineMs = oldDrain;
            biz.smartassociates.smartwire.jdbc.proto.WireConnection.cancelDeadlineMs = oldCancel;
        }
        // (15) SHOULD-1: PooledConnection.close() takes no pool monitor, so the
        // physical close starts while a handle close waits under the monitor.
        {
            FakeWire f = new FakeWire();
            PooledConnection pc = pool(f, new Events());
            java.util.concurrent.CountDownLatch held = new java.util.concurrent.CountDownLatch(1);
            java.util.concurrent.CountDownLatch release = new java.util.concurrent.CountDownLatch(1);
            Thread t = new Thread(() -> { synchronized (pc) { held.countDown(); try { release.await(10, java.util.concurrent.TimeUnit.SECONDS); } catch (InterruptedException ignore) { } } });
            t.start();
            held.await();
            Thread c = new Thread(() -> state(pc::close));
            c.start();
            c.join(3000);
            boolean done = !c.isAlive();
            release.countDown();
            c.join(5000);
            check(done && !f.wire.isOpen(), "PooledConnection.close() ends while another thread holds the pool monitor");
        }
        // (16) N-a: the listeners run with no pool monitor held. A listener that
        // hands the check-in to another thread (and waits for it) must not block.
        {
            FakeWire f = new FakeWire().C("BEGIN").Z().C("INSERT 0 1").Z();   // no ROLLBACK answer: a failed cleanup
            PooledConnection pc = pool(f, new Events());
            java.util.concurrent.ExecutorService ex = java.util.concurrent.Executors.newSingleThreadExecutor();
            List<String> seen = new java.util.concurrent.CopyOnWriteArrayList<>();
            pc.addConnectionEventListener(new ConnectionEventListener() {
                void handOff(ConnectionEvent e, String what) {
                    seen.add(what + " lock=" + Thread.holdsLock(e.getSource()));
                    java.util.concurrent.Future<String> fu = ex.submit(() -> state(((PooledConnection) e.getSource())::getConnection));
                    try { seen.add(what + " hand-off " + fu.get(3, java.util.concurrent.TimeUnit.SECONDS)); }
                    catch (Exception x) { seen.add(what + " hand-off blocked"); }
                }
                @Override public void connectionClosed(ConnectionEvent e) { handOff(e, "closed"); }
                @Override public void connectionErrorOccurred(ConnectionEvent e) { handOff(e, "error"); }
            });
            pc.getConnection().close();
            Connection h = pc.getConnection();
            h.setAutoCommit(false);
            try (Statement s = h.createStatement()) { s.executeUpdate("INSERT INTO T VALUES (1)"); }
            state(h::close);
            ex.shutdownNow();
            check(seen.size() == 4 && seen.get(0).equals("closed lock=false") && !seen.get(1).contains("blocked")
                && seen.get(2).equals("error lock=false") && !seen.get(3).contains("blocked"),
                "listeners run with no pool monitor and can hand off: " + seen);
        }
        // (17) N-b (probe T5): a fatal error sends one connectionErrorOccurred.
        // The close after it sends no second event and does not throw.
        {
            FakeWire f = new FakeWire();   // no answer: the read hits the end of the stream (class 08)
            Events ev = new Events();
            PooledConnection pc = pool(f, ev);
            Connection h = pc.getConnection();
            try (Statement s = h.createStatement()) { s.execute("SELECT 1"); } catch (SQLException expected) { }
            check("no error".equals(state(h::close)), "close() after the event does not throw");
            check(ev.got.size() == 1 && ev.got.get(0).startsWith("error 08"), "one connectionErrorOccurred: " + ev.got);
        }
        // (18) N-c: a statement made while the handle closes is refused, and
        // never runs on the session of the next borrower.
        {
            FakeWire f = new FakeWire();
            PooledConnection pc = pool(f, new Events());
            Connection h = pc.getConnection();
            java.util.concurrent.CountDownLatch inHook = new java.util.concurrent.CountDownLatch(1);
            java.util.concurrent.CountDownLatch closedNow = new java.util.concurrent.CountDownLatch(1);
            SmartWirePooledConnection.beforeRegisterForTests = () -> {
                inHook.countDown();
                try { closedNow.await(5, java.util.concurrent.TimeUnit.SECONDS); } catch (InterruptedException ignore) { }
            };
            List<Object> made = new java.util.concurrent.CopyOnWriteArrayList<>();
            Thread x = new Thread(() -> { try { made.add(h.createStatement()); } catch (SQLException e) { made.add(e.getSQLState()); } });
            try {
                x.start();
                inHook.await(5, java.util.concurrent.TimeUnit.SECONDS);
                h.close();
                closedNow.countDown();
                x.join(5000);
            } finally {
                SmartWirePooledConnection.beforeRegisterForTests = null;
            }
            check(made.equals(List.of("08003")), "a statement made during the close is refused: " + made);
        }
        // (19) N-c: setCatalog and the handle close cannot interleave. Here the
        // close starts just before the SET goes out; it must wait, and then
        // restore the first catalog (before, the SET went out after the close).
        {
            FakeWire f = new FakeWire();
            place(f, "DB1", "DB1OWNER");
            f.C("SET VARIABLE").Z();                                        // SET CATALOG DB2
            f.C("SET VARIABLE").Z().C("SET VARIABLE").Z();                  // the restores
            PooledConnection pc = pool(f, new Events());
            Connection h = pc.getConnection();
            Thread[] a = new Thread[1];
            SmartWirePooledConnection.beforePlaceSetForTests = () -> {
                a[0] = new Thread(() -> state(h::close));
                a[0].start();
                try { a[0].join(1000); } catch (InterruptedException ignore) { }
            };
            try {
                h.setCatalog("DB2");
            } finally {
                SmartWirePooledConnection.beforePlaceSetForTests = null;
            }
            a[0].join(5000);
            List<String> q = f.queries();
            check(q.equals(List.of("SELECT CURRENT_CATALOG, CURRENT_SCHEMA", "SET CATALOG DB2", "SET CATALOG DB1", "SET SCHEMA DB1OWNER")),
                "the SET goes out before the close, and the close restores it: " + q);
        }
    }

    /** The answer to SELECT CURRENT_CATALOG, CURRENT_SCHEMA. */
    static FakeWire place(FakeWire f, String catalog, String schema) throws java.io.IOException {
        return f.P().T("CURRENT_CATALOG", "CURRENT_SCHEMA").D(catalog, schema).C("SELECT").Z();
    }

    static void sessionRestore() throws Exception {
        {
            FakeWire f = new FakeWire();
            place(f, "TESTDB", "S1OWNER");                                  // the first setCatalog reads both
            f.C("SET VARIABLE").Z();                                        // SET CATALOG OTHERDB
            f.C("SET VARIABLE").Z();                                        // SET SCHEMA S2
            f.C("SET VARIABLE").Z();                                        // SET CLIENT_APPLICATION_NAME
            f.C("SET VARIABLE").Z();                                        // SET SESSION READ ONLY
            for (int i = 0; i < 4; i++) f.C("SET VARIABLE").Z();            // the four restores
            f.C("SET VARIABLE").Z().C("SET VARIABLE").Z();                  // handle 2: SET SCHEMA, its restore
            Events ev = new Events();
            PooledConnection pc = pool(f, ev);
            Connection h = pc.getConnection();
            h.setCatalog("OTHERDB");
            h.setSchema("S2");
            h.setClientInfo("ApplicationName", "app1");
            h.setReadOnly(true);   // last: NPS refuses SET CATALOG in a read-only session
            check(f.queries().get(0).equals("SELECT CURRENT_CATALOG, CURRENT_SCHEMA") && f.queries().size() == 5,
                "one read of catalog and schema, before the first change: " + f.queries());
            int before = f.queries().size();
            h.close();
            List<String> restore = f.queries().subList(before, f.queries().size());
            check(restore.size() == 4 && restore.get(0).equals("SET SESSION READ WRITE") && restore.get(1).equals("SET CATALOG TESTDB")
                && restore.get(2).equals("SET SCHEMA S1OWNER") && restore.get(3).startsWith("SET CLIENT_APPLICATION_NAME"),
                "the handle close restores the session: " + restore);
            Connection h2 = pc.getConnection();
            check(!h2.isReadOnly(), "the next borrower is not read-only");
            check("TESTDB".equals(h2.getCatalog()), "the next borrower is in the first database: " + h2.getCatalog());
            check(h2.getClientInfo("ApplicationName") == null, "the next borrower has no ApplicationName: " + h2.getClientInfo("ApplicationName"));
            h2.setSchema("S3");   // the first values are known: no second read
            h2.close();
            List<String> q = f.queries();
            check(q.subList(q.size() - 2, q.size()).equals(List.of("SET SCHEMA S3", "SET SCHEMA S1OWNER")),
                "handle 2: the schema is restored again, with no new read: " + q);
            check(ev.got.equals(List.of("closed", "closed")), "events: " + ev.got);
        }
        // (10b) #1031 MUST-1 (second review, probe T1): setCatalog, then
        // setSchema. The schema to restore is the one of the FIRST database,
        // read before the SET CATALOG. Before, the driver read it at setSchema,
        // so in the other database, and restored "SET SCHEMA DB2OWNER" in DB1
        // for this and every later borrower. A setCatalog alone also restores
        // the schema: SET CATALOG gives the default schema of the database.
        {
            FakeWire f = new FakeWire();
            place(f, "DB1", "DB1OWNER");
            f.C("SET VARIABLE").Z().C("SET VARIABLE").Z();                  // SET CATALOG DB2, SET SCHEMA S2
            f.C("SET VARIABLE").Z().C("SET VARIABLE").Z();                  // the restores
            f.C("SET VARIABLE").Z();                                        // handle 2: SET CATALOG DB3
            f.C("SET VARIABLE").Z().C("SET VARIABLE").Z();                  // its restores
            Events ev = new Events();
            PooledConnection pc = pool(f, ev);
            Connection h = pc.getConnection();
            h.setCatalog("DB2");
            h.setSchema("S2");
            int before = f.queries().size();
            h.close();
            check(f.queries().subList(before, f.queries().size()).equals(List.of("SET CATALOG DB1", "SET SCHEMA DB1OWNER")),
                "setCatalog then setSchema: the schema of the first database is restored: " + f.queries());
            Connection h2 = pc.getConnection();
            h2.setCatalog("DB3");
            before = f.queries().size();
            h2.close();
            check(f.queries().subList(before, f.queries().size()).equals(List.of("SET CATALOG DB1", "SET SCHEMA DB1OWNER")),
                "setCatalog alone: catalog and schema are restored: " + f.queries());
            check(ev.got.equals(List.of("closed", "closed")), "events: " + ev.got);
        }
        {
            FakeWire f = new FakeWire();
            f.C("SET VARIABLE").Z();                       // SET SESSION READ ONLY
            f.E("restore refused").Z();                    // SET SESSION READ WRITE fails
            Events ev = new Events();
            PooledConnection pc = pool(f, ev);
            Connection h = pc.getConnection();
            h.setReadOnly(true);
            String st = state(h::close);
            check(!"no error".equals(st), "a failed restore: close() throws, got " + st);
            check(ev.got.size() == 1 && ev.got.get(0).startsWith("error"), "a failed restore: connectionErrorOccurred, got " + ev.got);
            check("08003".equals(state(pc::getConnection)), "a failed restore: getConnection refused with 08003");
        }
    }

    /**
     * (8) #1031 M1: the pool closes the handle while another thread runs a
     * statement of it. The close must wait for the run (it holds the query
     * lock from BEGIN to the end of the answer), then roll back. Before, the
     * close read "no transaction", switched auto-commit on, and the next
     * borrower ran inside the transaction of the previous borrower: its
     * auto-commit INSERT was rolled back at its own close.
     */
    static void closeDuringRun() throws Exception {
        FakeWire f = new FakeWire();
        f.C("BEGIN").Z().C("INSERT 0 1").Z();   // borrower 1, on thread B
        f.C("ROLLBACK").Z();                    // the handle close
        f.C("INSERT 0 1").Z();                  // borrower 2, auto-commit
        java.util.concurrent.CountDownLatch reached = new java.util.concurrent.CountDownLatch(1);
        java.util.concurrent.CountDownLatch open = new java.util.concurrent.CountDownLatch(1);
        f.gate(0, reached, open);               // the reader of thread B waits before the BEGIN answer
        Events ev = new Events();
        PooledConnection pc = pool(f, ev);
        Connection h = pc.getConnection();
        h.setAutoCommit(false);
        Statement st = h.createStatement();
        Thread b = new Thread(() -> {
            try { st.executeUpdate("INSERT INTO T VALUES (1)"); } catch (SQLException ignore) { /* the outcome of borrower 1 is not checked */ }
        });
        b.start();
        check(reached.await(10, java.util.concurrent.TimeUnit.SECONDS), "thread B is in its run");
        List<Throwable> closeErr = new java.util.concurrent.CopyOnWriteArrayList<>();
        Thread a = new Thread(() -> { try { h.close(); } catch (Throwable e) { closeErr.add(e); } });
        a.start();
        a.join(1000);
        boolean waited = a.isAlive();
        open.countDown();
        b.join(10000);
        a.join(10000);
        check(waited, "the handle close waits for the run of the other thread");
        check(!a.isAlive() && !b.isAlive() && closeErr.isEmpty(), "both threads end, the close has no error: " + closeErr);
        check(f.queries().equals(List.of("BEGIN", "INSERT INTO T VALUES (1)", "ROLLBACK")),
            "the close rolled back the run of borrower 1: " + f.queries());
        Connection h2 = pc.getConnection();
        SmartWireConnection phys = h2.unwrap(SmartWireConnection.class);
        check(h2.getAutoCommit() && !phys.inTransaction(), "borrower 2: auto-commit on, no transaction open");
        try (Statement s2 = h2.createStatement()) { s2.executeUpdate("INSERT INTO T VALUES (2)"); }
        h2.close();
        check(f.queries().equals(List.of("BEGIN", "INSERT INTO T VALUES (1)", "ROLLBACK", "INSERT INTO T VALUES (2)")),
            "the auto-commit INSERT of borrower 2 is not rolled back: " + f.queries());
        check(ev.got.equals(List.of("closed", "closed")), "events: " + ev.got);
        // The auto-commit reset of the pool refuses an open transaction and sends no COMMIT.
        FakeWire g = new FakeWire().C("BEGIN").Z().C("INSERT 0 1").Z().C("COMMIT").Z();
        SmartWireConnection c = g.connection();
        c.setAutoCommit(false);
        try (Statement s = c.createStatement()) { s.executeUpdate("INSERT INTO T VALUES (3)"); }
        check("25000".equals(state(c::autoCommitOnForPool)), "autoCommitOnForPool refuses an open transaction");
        check(!c.getAutoCommit() && c.inTransaction() && !g.queries().contains("COMMIT"),
            "autoCommitOnForPool committed nothing: " + g.queries());
    }
}
