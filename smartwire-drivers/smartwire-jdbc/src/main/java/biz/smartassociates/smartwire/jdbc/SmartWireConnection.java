package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.io.IOException;
import java.sql.*;
import java.util.Map;
import java.util.Properties;
import java.util.concurrent.Executor;

/**
 * A live JDBC {@link Connection} to a Netezza (NPS) database, backed by the
 * pure-Java wire client {@link WireConnection}.
 *
 * <p>NPS runs every statement in its own implicit transaction and the simple
 * query channel this driver uses is effectively auto-commit; we therefore
 * report auto-commit = true and treat commit/rollback as no-ops rather than
 * pretending to offer manual transaction control we don't yet drive over the
 * wire. Transaction blocks (BEGIN/COMMIT as SQL) still work if issued
 * explicitly by the caller.
 *
 * <p>Only statement creation, metadata basics, and lifecycle are implemented;
 * {@link PreparedStatement}, savepoints, LOB factories, and the rest throw
 * {@link SQLFeatureNotSupportedException} until later increments.
 */
final class SmartWireConnection implements Connection {

    private final WireConnection wire;
    private final String database;
    private boolean closed;
    private boolean autoCommit = true;

    static final java.util.logging.Logger LOG =
        java.util.logging.Logger.getLogger("biz.smartassociates.smartwire.jdbc");

    /** #102: the default query timeout in seconds from the session setting
     *  query_timeout (0 = no limit). A statement copies it at creation. */
    private final int defaultQueryTimeout;
    /** #102 section 7: the statement of THIS connection that runs now, or
     *  null. A cancel is sent only while it is set, under cancelLock. */
    private SmartWireStatement running;
    /** 9.6.2: the id of the current run (0 = none) and the id counter. */
    private long runId, runSeq;
    private final Object cancelLock = new Object();
    /** Tests: runs outside the cancel lock, just before the cancel socket opens. */
    static volatile Runnable beforeCancelSendForTests;
    private boolean plainCancelWarned;

    SmartWireConnection(SmartWireDriver.Params p) throws SQLException {
        this(p, new SessionSettings.Sources());
    }

    SmartWireConnection(SmartWireDriver.Params p, SessionSettings.Sources sources) throws SQLException {
        this.database = p.database;
        // #102: resolve and check every setting BEFORE the socket opens, so a
        // configuration error costs no login.
        SessionSettings.Resolved settings = SessionSettings.resolve(sources, p.session, p.host, p.port, p.database);
        this.defaultQueryTimeout = settings.queryTimeoutSeconds;
        this.wire = new WireConnection();
        // Set before connect(): the KRB5 branch inside connect() reads these
        // fields the moment the server asks for AUTH_REQ_KRB5, so they must
        // be populated ahead of the call, not after.
        this.wire.krb5Keytab = p.krb5Keytab;
        this.wire.sslVerify = p.sslVerify;
        this.wire.sslRootCert = p.sslRootCert;
        this.wire.localDataDir = p.localDataDir;
        this.wire.krb5Principal = p.krb5Principal;
        this.wire.kerberos = p.kerberos;
        this.wire.remoteSourceRewrite = p.remoteSourceRewrite;
        this.wire.winSsoHelper = p.winSsoHelper;
        this.wire.winSsoHelperPath = p.winSsoHelperPath;
        try {
            wire.connect(p.host, p.port, p.database, p.user, p.password, p.securityLevel);
        } catch (Exception e) {
            throw new SQLException("Connection to " + p.host + ":" + p.port
                + "/" + p.database + " failed: " + describe(e), e);
        }
        applySettings(settings);
    }

    /** #102 section 6: run the active set rows in rule_order, one statement
     *  each. A failure closes the connection; a statement is never skipped.
     *  No setting given: no round trip. */
    private void applySettings(SessionSettings.Resolved settings) throws SQLException {
        if (settings.queryTimeoutSource != null && LOG.isLoggable(java.util.logging.Level.FINE))
            LOG.fine("session setting query_timeout = " + settings.queryTimeoutSeconds + " s (from "
                + settings.queryTimeoutSource + "), applied by the driver");
        for (SessionSettings.Applied a : settings.statements) {
            String sql = a.sql();
            try {
                wire.query(sql);
            } catch (IOException e) {
                closed = true;
                try { wire.close(); } catch (IOException ce) {
                    LOG.warning("close after a failed session setting: " + ce);
                }
                throw new SQLException("session setting '" + a.row.name + "' (from " + a.source
                    + ") failed, the connection is closed: " + e.getMessage(), e);
            }
            if (LOG.isLoggable(java.util.logging.Level.FINE))
                LOG.fine("applied session setting " + a.row.name + " = " + a.value + " (from " + a.source + "): " + sql);
        }
    }

    /** NPS does TLS only inside its own handshake, so the CancelRequest goes
     *  in plaintext even on a TLS session (measured: a TLS-first cancel
     *  socket hangs). Warn once per connection. Returns true when it warned. */
    boolean warnPlainCancelOnce(boolean tls) {
        synchronized (cancelLock) {
            if (!tls || plainCancelWarned) return false;
            plainCancelWarned = true;
        }
        LOG.warning("smartwire: the cancel request of this TLS session goes in plaintext; an observer on the "
            + "network learns the session's cancel key and can cancel its statements (no data is exposed)");
        return true;
    }

    int defaultQueryTimeout() { return defaultQueryTimeout; }

    /** Tests: the wire client (SHOW answers arrive as NOTICE text there). */
    WireConnection wire() { return wire; }

    static final String NO_CANCEL_KEY =
        "query_timeout is set but the server sent no cancel key, so the driver cannot enforce it";

    /** 9.6.1: a timeout (or a cancel) needs the 'K' pid and key. */
    void requireCancelKey(int timeout) throws SQLException {
        if (timeout > 0 && !wire.hasBackendKey()) throw new SQLException(NO_CANCEL_KEY);
    }

    /** Mark st as the running statement; returns the new run id (9.6.2). */
    long beginRun(SmartWireStatement st) {
        synchronized (cancelLock) { running = st; runId = ++runSeq; return runId; }
    }

    void endRun(long id) {
        synchronized (cancelLock) { if (runId == id) { running = null; runId = 0; } }
    }

    /** 9.6.2: cancel run id only, never a later run. */
    boolean cancelRun(long id) throws SQLException {
        synchronized (cancelLock) {
            if (id == 0 || runId != id || isClosed()) return false;
        }
        return send();
    }

    /** 9.6.4: cancel the current run of st; nothing when st does not run. */
    boolean cancelRunning(SmartWireStatement st) throws SQLException {
        synchronized (cancelLock) {
            if (st == null || running != st || isClosed()) return false;   // 9.9.4: nothing runs
        }
        if (!wire.hasBackendKey()) throw new SQLException(NO_CANCEL_KEY);
        return send();
    }

    /** 9.6.3: the socket opens and sends OUTSIDE the cancel lock. */
    private boolean send() throws SQLException {
        warnPlainCancelOnce(wire.isTls());
        Runnable hook = beforeCancelSendForTests;
        if (hook != null) hook.run();
        try {
            wire.sendCancel();
        } catch (IOException e) {
            throw new SQLException("cancel failed: " + e.getMessage(), e);
        }
        LOG.fine("sent a cancel request for the running statement");
        return true;
    }

    /** A human-readable reason for a connect failure, never the string "null".
     *
     * Several failures that matter arrive as exceptions with a null message --
     * EOFException above all, which is what a server drop during authentication
     * looks like (observed live: connecting without kerberos=true, so the driver
     * offered an empty password and the appliance closed the socket). Appending
     * getMessage() directly rendered that as "... failed: null", which tells an
     * operator nothing and violates the project rule that the actual error must
     * always be surfaced. Fall back to the exception type, plus a concrete hint
     * for the drop-during-auth case, so the message always names something the
     * reader can act on.
     */
    private static String describe(Exception e) {
        String m = e.getMessage();
        if (m != null && !m.isEmpty()) {
            return m;
        }
        if (e instanceof java.io.EOFException) {
            return "the server closed the connection during authentication "
                + "without sending an error frame (EOFException). Common cause: "
                + "the appliance rejected the offered auth method -- pass "
                + "kerberos=true for a Kerberos login, or check the user's "
                + "USEAUTH in _V_USER.";
        }
        return e.getClass().getName() + " (no message)";
    }

    // ---- statements --------------------------------------------------------

    @Override
    public Statement createStatement() throws SQLException {
        checkOpen();
        return new SmartWireStatement(this, wire);
    }

    @Override public Statement createStatement(int rsType, int rsConcurrency) throws SQLException { return createStatement(); }
    @Override public Statement createStatement(int rsType, int rsConcurrency, int rsHoldability) throws SQLException { return createStatement(); }

    // ---- lifecycle ---------------------------------------------------------

    @Override
    public void close() throws SQLException {
        if (closed) return;
        closed = true;
        try { wire.close(); } catch (Exception e) { throw new SQLException("Close failed: " + e.getMessage(), e); }
    }

    @Override public boolean isClosed() { return closed || !wire.isOpen(); }  // (#29) the server can end the session

    @Override
    public boolean isValid(int timeout) {
        // Cheap liveness check: run SELECT 1 and confirm we get a row back.
        if (isClosed()) return false;
        try (Statement s = createStatement(); ResultSet rs = s.executeQuery("SELECT 1")) {
            return rs.next();
        } catch (SQLException e) {
            return false;
        }
    }

    // ---- transaction control (auto-commit; see class doc) ------------------

    @Override public void setAutoCommit(boolean v) { this.autoCommit = v; }
    @Override public boolean getAutoCommit() { return autoCommit; }
    @Override public void commit() { /* auto-commit channel: no-op */ }
    @Override public void rollback() { /* auto-commit channel: no-op */ }
    @Override public void setTransactionIsolation(int level) { }
    @Override public int getTransactionIsolation() { return TRANSACTION_READ_COMMITTED; }

    // ---- catalog / metadata ------------------------------------------------

    @Override public String getCatalog() { return database; }
    @Override public void setCatalog(String catalog) { }
    @Override public String getSchema() { return null; }
    @Override public void setSchema(String schema) { }
    @Override public boolean isReadOnly() { return false; }
    @Override public void setReadOnly(boolean readOnly) { }
    @Override public DatabaseMetaData getMetaData() throws SQLException {
        checkOpen();
        return new SmartWireDatabaseMetaData(this, wire);
    }
    @Override public SQLWarning getWarnings() { return null; }
    @Override public void clearWarnings() { }
    @Override public int getHoldability() { return ResultSet.CLOSE_CURSORS_AT_COMMIT; }
    @Override public void setHoldability(int h) { }
    @Override public Map<String, Class<?>> getTypeMap() { return java.util.Collections.emptyMap(); }
    @Override public void setTypeMap(Map<String, Class<?>> map) { }
    @Override public String nativeSQL(String sql) { return sql; }
    @Override public void setClientInfo(String name, String value) { }
    @Override public void setClientInfo(Properties properties) { }
    @Override public String getClientInfo(String name) { return null; }
    @Override public Properties getClientInfo() { return new Properties(); }
    @Override public int getNetworkTimeout() { return 0; }
    @Override public void setNetworkTimeout(Executor executor, int milliseconds) { }
    @Override public void abort(Executor executor) throws SQLException { close(); }

    @Override public <T> T unwrap(Class<T> iface) throws SQLException {
        if (iface.isInstance(this)) return iface.cast(this);
        throw new SQLException("Not a wrapper for " + iface);
    }
    @Override public boolean isWrapperFor(Class<?> iface) { return iface.isInstance(this); }

    private void checkOpen() throws SQLException {
        if (isClosed()) throw new SQLException("Connection is closed");
    }
    private static SQLFeatureNotSupportedException unsupported(String what) {
        return new SQLFeatureNotSupportedException("netezza-jdbc: " + what + " not supported yet");
    }

    // ---- prepared statements (client-side injection-safe interpolation) ----
    @Override public PreparedStatement prepareStatement(String sql) throws SQLException {
        checkOpen();
        return new SmartWirePreparedStatement(this, wire, sql);
    }
    // Result-set type/concurrency/holdability and generated-key hints are
    // accepted and ignored (we are forward-only, read-only, auto-commit).
    @Override public PreparedStatement prepareStatement(String sql, int a, int b) throws SQLException { return prepareStatement(sql); }
    @Override public PreparedStatement prepareStatement(String sql, int a, int b, int c) throws SQLException { return prepareStatement(sql); }
    @Override public PreparedStatement prepareStatement(String sql, int autoGeneratedKeys) throws SQLException { return prepareStatement(sql); }
    @Override public PreparedStatement prepareStatement(String sql, int[] columnIndexes) throws SQLException { return prepareStatement(sql); }
    @Override public PreparedStatement prepareStatement(String sql, String[] columnNames) throws SQLException { return prepareStatement(sql); }

    // ---- not-yet-supported surface ----------------------------------------
    // #137: {call p(?)} and {? = call p(?)} run as NPS CALL; type,
    // concurrency and holdability hints are ignored as for prepareStatement.
    @Override public CallableStatement prepareCall(String sql) throws SQLException {
        checkOpen();
        return new SmartWireCallableStatement(this, wire, sql);
    }
    @Override public CallableStatement prepareCall(String sql, int a, int b) throws SQLException { return prepareCall(sql); }
    @Override public CallableStatement prepareCall(String sql, int a, int b, int c) throws SQLException { return prepareCall(sql); }
    @Override public Savepoint setSavepoint() throws SQLException { throw unsupported("setSavepoint"); }
    @Override public Savepoint setSavepoint(String name) throws SQLException { throw unsupported("setSavepoint"); }
    @Override public void rollback(Savepoint savepoint) throws SQLException { throw unsupported("rollback(savepoint)"); }
    @Override public void releaseSavepoint(Savepoint savepoint) throws SQLException { throw unsupported("releaseSavepoint"); }
    @Override public Clob createClob() throws SQLException { throw unsupported("createClob"); }
    @Override public Blob createBlob() throws SQLException { throw unsupported("createBlob"); }
    @Override public NClob createNClob() throws SQLException { throw unsupported("createNClob"); }
    @Override public SQLXML createSQLXML() throws SQLException { throw unsupported("createSQLXML"); }
    @Override public Array createArrayOf(String typeName, Object[] elements) throws SQLException { throw unsupported("createArrayOf"); }
    @Override public Struct createStruct(String typeName, Object[] attributes) throws SQLException { throw unsupported("createStruct"); }
}
