package biz.smartassociates.smartwire.jdbc;

import java.lang.reflect.InvocationHandler;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.lang.reflect.Proxy;
import java.sql.CallableStatement;
import java.sql.Connection;
import java.sql.DatabaseMetaData;
import java.sql.PreparedStatement;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.logging.Logger;
import javax.sql.ConnectionEvent;
import javax.sql.ConnectionEventListener;
import javax.sql.StatementEventListener;

/**
 * A {@link javax.sql.PooledConnection} (#989): one physical NPS connection
 * that a pool lends out as a series of logical {@link Connection} handles.
 *
 * <p>The close of a logical handle keeps the physical connection open for
 * the next borrower, and makes it clean first:
 * <ol>
 *   <li>it closes every statement of the handle. A statement reads the rest
 *       of its open result set and drops it (#816), because a client close
 *       under a running answer restarts NPS 7.2 (#188). An open set left on
 *       the socket would also be read into the memory of the next borrower;</li>
 *   <li>when a statement of the handle still runs on another thread, it
 *       sends the cancel request and waits for the end of the run within
 *       the cancel and drain deadlines (#188, as Connection.close does);</li>
 *   <li>it rolls back an open transaction, so the next borrower never
 *       commits the work of another;</li>
 *   <li>it restores read-only, catalog, schema and ApplicationName where
 *       the handle changed them through the Connection API;</li>
 *   <li>it sets auto-commit on again (no transaction is open, so nothing
 *       commits) and clears the warnings;</li>
 *   <li>it sends connectionClosed to the listeners.</li>
 * </ol>
 * When a step fails, or the physical connection is closed, the listeners
 * get connectionErrorOccurred instead, and the pool must drop the
 * connection. Connection.close() then throws the error to the application,
 * and getConnection() refuses every new handle with SQLSTATE 08003 (#1031).
 * A connection-class error (SQLSTATE 08) of any call through the handle
 * also sends connectionErrorOccurred. The pooled connection sends
 * connectionErrorOccurred once: a later failure of the same dead
 * connection sends no second event. Connection.close() throws the error of
 * its own failed cleanup, also when another thread (abort()) sent the one
 * event first. It does not throw only when the connection was already
 * broken before the close started.
 * The listeners are called with no lock of the driver held, so a listener
 * can hand the connection to another thread.
 *
 * <p>Statement pooling is not offered: the driver keeps no server-side
 * statements, so the statement event listeners are kept and never called.
 */
public class SmartWirePooledConnection implements javax.sql.PooledConnection {
    static final Logger LOG = Logger.getLogger(SmartWirePooledConnection.class.getName());

    private final SmartWireConnection physical;
    private final List<ConnectionEventListener> listeners = new CopyOnWriteArrayList<>();
    private final List<StatementEventListener> statementListeners = new CopyOnWriteArrayList<>();
    /** The handle that is lent out. Written under the pool monitor. */
    private volatile Handle current;
    /** #1031: volatile, because close() reads and sets it without the pool monitor. */
    private volatile boolean closed;
    private final AtomicBoolean closeStarted = new AtomicBoolean();
    /**
     * #1031: a handle cleanup failed, the application aborted the
     * connection, or a connection-class error came. The session can hold the
     * work of a previous borrower (an open transaction), so no new handle may
     * use it: a commit() of the next borrower would commit that work. The
     * pool must drop it.
     */
    private volatile boolean broken;
    /** #1031: connectionErrorOccurred was sent; the pool sees one event per dead connection. */
    private final AtomicBoolean errorSent = new AtomicBoolean();

    // #1031: the session state that a borrower can change through the
    // Connection API. Under the pool monitor. The first getConnection records
    // read-only and ApplicationName (the driver knows them, no round trip).
    // The first setCatalog or setSchema through a handle asks the server for
    // the catalog AND the schema together, before either changes. Each handle
    // close restores what changed.
    private boolean sessionRecorded, initialReadOnly, placeRecorded;
    private String initialApp, initialCatalog, initialSchema;
    private boolean catalogSet, placeSet;

    /** Tests: runs inside setPlace, under the pool monitor, before the SET goes out. */
    static volatile Runnable beforePlaceSetForTests;
    /** Tests: runs in createStatement and prepareStatement before the new statement is registered. */
    static volatile Runnable beforeRegisterForTests;
    /** Tests: runs in the handle close after a failed cleanup, before the error event. */
    static volatile Runnable beforeCloseErrorEventForTests;

    SmartWirePooledConnection(SmartWireConnection physical) {
        this.physical = physical;
    }

    @Override
    public Connection getConnection() throws SQLException {
        SQLException failed = null;
        Handle h = null;
        synchronized (this) {
            if (closed || physical.isClosed())
                throw new SQLException("the pooled connection is closed", "08003");
            if (broken)
                throw new SQLException("the pooled connection is not usable: an earlier handle cleanup failed, the"
                    + " application aborted it, or the connection failed; the pool must drop it", "08003");
            // JDBC: one logical handle at a time. A new handle closes the old one
            // (with its cleanup, but with no connectionClosed: the pool asked for
            // the new one). #1031: when that cleanup fails, no new handle is given.
            if (current != null) failed = current.closeHandle();
            if (failed == null) {
                if (!sessionRecorded) {
                    initialReadOnly = physical.isReadOnly();
                    initialApp = physical.getClientInfo(SmartWireConnection.APP_INFO);
                    sessionRecorded = true;
                }
                h = new Handle();
                h.proxy = (Connection) Proxy.newProxyInstance(SmartWirePooledConnection.class.getClassLoader(),
                    new Class<?>[]{Connection.class, SmartWireCatalog.class, SmartWireSession.class, SmartWireLoad.class}, h);   // #956, section 6: unwrap gives the handle
                current = h;
            }
        }
        if (failed != null) {
            fireError(failed);   // #1031: after the monitor is released
            throw new SQLException("the pooled connection is not usable: the cleanup of the previous handle failed: "
                + failed.getMessage(), "08003", failed);
        }
        return h.proxy;
    }

    /**
     * #1031: no pool monitor here. A handle close can wait under the monitor
     * for a statement of another thread. The physical close must start at
     * once: it cancels that statement (#188), and so it ends the wait.
     */
    @Override
    public void close() throws SQLException {
        if (!closeStarted.compareAndSet(false, true)) return;
        closed = true;
        Handle h = current;
        if (h != null) h.closed = true;   // no cleanup: the physical close below drains and the server rolls back
        physical.close();      // #188: SmartWireConnection.close cancels a running statement and reads open sets first
    }

    @Override public void addConnectionEventListener(ConnectionEventListener l) { if (l != null) listeners.add(l); }
    @Override public void removeConnectionEventListener(ConnectionEventListener l) { listeners.remove(l); }
    @Override public void addStatementEventListener(StatementEventListener l) { if (l != null) statementListeners.add(l); }
    @Override public void removeStatementEventListener(StatementEventListener l) { statementListeners.remove(l); }

    /** Never call it under the pool monitor (#1031: a listener can hand the check-in to another thread). */
    private void fireClosed() {
        ConnectionEvent ev = new ConnectionEvent(this);
        for (ConnectionEventListener l : listeners) l.connectionClosed(ev);
    }

    /**
     * Never call it under the pool monitor. Marks the connection broken and
     * sends connectionErrorOccurred, once for the life of the pooled
     * connection (#1031). Returns false when an event was sent before.
     */
    private boolean fireError(SQLException e) {
        broken = true;
        if (!errorSent.compareAndSet(false, true)) return false;
        ConnectionEvent ev = new ConnectionEvent(this, e);
        for (ConnectionEventListener l : listeners) l.connectionErrorOccurred(ev);
        return true;
    }

    /** A connection-class error, or any error after which the physical connection is closed. */
    private boolean fatal(SQLException e) {
        String st = e.getSQLState();
        return (st != null && st.startsWith("08")) || physical.isClosed();
    }

    /** The logical handle. Every call goes to the physical connection until the handle closes. */
    private final class Handle implements InvocationHandler {
        volatile boolean closed;
        /** #1031: the cleanup of this handle runs; abort() is still allowed. */
        volatile boolean cleanup;
        /** The Connection that the application holds for this handle. */
        Connection proxy;
        /** The statements of this handle; closed with the handle. closed is set under this lock too. */
        private final List<Statement> statements = new ArrayList<>();

        @Override
        public Object invoke(Object proxy, Method m, Object[] args) throws Throwable {
            String name = m.getName();
            if (m.getDeclaringClass() == Object.class) {
                switch (name) {
                    case "equals": return proxy == args[0];
                    case "hashCode": return System.identityHashCode(proxy);
                    case "toString": return "SmartWirePooledConnection handle" + (closed ? " (closed)" : "");
                    default: return m.invoke(this, args);
                }
            }
            if ("close".equals(name) && m.getParameterCount() == 0) {
                SQLException err = null;
                boolean done = false;
                boolean brokenBefore = false;
                synchronized (SmartWirePooledConnection.this) {
                    if (!closed) { brokenBefore = broken; err = closeHandle(); done = true; }
                }
                // #1031: the events go out after the monitor is released (a
                // listener may hand the connection to another thread). JDBC
                // javadoc of connectionErrorOccurred: the pool hears first, then
                // the application gets the error.
                if (err != null) {
                    Runnable hook = beforeCloseErrorEventForTests;
                    if (hook != null) hook.run();
                    boolean sent = fireError(err);
                    // The rule: only the listener event is once-only. close() throws
                    // the error of its own failed cleanup, also when another thread
                    // (abort(), a fatal error) sent the one event first. Before, the
                    // throw depended on which thread won the event, so the same abort
                    // during the same failed cleanup gave HYT00 or no error at random.
                    // close() is silent only when the connection was broken BEFORE
                    // this close started: then the application and the pool already
                    // got the error that broke it, and the failed cleanup is only its
                    // result (a close on a dead connection must not mask that error).
                    if (sent || !brokenBefore) throw err;
                    return null;
                }
                if (done) fireClosed();
                return null;
            }
            if ("isClosed".equals(name) && m.getParameterCount() == 0) return closed || physical.isClosed();
            // JDBC: isValid on a closed connection gives false, never an error.
            if ("isValid".equals(name) && closed) return false;
            boolean abort = "abort".equals(name);
            // #1031: abort() during the cleanup of this handle is allowed: it ends
            // the physical connection, and so the wait of the cleanup.
            if (closed && !(abort && cleanup)) throw new SQLException("the connection handle is closed", "08003");
            if (abort) {
                // The pool must drop a connection that the application aborts.
                Object r = call(physical, m, args);   // a null executor throws here, and nothing changes
                // #1031: the physical close runs on the executor and ends a running
                // query first. Then the pool lock: a getConnection() must not give a
                // handle on the aborted connection, and current must not keep this handle.
                synchronized (SmartWirePooledConnection.this) {
                    closed = true;
                    broken = true;
                    if (current == this) current = null;
                }
                fireError(new SQLException("the application aborted the connection", "08003"));
                return r;
            }
            // unwrap(Connection.class) gives the handle: the physical connection
            // must not reach the application, or its close would end the pooled connection.
            if ("unwrap".equals(name) && args != null && args.length == 1 && ((Class<?>) args[0]).isInstance(proxy)) return proxy;
            if (("setCatalog".equals(name) || "setSchema".equals(name)) && m.getParameterCount() == 1)
                return setPlace(name, m, args);
            if ("transaction".equals(name) && m.getDeclaringClass() == SmartWireSession.class) {
                // Section 6 (item 16): the work gets this handle, never the
                // physical connection: its statements belong to the handle and
                // close with it, and a close of the work's connection is a handle close.
                try {
                    return physical.runTransaction(this.proxy, (SmartWireSession.Work<?>) args[0]);
                } catch (SQLException e) {
                    if (fatal(e)) fireError(e);
                    throw e;
                }
            }
            Object r = call(physical, m, args);
            if (r instanceof Statement) {
                Runnable hook = beforeRegisterForTests;
                if (hook != null) hook.run();
                return statementProxy((Statement) r, m.getReturnType());
            }
            if (r instanceof DatabaseMetaData) return metaProxy((DatabaseMetaData) r);
            return r;
        }

        private Object call(Object target, Method m, Object[] args) throws Throwable {
            try {
                return callRaw(target, m, args);
            } catch (SQLException e) {
                if (fatal(e)) fireError(e);
                throw e;
            }
        }

        /** The call with no event: a caller under the pool monitor sends the event after it releases it. */
        private Object callRaw(Object target, Method m, Object[] args) throws Throwable {
            try {
                return m.invoke(target, args);
            } catch (InvocationTargetException ite) {
                throw ite.getCause();
            }
        }

        /** Statement.getConnection must give the handle, never the physical connection. */
        private Object statementProxy(Statement s, Class<?> type) throws SQLException {
            Class<?> iface = CallableStatement.class.isAssignableFrom(type) ? CallableStatement.class
                : PreparedStatement.class.isAssignableFrom(type) ? PreparedStatement.class : Statement.class;
            Statement p = (Statement) Proxy.newProxyInstance(SmartWirePooledConnection.class.getClassLoader(),
                new Class<?>[]{iface, SmartWireStatus.class},   // section 6: unwrap(SmartWireStatus.class) gives this proxy
                (px, m, a) -> {
                    if (m.getDeclaringClass() == Object.class) {
                        switch (m.getName()) {
                            case "equals": return px == a[0];
                            case "hashCode": return System.identityHashCode(px);
                            default: return "SmartWirePooledConnection statement " + s;
                        }
                    }
                    if ("getConnection".equals(m.getName()) && m.getParameterCount() == 0) {
                        if (closed) throw new SQLException("the connection handle is closed", "08003");
                        return proxy;
                    }
                    if (unwrapsToProxy(px, m, a)) return px;   // #1031: unwrap(Statement.class) gives this proxy
                    return call(s, m, a);
                });
            // #1031: ResultSet.getStatement() gives this proxy, and the
            // getConnection() of the statement of the driver gives the handle:
            // a close of the physical connection would end the pooled connection.
            if (s instanceof SmartWireStatement) {
                ((SmartWireStatement) s).handle = proxy;
                ((SmartWireStatement) s).facade = p;
            }
            synchronized (statements) {
                // #1031: the close sets closed and takes its list under this lock.
                // A statement made while the handle closes is refused, so it can
                // never run on the session of the next borrower.
                if (closed) {
                    s.close();
                    throw new SQLException("the connection handle is closed", "08003");
                }
                // Keep only open statements, so a long-lived handle does not grow the list.
                statements.removeIf(x -> x instanceof SmartWireStatement && ((SmartWireStatement) x).isClosed());
                statements.add(s);
            }
            return p;
        }

        private Object metaProxy(DatabaseMetaData md) {
            return Proxy.newProxyInstance(SmartWirePooledConnection.class.getClassLoader(), new Class<?>[]{DatabaseMetaData.class},
                (p, m, a) -> {
                    if (m.getDeclaringClass() == Object.class) {
                        switch (m.getName()) {
                            case "equals": return p == a[0];
                            case "hashCode": return System.identityHashCode(p);
                            default: return "SmartWirePooledConnection metadata " + md;
                        }
                    }
                    // #1031: the metadata of a closed handle would run its queries on
                    // the session of the next borrower (inside that transaction). So
                    // every call after the close fails, as a call on the handle does.
                    if (closed) throw new SQLException("the connection handle is closed", "08003");
                    if ("getConnection".equals(m.getName()) && m.getParameterCount() == 0) return proxy;
                    if (unwrapsToProxy(p, m, a)) return p;
                    return call(md, m, a);
                });
        }

        /**
         * #1031: setCatalog or setSchema. The first one of the pooled
         * connection reads the catalog and the schema of the server in one
         * query, before either changes, so that the handle close can restore
         * both. The closed check, the read, the SET and the flags are one step
         * under the pool monitor, as the handle close is: a SET can never go
         * out after the close restored the session.
         */
        private Object setPlace(String name, Method m, Object[] args) throws Throwable {
            Throwable fail = null;
            Object r = null;
            synchronized (SmartWirePooledConnection.this) {
                if (closed) throw new SQLException("the connection handle is closed", "08003");
                try {
                    if (!placeRecorded) {
                        String[] place = physical.serverPlace();
                        if (place == null || place[0] == null || place[1] == null)
                            throw new SQLException(name + " through a pooled handle: the server did not report the current"
                                + " catalog and schema, so the handle close could not restore them; nothing was changed", "HY000");
                        initialCatalog = place[0].trim();
                        initialSchema = place[1].trim();
                        placeRecorded = true;
                    }
                    Runnable hook = beforePlaceSetForTests;
                    if (hook != null) hook.run();
                    r = callRaw(physical, m, args);
                    placeSet = true;
                    if ("setCatalog".equals(name)) catalogSet = true;
                } catch (Throwable t) {
                    fail = t;
                }
            }
            if (fail != null) {
                if (fail instanceof SQLException && fatal((SQLException) fail)) fireError((SQLException) fail);
                throw fail;
            }
            return r;
        }

        /**
         * #1031: give the next borrower the session of the first handle:
         * read-only, catalog, schema and ApplicationName, where a handle
         * changed them through the Connection API. SET commands in SQL text
         * are not reset (README). Caller holds the pool monitor and queryLock,
         * outside any transaction.
         */
        private void restoreSession() throws SQLException {
            if (!sessionRecorded) return;
            // NPS refuses SET CATALOG in a read-only session (live, NPS 11.2):
            // switch read-write on first, and read-only on last.
            if (physical.isReadOnly() && !initialReadOnly) physical.setReadOnly(false);
            if (placeSet) {
                if (catalogSet) physical.setCatalog(initialCatalog);
                // Also after SET CATALOG: it gives the default schema of the
                // database, which need not be the schema of the first handle.
                physical.setSchema(initialSchema);
                catalogSet = false;
                placeSet = false;
            }
            if (!java.util.Objects.equals(physical.getClientInfo(SmartWireConnection.APP_INFO), initialApp))
                physical.setClientInfo(SmartWireConnection.APP_INFO, initialApp);
            if (physical.isReadOnly() != initialReadOnly) physical.setReadOnly(initialReadOnly);
        }

        /** unwrap(iface) for an interface that the proxy p implements: give p, never the object of the driver. */
        private boolean unwrapsToProxy(Object p, Method m, Object[] a) {
            return "unwrap".equals(m.getName()) && a != null && a.length == 1 && a[0] instanceof Class && ((Class<?>) a[0]).isInstance(p);
        }

        /**
         * The cleanup of a logical close (see the class comment). Caller holds
         * the pool monitor. Returns the error of a failed cleanup, or null.
         * It sends no event: the caller sends it after it releases the
         * monitor (#1031).
         */
        SQLException closeHandle() {
            cleanup = true;   // before closed: abort() stays allowed during the whole cleanup
            List<Statement> all;
            synchronized (statements) {
                closed = true;   // under this lock: see statementProxy
                all = new ArrayList<>(statements);
                statements.clear();
            }
            if (current == this) current = null;
            SQLException err = null;
            try {
                // #1031: a statement of this handle can still run on another
                // thread, and its run holds queryLock until its answer ends.
                // Cancel it first (#188), so the wait below is bounded by the
                // cancel and drain deadlines. With no cancel key the run cannot
                // be cancelled: after the deadlines the cleanup fails, and the
                // pool drops the connection. The socket is never closed here.
                if (!physical.cancelForHandleClose(all))
                    throw new SQLException("a statement of the closed handle still runs on another thread after the"
                        + " cancel and drain deadlines; the pool must drop the connection", "HYT00");
                for (Statement s : all) s.close();   // each drains its own open set (#816), never a socket close
                // #1031: the check of the transaction, the ROLLBACK, the session
                // restore and the auto-commit reset are one step under queryLock:
                // no statement of another thread can open a transaction between
                // the check and the reset. Without the lock the next borrower got
                // auto-commit on inside the transaction of the previous borrower.
                synchronized (physical.queryLock) {
                    if (physical.isClosed()) throw new SQLException("the physical connection is closed", "08003");
                    if (physical.inTransaction()) physical.rollback();
                    // setAutoCommit(true) commits an open transaction (JDBC). After
                    // the ROLLBACK none may be open; if one is, the pool must drop it.
                    if (physical.inTransaction())
                        throw new SQLException("a transaction is still open after the ROLLBACK of the handle close", "25000");
                    restoreSession();   // a failure here makes the connection broken, as any cleanup step
                    physical.autoCommitOnForPool();   // refuses (never commits) when a transaction is open
                    physical.clearWarnings();
                }
            } catch (SQLException e) {
                err = e;
            } catch (RuntimeException e) {
                err = new SQLException("the cleanup of the connection handle failed: " + e, "08006", e);
            } finally {
                cleanup = false;
            }
            if (err != null) {
                broken = true;   // set before the event, so a listener that asks for a handle is refused
                LOG.warning("the cleanup of a closed connection handle failed; the pool must drop the connection: " + err.getMessage());
            }
            return err;
        }
    }
}
