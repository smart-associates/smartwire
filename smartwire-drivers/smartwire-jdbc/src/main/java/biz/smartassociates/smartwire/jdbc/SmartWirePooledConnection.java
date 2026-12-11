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
 *   <li>it rolls back an open transaction, so the next borrower never
 *       commits the work of another;</li>
 *   <li>it sets auto-commit on again (no transaction is open, so nothing
 *       commits) and clears the warnings;</li>
 *   <li>it sends connectionClosed to the listeners.</li>
 * </ol>
 * When a step fails, or the physical connection is closed, the listeners
 * get connectionErrorOccurred instead, and the pool must drop the
 * connection. Connection.close() then throws the error to the application,
 * and getConnection() refuses every new handle with SQLSTATE 08003 (#1031).
 * A connection-class error (SQLSTATE 08) of any call through the handle
 * also sends connectionErrorOccurred.
 *
 * <p>Statement pooling is not offered: the driver keeps no server-side
 * statements, so the statement event listeners are kept and never called.
 */
public class SmartWirePooledConnection implements javax.sql.PooledConnection {
    static final Logger LOG = Logger.getLogger(SmartWirePooledConnection.class.getName());

    private final SmartWireConnection physical;
    private final List<ConnectionEventListener> listeners = new CopyOnWriteArrayList<>();
    private final List<StatementEventListener> statementListeners = new CopyOnWriteArrayList<>();
    private Handle current;
    private boolean closed;
    /**
     * #1031: a handle cleanup failed, or the application aborted the
     * connection. The session can hold the work of a previous borrower
     * (an open transaction), so no new handle may use it: a commit() of
     * the next borrower would commit that work. The pool must drop it.
     */
    private boolean broken;

    // #1031: the session state that a borrower can change through the
    // Connection API. The first getConnection records read-only and
    // ApplicationName (the driver knows them, no round trip). The first
    // setCatalog or setSchema through a handle asks the server for the
    // value before the change. Each handle close restores what changed.
    private boolean sessionRecorded, initialReadOnly;
    private String initialApp, initialCatalog, initialSchema;
    private boolean catalogSet, schemaSet;

    SmartWirePooledConnection(SmartWireConnection physical) {
        this.physical = physical;
    }

    @Override
    public synchronized Connection getConnection() throws SQLException {
        if (closed || physical.isClosed())
            throw new SQLException("the pooled connection is closed", "08003");
        if (broken)
            throw new SQLException("the pooled connection is not usable: an earlier handle cleanup failed or the"
                + " application aborted it; the pool must drop it", "08003");
        // JDBC: one logical handle at a time. A new handle closes the old one
        // (with its cleanup, but with no event: the pool asked for the new one).
        // #1031: when that cleanup fails, no new handle is given (see broken).
        if (current != null) {
            SQLException err = current.closeHandle(false);
            if (err != null)
                throw new SQLException("the pooled connection is not usable: the cleanup of the previous handle failed: "
                    + err.getMessage(), "08003", err);
        }
        if (!sessionRecorded) {
            initialReadOnly = physical.isReadOnly();
            initialApp = physical.getClientInfo(SmartWireConnection.APP_INFO);
            sessionRecorded = true;
        }
        Handle h = new Handle();
        h.proxy = (Connection) Proxy.newProxyInstance(SmartWirePooledConnection.class.getClassLoader(),
            new Class<?>[]{Connection.class}, h);
        current = h;
        return h.proxy;
    }

    @Override
    public synchronized void close() throws SQLException {
        if (closed) return;
        closed = true;
        if (current != null) {
            Handle h = current;
            current = null;
            h.closed = true;   // no cleanup: the physical close below drains and the server rolls back
        }
        physical.close();      // #188: SmartWireConnection.close reads open sets to their end first
    }

    @Override public void addConnectionEventListener(ConnectionEventListener l) { if (l != null) listeners.add(l); }
    @Override public void removeConnectionEventListener(ConnectionEventListener l) { listeners.remove(l); }
    @Override public void addStatementEventListener(StatementEventListener l) { if (l != null) statementListeners.add(l); }
    @Override public void removeStatementEventListener(StatementEventListener l) { statementListeners.remove(l); }

    private void fireClosed() {
        ConnectionEvent ev = new ConnectionEvent(this);
        for (ConnectionEventListener l : listeners) l.connectionClosed(ev);
    }

    private void fireError(SQLException e) {
        ConnectionEvent ev = new ConnectionEvent(this, e);
        for (ConnectionEventListener l : listeners) l.connectionErrorOccurred(ev);
    }

    /** A connection-class error, or any error after which the physical connection is closed. */
    private boolean fatal(SQLException e) {
        String st = e.getSQLState();
        return (st != null && st.startsWith("08")) || physical.isClosed();
    }

    /** The logical handle. Every call goes to the physical connection until the handle closes. */
    private final class Handle implements InvocationHandler {
        volatile boolean closed;
        /** The Connection that the application holds for this handle. */
        Connection proxy;
        /** The statements of this handle; closed with the handle. */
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
                synchronized (SmartWirePooledConnection.this) {
                    if (!closed) err = closeHandle(true);
                }
                // #1031 (JDBC javadoc of connectionErrorOccurred): the driver
                // tells the pool first, then throws the error to the application.
                // Before, a failed cleanup returned from close() as a success.
                if (err != null) throw err;
                return null;
            }
            if ("isClosed".equals(name) && m.getParameterCount() == 0) return closed || physical.isClosed();
            // JDBC: isValid on a closed connection gives false, never an error.
            if ("isValid".equals(name) && closed) return false;
            if (closed) throw new SQLException("the connection handle is closed", "08003");
            if ("abort".equals(name)) {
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
            Object r = call(physical, m, args);
            if (r instanceof Statement) return statementProxy((Statement) r, m.getReturnType());
            if (r instanceof DatabaseMetaData) return metaProxy((DatabaseMetaData) r);
            return r;
        }

        private Object call(Object target, Method m, Object[] args) throws Throwable {
            try {
                return m.invoke(target, args);
            } catch (InvocationTargetException ite) {
                Throwable t = ite.getCause();
                if (t instanceof SQLException && fatal((SQLException) t)) fireError((SQLException) t);
                throw t;
            }
        }

        /** Statement.getConnection must give the handle, never the physical connection. */
        private Object statementProxy(Statement s, Class<?> type) {
            Class<?> iface = CallableStatement.class.isAssignableFrom(type) ? CallableStatement.class
                : PreparedStatement.class.isAssignableFrom(type) ? PreparedStatement.class : Statement.class;
            // #1031: ResultSet.getStatement() gives the statement of the driver, not
            // this proxy. Its getConnection() must give the handle too: a close of
            // the physical connection would end the pooled connection.
            if (s instanceof SmartWireStatement) ((SmartWireStatement) s).handle = proxy;
            synchronized (statements) {
                // Keep only open statements, so a long-lived handle does not grow the list.
                statements.removeIf(x -> x instanceof SmartWireStatement && ((SmartWireStatement) x).isClosed());
                statements.add(s);
            }
            return Proxy.newProxyInstance(SmartWirePooledConnection.class.getClassLoader(), new Class<?>[]{iface},
                (p, m, a) -> {
                    if (m.getDeclaringClass() == Object.class) {
                        switch (m.getName()) {
                            case "equals": return p == a[0];
                            case "hashCode": return System.identityHashCode(p);
                            default: return "SmartWirePooledConnection statement " + s;
                        }
                    }
                    if ("getConnection".equals(m.getName()) && m.getParameterCount() == 0) {
                        if (closed) throw new SQLException("the connection handle is closed", "08003");
                        return proxy;
                    }
                    if (unwrapsToProxy(p, m, a)) return p;   // #1031: unwrap(Statement.class) gives this proxy
                    return call(s, m, a);
                });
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
         * connection reads the value of the server first, so that the
         * handle close can restore it for the next borrower. SET CATALOG
         * also sets the default schema of that database, so a change of the
         * catalog alone needs no schema restore.
         */
        private Object setPlace(String name, Method m, Object[] args) throws Throwable {
            synchronized (SmartWirePooledConnection.this) {
                if (closed) throw new SQLException("the connection handle is closed", "08003");
                try {
                    if ("setCatalog".equals(name) && initialCatalog == null) initialCatalog = physical.serverCatalog();
                    if ("setSchema".equals(name) && initialSchema == null) initialSchema = physical.getSchema();
                } catch (SQLException e) {
                    if (fatal(e)) fireError(e);
                    throw e;
                }
                if ("setCatalog".equals(name) ? initialCatalog == null : initialSchema == null)
                    throw new SQLException(name + " through a pooled handle: the server did not report the current value,"
                        + " so the handle close could not restore it; nothing was changed", "HY000");
            }
            Object r = call(physical, m, args);
            synchronized (SmartWirePooledConnection.this) {
                if ("setCatalog".equals(name)) catalogSet = true; else schemaSet = true;
            }
            return r;
        }

        /**
         * #1031: give the next borrower the session of the first handle:
         * read-only, catalog, schema and ApplicationName, where a handle
         * changed them through the Connection API. SET commands in SQL text
         * are not reset (README). Caller holds the pool lock and queryLock,
         * outside any transaction.
         */
        private void restoreSession() throws SQLException {
            if (!sessionRecorded) return;
            // NPS refuses SET CATALOG in a read-only session (live, NPS 11.2):
            // switch read-write on first, and read-only on last.
            if (physical.isReadOnly() && !initialReadOnly) physical.setReadOnly(false);
            if (catalogSet) {
                physical.setCatalog(initialCatalog);
                catalogSet = false;
            }
            if (schemaSet) {
                physical.setSchema(initialSchema);
                schemaSet = false;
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
         * the pooled-connection lock. Returns the error of a failed cleanup
         * (the listeners got connectionErrorOccurred), or null.
         */
        SQLException closeHandle(boolean event) {
            closed = true;
            if (current == this) current = null;
            List<Statement> all;
            synchronized (statements) { all = new ArrayList<>(statements); statements.clear(); }
            SQLException err = null;
            try {
                for (Statement s : all) s.close();   // each drains its own open set (#816), never a socket close
                // #1031: another thread can still run a statement of this handle.
                // Its run holds queryLock from BEGIN to the end of its answer. So
                // the check of the transaction, the ROLLBACK and the auto-commit
                // reset are one step under that lock: the close waits for the run,
                // and no transaction can open between the check and the reset.
                // Without the lock the next borrower got auto-commit on inside the
                // transaction of the previous borrower.
                synchronized (physical.queryLock) {
                    if (physical.isClosed()) throw new SQLException("the physical connection is closed", "08003");
                    if (physical.inTransaction()) physical.rollback();
                    // setAutoCommit(true) commits an open transaction (JDBC). After
                    // the ROLLBACK none may be open; if one is, the pool must drop it.
                    if (physical.inTransaction())
                        throw new SQLException("a transaction is still open after the ROLLBACK of the handle close", "25000");
                    restoreSession();   // #1031: a failure here makes the connection broken, as any cleanup step
                    physical.autoCommitOnForPool();   // refuses (never commits) when a transaction is open
                    physical.clearWarnings();
                }
            } catch (SQLException e) {
                err = e;
            } catch (RuntimeException e) {
                err = new SQLException("the cleanup of the connection handle failed: " + e, "08006", e);
            }
            if (err != null) {
                broken = true;   // #1031: set before the event, so a listener that asks for a handle is refused
                LOG.warning("the cleanup of a closed connection handle failed; the pool must drop the connection: " + err.getMessage());
                fireError(err);
                return err;
            }
            if (event) fireClosed();
            return null;
        }
    }
}
