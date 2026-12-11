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
            }
            h.close();
            Connection h2 = pc.getConnection();
            check("08003".equals(state(md::getCatalogs)), "metadata of a closed handle: 08003");
            check("08003".equals(state(md::getConnection)), "metadata getConnection of a closed handle: 08003");
            check(f.queries().equals(List.of("SELECT 1")), "the metadata of the closed handle sent nothing: " + f.queries());
            check(!h2.isClosed(), "the next handle stays open");
        }
        sessionRestore();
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
    static void sessionRestore() throws Exception {
        {
            FakeWire f = new FakeWire();
            f.C("SET VARIABLE").Z();                                        // SET SESSION READ ONLY
            f.select("CURRENT_CATALOG", "TESTDB").Z().C("SET VARIABLE").Z(); // SELECT CURRENT_CATALOG, SET CATALOG
            f.select("CURRENT_SCHEMA", "ADMIN").Z().C("SET VARIABLE").Z();   // SELECT CURRENT_SCHEMA, SET SCHEMA
            f.C("SET VARIABLE").Z();                                        // SET CLIENT_APPLICATION_NAME
            for (int i = 0; i < 4; i++) f.C("SET VARIABLE").Z();            // the four restores
            f.C("SET VARIABLE").Z().C("SET VARIABLE").Z();                  // handle 2: SET SCHEMA, its restore
            Events ev = new Events();
            PooledConnection pc = pool(f, ev);
            Connection h = pc.getConnection();
            h.setReadOnly(true);
            h.setCatalog("OTHERDB");
            h.setSchema("S2");
            h.setClientInfo("ApplicationName", "app1");
            int before = f.queries().size();
            h.close();
            List<String> restore = f.queries().subList(before, f.queries().size());
            check(restore.size() == 4 && restore.get(0).equals("SET SESSION READ WRITE") && restore.get(1).equals("SET CATALOG TESTDB")
                && restore.get(2).equals("SET SCHEMA ADMIN") && restore.get(3).startsWith("SET CLIENT_APPLICATION_NAME"),
                "the handle close restores the session: " + restore);
            Connection h2 = pc.getConnection();
            check(!h2.isReadOnly(), "the next borrower is not read-only");
            check("TESTDB".equals(h2.getCatalog()), "the next borrower is in the first database: " + h2.getCatalog());
            check(h2.getClientInfo("ApplicationName") == null, "the next borrower has no ApplicationName: " + h2.getClientInfo("ApplicationName"));
            h2.setSchema("S3");   // the first value is known: no second SELECT CURRENT_SCHEMA
            h2.close();
            List<String> q = f.queries();
            check(q.subList(q.size() - 2, q.size()).equals(List.of("SET SCHEMA S3", "SET SCHEMA ADMIN")),
                "handle 2: the schema is restored again, with no new read: " + q);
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
