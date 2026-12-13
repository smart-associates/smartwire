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
 * <p>Transactions (#140). In auto-commit mode (the default) NPS runs every
 * statement in its own transaction. With {@code setAutoCommit(false)} the
 * driver sends BEGIN before the first statement and COMMIT or ROLLBACK on
 * {@link #commit()} / {@link #rollback()}. Measured on NPS 7.2 and 11.2: after an
 * error inside a transaction the server answers later statements with the
 * tag {@code *ABORT STATE*} and does nothing, and COMMIT answers
 * {@code COMMIT} but rolls back. So the driver marks the transaction failed
 * at the first error: later statements throw SQLSTATE 25P02, and commit()
 * rolls back and throws SQLSTATE 40000. A COMMIT that the server answers
 * with the tag ROLLBACK also throws 40000. A connection lost during the
 * COMMIT round trip throws 08007: the outcome is not known (#249).
 * NPS runs every transaction as
 * SERIALIZABLE, whatever level is set (measured on NPS 7.2 and 11.2).
 *
 * <p>Only statement creation, metadata basics, and lifecycle are implemented;
 * {@link PreparedStatement}, savepoints, LOB factories, and the rest throw
 * {@link SQLFeatureNotSupportedException} until later increments.
 */
final class SmartWireConnection implements Connection, SmartWireCatalog, SmartWireSession, SmartWireLoad {

    private final WireConnection wire;
    private final String database;
    private boolean closed;
    private boolean autoCommit = true;
    /** #140: a transaction is open on the server (from the command tags). */
    private boolean inTx;
    /** #140: a statement failed inside the open transaction; the server ignores the rest. */
    private boolean txFailed;
    /** #140: the tag NPS gives a statement it ignored in an aborted transaction. */
    static final String ABORT_STATE = "*ABORT STATE*";
    /** #140: per _x view, whether its _xdb form is readable for this user (probed once). */
    final java.util.Map<String, Boolean> xdbReadable = new java.util.concurrent.ConcurrentHashMap<>();
    /** #184: the batch fast path is on (connection property batchLoad; default on, from batchLoadThreshold rows). */
    boolean batchExternalTable;
    /** The fast path needs at least this many rows in the batch (smaller batches run the loop). */
    int batchLoadThreshold = 1;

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
    /** #188 (F2 addendum 3): cancel sends that have not finished their EOF
     *  read. Guarded by cancelLock; the end of a run waits until it is 0. */
    private int cancelsInFlight;
    /** #188: the run that a cancel was sent for (0 = none), the run whose
     *  drain deadline closed the session, and when that cancel started. */
    private long cancelledRun, abortedRun, cancelStartNanos;
    /** #1064: the run whose timeout or cancel() came between two of its
     *  queries (0 = none). No cancel request went out for it (9.10.1: the
     *  session was idle), but the run sends nothing more. */
    private long stoppedRun;
    private java.util.concurrent.ScheduledFuture<?> drainTimer, resendTimer;
    /** #188: the thread of the current run (close() from it does not wait). */
    private Thread runThread;
    /** #188: the SQL of the last send, to know what a cancel hit. */
    private String lastSent;
    /** #188 (F2): the cancel plus the drain to 'Z' end within this time from
     *  the start of the cancel; after it the session is closed. Tests shorten it. */
    static volatile long drainDeadlineMs = 10_000;
    /** #828 (owner decision): the no-data limit of a close drain (URL key
     *  drainTimeout, default 60 s). It restarts at each read. Tests shorten it. */
    volatile long drainTimeoutMs = 60_000;

    SmartWireConnection(SmartWireDriver.Params p) throws SQLException {
        this(p, new SessionSettings.Sources());
    }

    /** #140: how the connection sends SQL and reads the command tags; a test replaces it. */
    interface Sender {
        WireConnection.Result send(String sql) throws IOException;
        /** The last BEGIN/COMMIT/ROLLBACK tag of the last query, or null. */
        String txTag();
        /** Tags after txTag() in the last query. */
        int tagsAfterTx();
        /** The server ignored a statement of the last query (*ABORT STATE*). */
        boolean abortState();
        /** The row count of the last command tag of the last query, or -1 (a test sender has none). */
        default long updateCount() { return -1; }
        /** #150: the results of the last query, one per statement, or null (a test sender has none). */
        default java.util.List<WireConnection.Step> steps() { return null; }
        /** Rule F: false once the wire layer closed the session. */
        default boolean open() { return true; }
        /** #150: the results of the last query past WireConnection.MAX_STEPS (not stored). */
        default int droppedSteps() { return 0; }
        /** #151: the NOTICE texts of the last query, in arrival order. */
        default java.util.List<String> notices() { return java.util.Collections.emptyList(); }
        /** Section 6 (statusmessage): the last command tag of the last query, or null. */
        default String lastTag() { return null; }
    }
    private final Sender sender;

    /**
     * #160: the wire layer threw an exception that is not an IOException
     * (a defect, or a class that failed to load). The read position in the
     * protocol is then unknown, and the next answer could belong to this
     * statement, so the connection is closed. The caller gets the real
     * cause in a SQLException, never an unchecked exception: DBeaver shows
     * an unchecked exception only as "Internal jdbc driver error".
     */
    static final class InternalWireError extends IOException {
        InternalWireError(String msg, Throwable cause) { super(msg, cause); }
    }

    /** The real Sender over a wire; a test (Guard160Test) drives it with a fake stream. */
    static Sender wireSender(final WireConnection w) {
        return new Sender() {
            @Override public WireConnection.Result send(String sql) throws IOException {
                try { return w.query(sql); }
                // OutOfMemoryError: a result too large for the heap (found live: 1e9 rows).
                // #473: cancel and drain first (#188); close only when that fails.
                catch (OutOfMemoryError e) { throw outOfMemory(w, e); }
                catch (RuntimeException | LinkageError e) { throw internalWireError(w, e); }
            }
            @Override public String txTag() { return w.lastTxTag; }
            @Override public int tagsAfterTx() { return w.tagsAfterTxTag; }
            @Override public boolean abortState() { return w.sawAbortState; }
            @Override public long updateCount() { return w.lastUpdateCount; }
            @Override public java.util.List<WireConnection.Step> steps() { return w.lastSteps; }
            @Override public java.util.List<String> notices() { return w.lastNotices; }
            @Override public int droppedSteps() { return w.lastDroppedSteps; }
            @Override public boolean open() { return w.isOpen(); }
            @Override public String lastTag() {
                java.util.List<String> t = w.lastCommandTags;
                return t.isEmpty() ? null : t.get(t.size() - 1);
            }
        };
    }

    /** #257: copy the keepalive properties to the wire layer, which sets them on the socket. */
    static void applyKeepAlive(SmartWireDriver.Params p, WireConnection w) {
        w.tcpKeepAlive = p.tcpKeepAlive;
        w.tcpKeepAliveIdle = p.tcpKeepAliveIdle;
        w.tcpKeepAliveInterval = p.tcpKeepAliveInterval;
        w.tcpKeepAliveCount = p.tcpKeepAliveCount;
    }

    /** #956: the wire value of a canonical char_varchar_encoding (parse() checked it). */
    static WireConnection.CharEncoding charEncoding(String canonical) {
        switch (canonical) {
            case "latin1": return WireConnection.CharEncoding.LATIN1;
            case "utf8": return WireConnection.CharEncoding.UTF8;
            case "latin9": return WireConnection.CharEncoding.LATIN9;
            default: throw new IllegalArgumentException("char_varchar_encoding: no wire value for " + canonical);
        }
    }

    /** #473: the result did not fit in the heap; the driver cancelled the statement and the session is in step. */
    static final class OutOfMemoryRecovered extends IOException {
        OutOfMemoryRecovered(String msg, Throwable cause) { super(msg, cause); }
    }

    /**
     * #473: an OutOfMemoryError during a result. Send a cancel and drain the
     * answer within the drain deadline (#188); the session stays open. Only
     * when the drain fails does the driver close the connection.
     */
    static IOException outOfMemory(WireConnection w, OutOfMemoryError e) {
        if (w.drainAfterOom(drainDeadlineMs)) {
            LOG.warning("the result did not fit in the Java heap; the driver cancelled the statement and read the"
                + " rest of the answer, the connection stays open");
            // #473 review: a COMMIT, ROLLBACK or BEGIN of the text can run after the
            // point of the error; the drain read its tag, so the transaction
            // state follows it. Name the tags, so the caller knows what ran.
            String ran = w.drainTags.isEmpty() ? ""
                : "; after the point of the error the server completed: " + String.join(", ", w.drainTags);
            return new OutOfMemoryRecovered("the result does not fit in the Java heap (use LIMIT or Statement.setMaxRows);"
                + " the driver cancelled the statement, and the connection stays open" + ran + ": " + e, e);
        }
        return internalWireError(w, e);
    }

    static InternalWireError internalWireError(WireConnection w, Throwable e) {
        LOG.log(java.util.logging.Level.WARNING, "netezza-jdbc internal error; the connection is closed", e);
        try { w.close(); } catch (IOException | RuntimeException ce) {
            LOG.warning("close after the internal error failed: " + ce);
        }
        String why = e instanceof OutOfMemoryError
            ? "the result does not fit in the Java heap (use LIMIT or Statement.setMaxRows)"
            : "netezza-jdbc internal error";
        return new InternalWireError(why + "; the connection is closed because its protocol position is unknown: " + e, e);
    }

    /** Tests (#140): a connection with no socket, whose SQL goes to {@code sender}. */
    SmartWireConnection(Sender sender) {
        this.database = "TEST";
        this.defaultQueryTimeout = 0;
        this.wire = null;
        this.sender = sender;
    }

    /** Tests (#184): a connection over a scripted wire, so the batch fast path can register its in-memory load. */
    SmartWireConnection(Sender sender, WireConnection wire) {
        this.database = "TEST";
        this.defaultQueryTimeout = 0;
        this.wire = wire;
        this.sender = sender;
    }

    SmartWireConnection(SmartWireDriver.Params p, SessionSettings.Sources sources) throws SQLException {
        this.database = p.database;
        // #102: resolve and check every setting BEFORE the socket opens, so a
        // configuration error costs no login.
        SessionSettings.Resolved settings = SessionSettings.resolve(sources, p.session, p.host, p.port, p.database);
        this.defaultQueryTimeout = settings.queryTimeoutSeconds;
        this.wire = new WireConnection();
        this.sender = wireSender(this.wire);
        // Set before connect(): the KRB5 branch inside connect() reads these
        // fields the moment the server asks for AUTH_REQ_KRB5, so they must
        // be populated ahead of the call, not after.
        this.wire.krb5Keytab = p.krb5Keytab;
        this.wire.sslVerify = p.sslVerify;
        this.wire.sslRootCert = p.sslRootCert;
        this.wire.localDataDir = p.localDataDir;
        this.wire.unloadOverwrite = p.unloadOverwrite;
        this.wire.unloadTimestamp = p.unloadTimestamp;
        // #381: the URL key loginTimeout. #464: without it, the JDBC limit of
        // DriverManager.setLoginTimeout applies. Before, the driver ignored
        // that limit, and a connect to a dead host or a silent port hung.
        int loginSeconds = p.loginTimeoutSeconds > 0 ? p.loginTimeoutSeconds : Math.max(0, DriverManager.getLoginTimeout());
        this.wire.loginTimeoutMs = (int) Math.min(Integer.MAX_VALUE, loginSeconds * 1000L);
        this.drainTimeoutMs = p.drainTimeoutSeconds * 1000L;   // #828
        this.wire.krb5Principal = p.krb5Principal;
        this.wire.kerberos = p.kerberos;
        this.wire.requireForwardSecrecy = p.requireForwardSecrecy;
        this.wire.remoteSourceRewrite = p.remoteSourceRewrite;
        this.wire.charVarcharEncoding = charEncoding(p.charVarcharEncoding);   // #956
        this.wire.jsonEncoding = WireConnection.JsonEncoding.valueOf(p.jsonEncoding.toUpperCase(java.util.Locale.ROOT));   // #1063
        applyKeepAlive(p, this.wire);   // #257
        this.batchExternalTable = p.batchExternalTable;
        this.batchLoadThreshold = p.batchLoadThreshold;
        this.wire.winSsoHelper = p.winSsoHelper;
        this.wire.winSsoHelperPath = p.winSsoHelperPath;
        String user = resolveUser(p);   // #141: before the socket opens
        try {
            wire.connect(p.host, p.port, p.database, user, p.password, p.securityLevel);
        } catch (Exception e) {
            // A failed handshake must not leave its socket open (#134 review: assert EOF).
            try { wire.close(); } catch (IOException | RuntimeException ce) { LOG.warning("close after the failed connect: " + ce); }
            throw new SQLException("Connection to " + p.host + ":" + p.port
                + "/" + p.database + " failed: " + describe(e), connectSqlState(e), e);
        }
        applySettings(settings);
    }

    /**
     * #141 (owner decision 2026-12-07): the NPS user of the connection. A set
     * user wins. With Kerberos and no user, the user is the part of the
     * Kerberos principal before '@' (krb5Principal, else the ticket cache or
     * keytab, else, with the Windows SSPI helper configured, the Windows
     * logon name user.name). Without Kerberos, a missing user is SQLSTATE 28000 before any
     * network I/O; before this check the handshake failed with a
     * NullPointerException text.
     */
    static String resolveUser(SmartWireDriver.Params p) throws SQLException {
        if (p.user != null && !p.user.trim().isEmpty()) return p.user;
        boolean kerberos = p.kerberos
            || (p.krb5Keytab != null && !p.krb5Keytab.isEmpty())
            || (p.krb5Principal != null && !p.krb5Principal.isEmpty())
            || "true".equalsIgnoreCase(p.winSsoHelper);
        if (!kerberos)
            throw new SQLException("user is required: set the user property (or kerberos=true to take the user"
                + " from the Kerberos ticket)", "28000");
        if (p.krb5Principal != null && !p.krb5Principal.isEmpty()) return userOf(p.krb5Principal);
        try {
            String u = userOf(WireConnection.kerberosPrincipal(p.krb5Keytab, null));
            LOG.fine("no user set: the user is " + u + ", from the Kerberos principal");
            return u;
        } catch (IOException | RuntimeException e) {
            // Review L5: the Windows SSPI helper gives no principal to Java. When the
            // helper is configured (winSsoHelper=true or winSsoHelperPath), it logs on
            // as the Windows logon user, whose name Java gives as user.name (the
            // principal without the domain). Then that is the NPS user.
            boolean helper = "true".equalsIgnoreCase(p.winSsoHelper)
                || (p.winSsoHelperPath != null && !p.winSsoHelperPath.isEmpty() && !"false".equalsIgnoreCase(p.winSsoHelper));
            String logon = System.getProperty("user.name");
            if (helper && logon != null && !logon.trim().isEmpty()) {
                LOG.fine("no user set and no Java Kerberos principal: the user is the Windows logon name " + logon
                    + " (the SSPI helper logs on as that user)");
                return logon.trim();
            }
            throw new SQLException("user is required: kerberos=true and no user is set, and there is no Kerberos"
                + " principal to take it from (run kinit, or set the user property): " + e.getMessage(), "28000", e);
        }
    }

    /** The part of a Kerberos principal before '@'. */
    static String userOf(String principal) {
        int at = principal.indexOf('@');
        return at < 0 ? principal : principal.substring(0, at);
    }

    /** #102 section 6: run the active set rows in rule_order, one statement
     *  each. A failure closes the connection; a statement is never skipped.
     *  No setting given: no round trip. */
    /** #691: the session row of the client info property ApplicationName. */
    static final String APP_ROW = "client_application_name", APP_INFO = "ApplicationName";
    /** #691: the CLIENT_APPLICATION_NAME that this driver set; null when it set none. */
    private volatile String applicationName;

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
            if (APP_ROW.equals(a.row.name)) applicationName = a.value;   // #691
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
        synchronized (cancelLock) { running = st; runThread = Thread.currentThread(); runId = ++runSeq; return runId; }
    }

    /** End run id. The drain timers of the run are cancelled under the
     *  cancel lock; a timer task that already started checks the run id. */
    void endRun(long id) {
        synchronized (cancelLock) {
            if (runId == id) { running = null; runThread = null; runId = 0; }
            if (stoppedRun == id) stoppedRun = 0;
            if (cancelledRun == id) {
                cancelledRun = 0;
                if (drainTimer != null) { drainTimer.cancel(false); drainTimer = null; }
                if (resendTimer != null) { resendTimer.cancel(false); resendTimer = null; }
            }
            cancelLock.notifyAll();   // close() waits for the end of a run
        }
    }

    /**
     * #188 (F2 addendum 3): the end of a call waits until every cancel send
     * has read its socket to EOF (at most the cancel deadline), so a late
     * cancel cannot reach the next statement of this session.
     */
    void awaitCancels() {
        long until = System.nanoTime() + WireConnection.cancelDeadlineMs * 1_000_000L;
        synchronized (cancelLock) {
            while (cancelsInFlight > 0) {
                long left = (until - System.nanoTime()) / 1_000_000L;
                if (left <= 0) {
                    LOG.warning("a cancel request of this session did not finish within "
                        + WireConnection.cancelDeadlineMs + " ms; the next statement goes out anyway");
                    return;
                }
                try { cancelLock.wait(left); }
                catch (InterruptedException e) { Thread.currentThread().interrupt(); return; }
            }
        }
    }

    /** #188: true when a cancel request for run id was really sent (EOF read). */
    boolean wasCancelled(long id) {
        synchronized (cancelLock) { return id != 0 && (cancelledRun == id || stoppedRun == id); }
    }

    /** #188: true when the drain deadline of run id closed the session. */
    boolean drainAborted(long id) {
        synchronized (cancelLock) { return id != 0 && abortedRun == id; }
    }

    /** 9.6.2: cancel run id only, never a later run. */
    boolean cancelRun(long id) throws SQLException {
        synchronized (cancelLock) {
            if (id == 0 || runId != id || closed || !sender.open()) return false;
            cancelsInFlight++;
        }
        return send(id);
    }

    /** 9.6.4: cancel the current run of st; nothing when st does not run. */
    boolean cancelRunning(SmartWireStatement st) throws SQLException {
        long id;
        synchronized (cancelLock) {
            if (st == null || running != st || closed || !sender.open()) return false;   // 9.9.4: nothing runs
            if (!wire.hasBackendKey()) throw new SQLException(NO_CANCEL_KEY);
            id = runId;
            cancelsInFlight++;
        }
        return send(id);
    }

    /**
     * Under cancelLock, after a cancel request of run id was really sent
     * (F2 addendum 4: a failed send arms nothing, and the statement runs
     * on). The first one starts the drain deadline: at half of it, if the
     * query still waits for 'Z', the request goes once more (a cancel can
     * be lost); at the full deadline the session is closed.
     */
    private void noteSent(long id) {
        if (runId != id || cancelledRun == id) return;
        cancelledRun = id;
        cancelStartNanos = System.nanoTime();
        resendTimer = SmartWireStatement.schedule(() -> SmartWireStatement.async(() -> resendCancel(id)), drainDeadlineMs / 2);
        drainTimer = SmartWireStatement.schedule(() -> SmartWireStatement.async(() -> drainExpired(id)), drainDeadlineMs);
    }

    /** #188 (F2 addendum 4): the first cancel can be lost; send it once more. */
    private void resendCancel(long id) {
        synchronized (cancelLock) {
            if (runId != id || cancelledRun != id || wire == null || !wire.isBusy()) return;
            cancelsInFlight++;
        }
        LOG.warning("the cancelled statement has not ended after " + drainDeadlineMs / 2
            + " ms; the driver sends the cancel request once more");
        try { send(id); }
        catch (SQLException | RuntimeException e) { LOG.warning("the second cancel request failed: " + e.getMessage()); }
    }

    /**
     * #188 (F2): the cancel and the drain did not end run id in time. Close
     * the session only while its query still waits for 'Z': a run that has
     * read its 'Z' keeps a healthy socket. Runs on a cancel thread, and the
     * close is outside the cancel lock (review L6: an SSL close can block).
     */
    private void drainExpired(long id) {
        long gen;
        synchronized (cancelLock) {
            // Decide under the lock that beginRun takes: run id is still the
            // current run, and the number of its query binds the close to it
            // (security review: a run that starts later is never closed).
            if (runId != id || cancelledRun != id || wire == null) return;
            gen = wire.busyGeneration();
            if (gen < 0) return;   // between two queries, or the 'Z' was read
            abortedRun = id;   // before the close: the run reads it after its read fails
        }
        Runnable hook = beforeDrainCloseForTests;
        if (hook != null) hook.run();
        if (!wire.abortIfBusy(gen)) {
            synchronized (cancelLock) { if (abortedRun == id) abortedRun = 0; }
            return;
        }
        LOG.warning("the cancelled statement did not end within " + drainDeadlineMs
            + " ms after the cancel request; the driver closed the connection");
    }

    /** Tests: runs on the drain thread just before the drain close. */
    static volatile Runnable beforeDrainCloseForTests;

    /** Tests: true when the calling thread holds the cancel lock. */
    boolean holdsCancelLockForTests() { return Thread.holdsLock(cancelLock); }

    /** True when the drain deadline of the cancel of the current run has passed. */
    private boolean pastDrainDeadline() {
        synchronized (cancelLock) {
            return cancelledRun != 0 && System.nanoTime() - cancelStartNanos > drainDeadlineMs * 1_000_000L;
        }
    }

    /** 9.6.3: the socket opens and sends OUTSIDE the cancel lock. The caller counted it in cancelsInFlight. */
    private boolean send(long id) throws SQLException {
        // #1064 (9.10.1): a cancel that reaches the server after the 'Z' of
        // the answer aborts the open transaction. So the cancel goes out at
        // once only while the reader waits on the server. Else it is held
        // while the reader takes the bytes that are already here; the 'Z'
        // voids it. A cancel thread waits for the hold, so cancel() and the
        // timer return (9.9.3).
        WireConnection.Hold h;
        try { h = wire.holdCancel(false); }
        catch (RuntimeException e) { releaseCancelCount(); throw e; }
        if (h != null) {
            // A held cancel is not a send in progress: the end of the call
            // must not wait for it. heldSend counts it when it really goes out.
            releaseCancelCount();
            if (h.voided()) {
                stopRun(id);
                lookAgain(id, -1);
                return true;
            }
            SmartWireStatement.async(() -> heldSend(id, h));
            return true;
        }
        return sendNow(id);
    }

    private void releaseCancelCount() {
        synchronized (cancelLock) { cancelsInFlight--; cancelLock.notifyAll(); }
    }

    /**
     * #1064: the timeout or cancel() of run id came while no query of the run
     * waited for its 'Z' (between BEGIN and the statement, or after the
     * answer). A cancel request now would reach an idle session. The run
     * sends nothing more: its next query is refused as cancelled.
     */
    private void stopRun(long id) {
        synchronized (cancelLock) { if (runId == id && !closed) stoppedRun = id; }
    }

    /**
     * #1064: after stopRun. The run can send its next query just now: it
     * looked at the stop before this moment. Look once more after a short
     * time, and cancel a query that went out (not the query number done,
     * which already ended), so the timeout or cancel() is not lost.
     */
    private void lookAgain(long id, long done) {
        SmartWireStatement.schedule(() -> SmartWireStatement.async(() -> {
            long gen = wire.busyGeneration();
            if (gen < 0 || gen == done) return;
            try { cancelRun(id); }
            catch (SQLException | RuntimeException e) { LOG.warning("the cancel request failed, the statement runs on: " + e.getMessage()); }
        }), 20);
    }

    /** #1064: wait for the held cancel on a cancel thread; send it when the wire layer releases it. */
    private void heldSend(long id, WireConnection.Hold h) {
        boolean go = false;
        try {
            go = h.await() && h.claim();
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (RuntimeException e) {
            LOG.warning("the wait for a held cancel request failed: " + e);
        }
        if (go) {
            // Count first, then look: the end of the call waits for a counted
            // send (F2 addendum 3), and a query that ended in between gets no cancel.
            synchronized (cancelLock) { cancelsInFlight++; }
            if (wire.busyGeneration() != h.gen) { releaseCancelCount(); return; }
            // 9.9.3: a failure of a held cancel is a WARNING; the statement runs on.
            try { sendNow(id); }
            catch (SQLException | RuntimeException e) { LOG.warning("the held cancel request failed, the statement runs on: " + e.getMessage()); }
            return;
        }
        if (!h.voided()) return;
        // The 'Z' voided the hold. When the run already waits for the answer
        // of its next query (BEGIN, then the statement), the timeout applies
        // to that query: start again for it. Else the run sends nothing more.
        stopRun(id);
        long gen = wire.busyGeneration();
        if (gen == h.gen) return;   // a paused set of the same query: the read call ended
        if (gen < 0) { lookAgain(id, h.gen); return; }
        try { cancelRun(id); }
        catch (SQLException | RuntimeException e) { LOG.warning("the cancel request failed, the statement runs on: " + e.getMessage()); }
    }

    /** The send itself. The caller counted it in cancelsInFlight. */
    private boolean sendNow(long id) throws SQLException {
        boolean sent = false;
        try {
            warnPlainCancelOnce(wire.isTls());
            Runnable hook = beforeCancelSendForTests;
            if (hook != null) hook.run();
            wire.sendCancel();
            sent = true;
        } catch (IOException e) {
            throw new SQLException("cancel failed: " + e.getMessage(), e);
        } finally {
            synchronized (cancelLock) {
                if (sent) noteSent(id);
                cancelsInFlight--;
                cancelLock.notifyAll();
            }
        }
        LOG.fine("sent a cancel request for the running statement");
        return true;
    }

    /**
     * #188: a cancel that hits a transaction-control statement leaves the
     * transaction state of the server unknown: the #140 tags of that
     * statement never arrived. Send ROLLBACK (after the cancel socket
     * closed, within the drain deadline), so that no transaction is open,
     * and return a note for the error. Empty when the cancelled text has no
     * transaction-control statement: then the #140 state (inTx, txFailed) is exact, and a failed manual
     * transaction still gives 25P02 and 40000 (review L7).
     */
    String settleAfterCancel() {
        String q = lastSent;
        // The driver's own BEGIN is the SQL "BEGIN", so the same rule covers it.
        String kw = biz.smartassociates.smartwire.jdbc.proto.SqlLexer.txControl(q);
        if (kw == null || !sender.open()) return "";
        awaitCancels();
        // S2 (review of #278): any COMMIT or END of the text, not only the first keyword.
        java.util.List<String> kws = biz.smartassociates.smartwire.jdbc.proto.SqlLexer.txControls(q);
        String unknown = kws.contains("COMMIT") || kws.contains("END") ? "; whether the COMMIT took effect is not known" : "";
        if (pastDrainDeadline()) {
            // Between two queries: no query runs, so the close is safe for the server.
            try { wire.close(); } catch (IOException | RuntimeException e) { LOG.warning("close failed: " + e); }
            inTx = false; txFailed = false;
            return "; the cancel hit " + kw + " and the drain deadline has passed, so the driver closed the connection" + unknown;
        }
        try {
            sender.send("ROLLBACK");
        } catch (IOException e) {
            if (!sender.open()) { inTx = false; txFailed = false; }
            LOG.warning("ROLLBACK after a cancel of " + kw + " failed: " + e.getMessage());
            return "; the cancel hit " + kw + " and the ROLLBACK after it failed: " + e.getMessage();
        }
        inTx = false; txFailed = false;
        return "; the cancel hit " + kw + ", so the driver sent ROLLBACK and no transaction is open" + unknown;
    }

    /**
     * #188 (F2 addendum 4): close() and abort() while a statement of this
     * connection runs on another thread. Closing the socket under a running
     * query restarts NPS 7.2, so cancel it, wait for its end within the
     * cancel and drain deadlines, and only then close.
     */
    private void cancelRunBeforeClose() {
        SmartWireStatement st;
        long id;
        synchronized (cancelLock) {
            st = running; id = runId;
            if (id == 0 || runThread == Thread.currentThread()) return;
        }
        try {
            // #1076: by run id, so a run with no statement (a metadata query,
            // commit(), a probe) is cancelled too.
            if (wire.hasBackendKey()) cancelRun(id);
        } catch (SQLException | RuntimeException e) {
            LOG.warning("close(): the cancel of the running statement failed: " + e.getMessage());
        }
        long until = System.nanoTime() + (WireConnection.cancelDeadlineMs + drainDeadlineMs) * 1_000_000L;
        synchronized (cancelLock) {
            while (runId == id) {
                long left = (until - System.nanoTime()) / 1_000_000L;
                if (left <= 0) {
                    LOG.warning("close(): the running statement did not end within the cancel and drain deadlines;"
                        + " the driver closes the connection");
                    return;
                }
                try { cancelLock.wait(left); }
                catch (InterruptedException e) { Thread.currentThread().interrupt(); return; }
            }
        }
    }

    /**
     * #1031: a pooled handle closes while one of its statements (in sts) runs
     * on another thread. The close must then wait for the query lock, so it
     * first sends the cancel request (#188, as close() does) and waits for
     * the end of the run within the cancel and drain deadlines. The drain
     * deadline of the cancel ends a run that the server does not stop.
     * Returns false when the run did not end in time (with no cancel key,
     * the driver cannot cancel it): the caller must not wait for the lock.
     */
    boolean cancelForHandleClose(java.util.Collection<?> sts) {
        SmartWireStatement st;
        long id;
        synchronized (cancelLock) {
            st = running; id = runId;
            if (id == 0 || runThread == Thread.currentThread()) return true;
            // #1076: a run with no statement (st == null) is a metadata query
            // or a connection-level call of this handle: the pool gives the
            // physical connection to one handle at a time.
            if (st != null && !sts.contains(st)) return true;
        }
        try {
            if (wire != null && wire.hasBackendKey()) cancelRun(id);
        } catch (SQLException | RuntimeException e) {
            LOG.warning("pooled handle close: the cancel of the running statement failed: " + e.getMessage());
        }
        long until = System.nanoTime() + (WireConnection.cancelDeadlineMs + drainDeadlineMs) * 1_000_000L;
        synchronized (cancelLock) {
            while (runId == id) {
                long left = (until - System.nanoTime()) / 1_000_000L;
                if (left <= 0) return false;
                try { cancelLock.wait(left); }
                catch (InterruptedException e) { Thread.currentThread().interrupt(); return false; }
            }
        }
        return true;
    }

    /**
     * #686: the SQLSTATE of a connect failure. Pools (HikariCP) and Spring
     * classify on it; before, it was null. A server refusal maps by its text
     * (NPS sends no SQLSTATE in the handshake): 28P01 wrong password, 3D000
     * missing database, 28000 any other refused login. Every other failure
     * is 08001: the client could not establish the connection.
     */
    static String connectSqlState(Throwable e) {
        if (e instanceof biz.smartassociates.smartwire.jdbc.proto.WireConnection.LoginRejectedException) {
            String m = String.valueOf(e.getMessage()).toLowerCase(java.util.Locale.ROOT);
            if (m.contains("password authentication failed")) return "28P01";
            if (m.contains("database") && m.contains("does not exist")) return "3D000";
            return "28000";
        }
        // #1038: NPS asks for Kerberos also for a user name that does not
        // exist; that is an authentication failure, not a connection fault.
        if (e instanceof biz.smartassociates.smartwire.jdbc.proto.WireConnection.AuthenticationFailedException) return "28000";
        return "08001";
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
        if (e instanceof java.net.UnknownHostException)   // #464: the bare host name said nothing
            return "unknown host '" + e.getMessage() + "' (the name does not resolve)";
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

    @Override public Statement createStatement(int rsType, int rsConcurrency) throws SQLException {
        Statement st = createStatement();
        downgraded(rsType, rsConcurrency, ResultSet.HOLD_CURSORS_OVER_COMMIT);
        return st;
    }
    @Override public Statement createStatement(int rsType, int rsConcurrency, int rsHoldability) throws SQLException {
        Statement st = createStatement();
        downgraded(rsType, rsConcurrency, rsHoldability);
        return st;
    }

    /**
     * #349: JDBC requires an SQLWarning on the connection when the driver
     * gives a result set type, concurrency or holdability other than the one
     * asked for. The driver has forward-only, read-only result sets that close
     * at commit; before, it changed the request with no word to the caller.
     */
    void downgraded(int rsType, int rsConcurrency, int rsHoldability) {
        java.util.List<String> what = new java.util.ArrayList<>();
        if (rsType != ResultSet.TYPE_FORWARD_ONLY) what.add("TYPE_FORWARD_ONLY (asked: " + rsType + ")");
        if (rsConcurrency != ResultSet.CONCUR_READ_ONLY) what.add("CONCUR_READ_ONLY (asked: " + rsConcurrency + ")");
        if (rsHoldability != ResultSet.HOLD_CURSORS_OVER_COMMIT) what.add("HOLD_CURSORS_OVER_COMMIT (asked: " + rsHoldability + ")");   // #691
        if (!what.isEmpty()) addConnectionNotice("the driver changed the result set attributes to " + String.join(", ", what));
    }

    private void addConnectionNotice(String n) {
        connectionNotices.addLast(n);
        connectionNoticeChars += n.length();
        while (connectionNotices.size() > MAX_WARNINGS)
            connectionNoticeChars -= connectionNotices.removeFirst().length();
    }

    // ---- lifecycle ---------------------------------------------------------

    @Override
    public void close() throws SQLException {
        if (closed) return;
        if (wire != null) cancelRunBeforeClose();   // #188: never close under a running query
        closed = true;
        if (wire == null) { closeObjects(); return; }   // test connection (#140)
        // #828 (owner rule, 2026-12-09): a close with a streamed set still on
        // the socket sends NO cancel, in and out of a transaction. It reads the
        // rest of the answer and drops it, as ResultSet.close and
        // Statement.close do. Only Statement.cancel(), the query timeout and
        // a close under a query that runs on another thread send a cancel.
        // The drain uses a no-data deadline: the socket read timeout restarts
        // at each read, so a long answer that keeps coming is read to its end,
        // but a dead server ends the close with an error, not a hang.
        // The no-data limit (drainTimeout) is set inside streamMore under the
        // query lock, so no other thread's read can inherit it (review of #833).
        WireConnection.Result open = wire.openResult();
        SQLException drainErr = null;
        try {
            closeObjects();   // #402: the statements read the rest of their own sets (#816)
            // #816: a streamed set that no open statement holds still has rows on
            // the socket. Read them first: a close mid-answer restarts NPS 7.2 (#188).
            WireConnection.Result left = wire.openResult();
            if (left != null) streamMore(null, left, WireConnection.RESUME_DISCARD, 0, 0, false);
            if (open != null && open.failure != null && !wire.isOpen()) drainErr = drainTimeoutError(open.failure);
        } finally {
            try { wire.close(); }
            catch (Exception e) { if (drainErr == null) drainErr = new SQLException("Close failed: " + e.getMessage(), e); }
        }
        if (drainErr != null) { LOG.warning(drainErr.getMessage()); throw drainErr; }
    }

    /** #828: the error of a close drain that hit the no-data limit or a broken link. */
    SQLException drainTimeoutError(IOException cause) {
        return new SQLException("the server sent no data for " + drainTimeoutMs / 1000.0 + " s (drainTimeout) while the"
            + " driver read the rest of an open result set, or the link broke; the driver closed the socket. The server"
            + " may still run the statement, and it rolls back an open transaction (" + cause.getMessage() + ")",
            "08006", cause);
    }

    /** #402: the open statements of this connection; weak, so a dropped statement is not held. */
    private final java.util.Set<SmartWireStatement> openStatements =
        java.util.Collections.synchronizedSet(java.util.Collections.newSetFromMap(new java.util.WeakHashMap<>()));
    void track(SmartWireStatement s) { openStatements.add(s); }
    void forget(SmartWireStatement s) { openStatements.remove(s); }
    private void closeObjects() {
        java.util.List<SmartWireStatement> all;
        synchronized (openStatements) { all = new java.util.ArrayList<>(openStatements); }
        for (SmartWireStatement s : all) s.close();
    }

    @Override public boolean isClosed() { return closed || !sender.open(); }  // (#29) the server can end the session

    @Override
    public boolean isValid(int timeout) throws SQLException {
        if (timeout < 0) throw new SQLException("isValid: the timeout must be 0 or more seconds, got " + timeout, "HY024");
        if (isClosed()) return false;
        if (timeout == 0) return probe();
        // #349: a pool calls isValid(t) to find a dead connection within t
        // seconds. On a stalled network the probe read blocks for ever, and a
        // socket read timeout must not cut it: a close under a running query
        // restarts NPS 7.2 (#188). So the probe runs on its own thread as a
        // registered run, and isValid gives false when t passes. The pool then
        // discards the connection; close() cancels and drains the probe first.
        java.util.concurrent.CompletableFuture<Boolean> f = new java.util.concurrent.CompletableFuture<>();
        Thread t = new Thread(() -> {
            try { f.complete(probe()); } catch (Throwable e) { f.complete(false); }
        }, "smartwire-isvalid");
        t.setDaemon(true);
        t.setContextClassLoader(null);
        t.start();
        try {
            return f.get(timeout, java.util.concurrent.TimeUnit.SECONDS);
        } catch (java.util.concurrent.TimeoutException e) {
            LOG.warning("isValid(" + timeout + "): the probe did not answer in time; the connection is not valid");
            return false;
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return false;
        } catch (java.util.concurrent.ExecutionException e) {
            return false;
        }
    }

    /** #349: the probe statement of isValid, registered as a run so that close() cancels it (#188). */
    private boolean probe() {
        if (isClosed()) return false;
        synchronized (queryLock) {
            SmartWireStatement owner = new SmartWireStatement(this, wire);
            long id = beginRun(owner);
            try { return probe0(); }
            finally { endRun(id); owner.close(); }
        }
    }

    private boolean probe0() {
        // Cheap liveness check: run SELECT 1 and confirm we get a row back.
        // #140: never open a transaction for a liveness check. A failed
        // transaction is still a live connection: the server answers
        // SELECT 1 there with *ABORT STATE*, which proves the socket.
        if (txFailed) {
            synchronized (queryLock) {
                try { sender.send("SELECT 1"); return true; } catch (IOException e) { return false; }
            }
        }
        try {
            WireConnection.Result r = metaQuery("SELECT 1");
            return r != null && !r.rows.isEmpty();
        } catch (IOException | SQLException e) {
            return false;
        }
    }

    // ---- transaction control (#140; see class doc) --------------------------

    /**
     * Run one statement for a {@link SmartWireStatement}: in manual-commit
     * mode, open the transaction first. Every SQL path of the connection
     * goes through here or {@link #metaQuery}, so the transaction state
     * always follows the server.
     */
    WireConnection.Result statementQuery(String sql) throws IOException, SQLException {
        statementNotices = java.util.Collections.emptyList();   // #151: a refused statement has none
        if (txFailed && (isCommit(sql) || isEnd(sql))) {
            // A COMMIT of a failed transaction would answer "COMMIT" and roll
            // back on the server. As SQL text it acts as commit() does: send
            // ROLLBACK, close the transaction, throw 40000 (coordinator rule,
            // the same in every SmartWire driver). The rest of the text is not sent.
            txQuery("ROLLBACK");
            throw new SQLException("the transaction was rolled back, not committed: a statement in it failed", "40000");
        }
        if (txFailed && !isRollback(sql)) throw aborted();
        refuseDateStyle(sql);   // #478: before anything is sent
        if (txBlock) {
            // Section 6: inside transaction() only the end of the work ends the
            // transaction. A COMMIT or ROLLBACK in the text would end it in the
            // middle, and the rest of the work would run in a second transaction
            // that an error at the end could no longer undo.
            java.util.List<String> kws = biz.smartassociates.smartwire.jdbc.proto.SqlLexer.txControls(sql);
            if (kws.contains("COMMIT") || kws.contains("END") || kws.contains("ROLLBACK") || kws.contains("ABORT"))
                throw new SQLException("COMMIT, END, ROLLBACK or ABORT in the SQL text inside transaction(): the transaction"
                    + " ends at the end of the work; nothing was sent", "25000");
        }
        // BEGIN runs inside the caller's timed run; an IOException (also a
        // cancel) stays an IOException, so a timeout still reads as one.
        if (!autoCommit && !inTx) connTracked("BEGIN");
        WireConnection.Result r;
        try {
            r = tracked(sql);
        } finally {
            statementNotices = new java.util.ArrayList<>(sender.notices());
        }
        // #249: the server answered a COMMIT or END of the text with the tag
        // ROLLBACK (a server-side abort the driver did not see). The tag only
        // ends the transaction, so without this check the rollback reads as
        // a successful commit. A ROLLBACK or ABORT in the same text can give
        // the tag too, so the check applies only when the text has neither.
        if ("ROLLBACK".equals(sender.txTag()) && commitTextOnly(sql))
            throw rolledBackNotCommitted();
        // #282: NPS answers the COMMIT of a transaction that the server
        // aborted with the tag COMMIT and the NOTICE "transaction is aborted,
        // COMMIT ignored; now accepting queries" (live, NPS 7.2 and 11.2). Only
        // a COMMIT (or END) gives that notice, so it applies when the text has one.
        String ignored = commitIgnoredNotice(sender.notices());
        if (ignored != null && hasCommit(sql)) throw commitIgnored(ignored);
        return r;
    }

    /**
     * #478: the driver reads DATE and TIMESTAMP text only in the style that
     * it sets at login (ISO). A SQL SET DATESTYLE to another style made every
     * later getDate and getTimestamp of the connection fail, and a pool gave
     * the broken connection to the next user. The session.datestyle property
     * was already refused; the SQL path now gets the same rule. The allowed
     * styles are the "allowed" values of the catalog row "datestyle" of
     * session-settings.json. RESET DATESTYLE goes back to the server
     * default. That is ISO on the lab appliances (measured), but a site can
     * set another default, and the driver cannot see it; so RESET is refused too.
     */
    static void refuseDateStyle(String sql) throws SQLException {
        java.util.List<String> sets = biz.smartassociates.smartwire.jdbc.proto.SqlLexer.dateStyleSets(sql);
        if (sets.isEmpty()) return;
        java.util.List<String> allowed = dateStylesAllowed();
        for (String v : sets) {
            boolean ok = !v.isEmpty();
            for (String part : v.split(",")) if (!allowed.contains(part)) ok = false;
            if (!ok)
                throw new SQLException((v.isEmpty() ? "RESET DATESTYLE" : "SET DATESTYLE " + v) + " is refused: the driver"
                    + " reads dates and timestamps only in the style " + allowed + ", so every later date read of the"
                    + " connection would fail. Nothing was sent to the server. Format dates in SQL with TO_CHAR instead.",
                    "0A000");
        }
    }

    private static java.util.List<String> dateStylesAllowed() throws SQLException {
        for (SessionSettings.Row r : SessionSettings.shippedCatalog().rows)
            if ("datestyle".equals(r.name) && r.allowed != null && !r.allowed.isEmpty()) {
                java.util.List<String> up = new java.util.ArrayList<>();
                for (String a : r.allowed) up.add(a.toUpperCase(java.util.Locale.ROOT));
                return up;
            }
        throw new SQLException("session settings: the catalog has no 'datestyle' row with allowed values;"
            + " the driver cannot check SET DATESTYLE", "XX000");
    }

    /** #282: the text has a COMMIT or END statement. */
    static boolean hasCommit(String sql) {
        java.util.List<String> kws = biz.smartassociates.smartwire.jdbc.proto.SqlLexer.txControls(sql);
        return kws.contains("COMMIT") || kws.contains("END");
    }

    /** #282: the first notice that contains "COMMIT ignored" (no case), or null. */
    static String commitIgnoredNotice(java.util.List<String> notices) {
        if (notices == null) return null;
        for (String n : notices)
            if (n != null && n.toLowerCase(java.util.Locale.ROOT).contains("commit ignored")) return n.trim();
        return null;
    }

    private static SQLException commitIgnored(String notice) {
        return new SQLException("the transaction was rolled back, not committed: the server aborted it and"
            + " ignored the COMMIT (" + notice + ")", "40000");
    }

    /** S4: the last BEGIN/COMMIT/ROLLBACK tag of the last query, or null. */
    String lastTxTag() { return sender.txTag(); }

    /**
     * S4: the server refused a text COMMIT with an error. End what is left
     * of the transaction on the live socket, as commit() does, so the next
     * statement starts clean.
     */
    void endRefusedCommit() {
        if (!inTx || !sender.open()) return;
        try { connTracked("ROLLBACK"); }
        catch (IOException | SQLException re) { LOG.warning("ROLLBACK after a refused COMMIT failed: " + re.getMessage()); }
    }

    /** #249: the SQL text has a COMMIT or END statement and no ROLLBACK or ABORT statement. */
    static boolean commitTextOnly(String sql) {
        java.util.List<String> kws = biz.smartassociates.smartwire.jdbc.proto.SqlLexer.txControls(sql);
        return (kws.contains("COMMIT") || kws.contains("END")) && !kws.contains("ROLLBACK") && !kws.contains("ABORT");
    }

    private SQLException rolledBackNotCommitted() {
        return new SQLException("the server answered COMMIT with ROLLBACK: the transaction was rolled back,"
            + " not committed", "40000");
    }

    /**
     * #249: a COMMIT whose answer was lost. Nobody can know whether the
     * server committed: the answer went with the connection. So the error
     * says "outcome unknown" (08007), never "rolled back"; the caller must
     * check the data before it runs the transaction again.
     */
    static SQLException commitOutcomeUnknown(IOException e) {
        return new SQLNonTransientConnectionException("commit outcome unknown: the connection failed during the"
            + " COMMIT round trip, so whether the COMMIT took effect is not known (" + e.getMessage() + ")", "08007", e);
    }

    /** #249: the IOException carries an error answer of the server ('E'), so the server did answer. */
    static boolean serverAnswered(IOException e) {
        return String.valueOf(e.getMessage()).startsWith("query error:");
    }

    // ---- warnings (#151) -----------------------------------------------------
    // NPS answers EXPLAIN, SHOW, GROOM and some transaction commands with a
    // NOTICE, not with rows. Each notice becomes an SQLWarning (SQLSTATE
    // 01000): the notices of a statement go to the chain of its Statement,
    // the notices of a connection-level call (commit, rollback, the BEGIN
    // that the driver sends) go to the chain of this Connection.

    /** At most this many warnings in a chain; the oldest drop (as the wire layer does). */
    static final int MAX_WARNINGS = 100;
    /** The notices of the last statementQuery (empty when it sent nothing). */
    private java.util.List<String> statementNotices = java.util.Collections.emptyList();
    /** The notices of connection-level calls since the last clearWarnings(). */
    private final java.util.ArrayDeque<String> connectionNotices = new java.util.ArrayDeque<>();
    private long connectionNoticeChars;

    /** #151: the notices of the last statementQuery. */
    java.util.List<String> statementNotices() { return statementNotices; }

    /** Run a connection-level query; its notices go to the Connection chain, also on failure. */
    private WireConnection.Result connTracked(String sql) throws IOException, SQLException {
        try {
            return tracked(sql);
        } finally {
            for (String n : sender.notices()) {
                connectionNotices.addLast(n);
                connectionNoticeChars += n.length();
                // Rule F: capped by count and by size, as the wire layer caps one query.
                while (connectionNotices.size() > 1 && (connectionNotices.size() > MAX_WARNINGS
                        || connectionNoticeChars > WireConnection.MAX_NOTICE_BYTES))
                    connectionNoticeChars -= connectionNotices.removeFirst().length();
            }
        }
    }

    /** The NOTICE text as NPS sends it, "NOTICE:  text", as an SQLWarning chain (null when empty). */
    static SQLWarning warnings(Iterable<String> notices) {
        SQLWarning head = null;
        for (String n : notices) {
            String text = n.startsWith("NOTICE:") ? n.substring(7).trim() : n;
            SQLWarning w = new SQLWarning(text, "01000");
            if (head == null) head = w; else head.setNextWarning(w);
        }
        return head;
    }

    /**
     * Run one driver-internal query (metadata, isValid). It never opens a
     * transaction, but inside one it is part of it: a failure marks the
     * transaction failed, and an aborted transaction refuses it, because the
     * server would answer with no rows.
     */
    WireConnection.Result metaQuery(String sql) throws IOException, SQLException {
        synchronized (queryLock) {
            if (txFailed) throw aborted();
            try {
                return tracked(sql);
            } finally {
                lastSteps();   // review M4: the caller has the Result; the wire keeps no copy
            }
        }
    }

    /** True while a transaction is open on the server. */
    boolean inTransaction() { return inTx; }

    /**
     * #1031 (pooled handle close): switch auto-commit on, and send nothing.
     * setAutoCommit(true) commits an open transaction (JDBC), and a pool
     * must never commit the work of a borrower. So an open transaction here
     * is an error, and the flag stays as it is. The caller holds queryLock,
     * so no statement of another thread can open a transaction in between.
     */
    void autoCommitOnForPool() throws SQLException {
        checkOpen();
        if (inTx) throw new SQLException("auto-commit was not switched on: a transaction is still open on the pooled"
            + " connection (it is never committed for the next borrower)", "25000");
        autoCommit = true;
    }

    /** #184: a statement failed in the open transaction (the server ignores the rest). */
    boolean transactionFailed() { return txFailed; }

    /** #184: the batch fast path saw a result it cannot trust inside the
     *  open transaction; commit() must then roll back, as after a failed statement. */
    void markTransactionFailed() { if (inTx) txFailed = true; }

    /** Section 6 (statusmessage): the last command tag of the last query, or null. */
    String lastCommandTag() { return sender.lastTag(); }

    /** The row count of the last command tag of the last query, or -1. */
    long lastUpdateCount() { return sender.updateCount(); }

    /** #150: the results of the last query that the wire layer did not store (past its cap). */
    int droppedSteps() { return sender.droppedSteps(); }

    /** #150: a copy of the results of the last query, or null when the sender has none. */
    java.util.List<WireConnection.Step> lastSteps() {
        java.util.List<WireConnection.Step> s = sender.steps();
        if (s == null) return null;
        // Review M4: the caller owns the results now. The wire keeps no
        // reference, so the rows go when the caller drops them.
        java.util.List<WireConnection.Step> mine = new java.util.ArrayList<>(s);
        s.clear();
        return mine;
    }

    /** Rule F: one query of this connection at a time, with the state it
     *  reads after the send (tags, results, notices). A cancel and close()
     *  never take it. */
    final Object queryLock = new Object();

    private WireConnection.Result tracked(String sql) throws IOException, SQLException {
        synchronized (queryLock) {
            // #1076: every query that the driver sends is a run. A metadata
            // query, a session probe, commit() and rollback() had no run, so
            // close() and abort() from another thread did not see them and
            // closed the socket under the running query (NPS 7.2 restarts
            // then, 9.10). A query inside the run of a statement keeps that run.
            long own = 0;
            synchronized (cancelLock) { if (runId == 0) own = beginRun(null); }
            try {
                return tracked0(sql);
            } finally {
                if (own != 0) { endRun(own); awaitCancels(); }
            }
        }
    }

    private WireConnection.Result tracked0(String sql) throws IOException, SQLException {
        // #188: after a cancel of this run, nothing more of it goes out (the
        // cancel can have reached the server between two of its queries).
        if (cancelledCurrentRun())
            throw new IOException("query error: ERROR:  " + SmartWireStatement.QUERY_CANCELLED
                + ". (the call was cancelled before this statement; the driver did not send it)");
        lastSent = sql;
        // #816: a streamed set of an earlier statement is still on the socket.
        // Read its rest into memory first, and follow its transaction tags.
        if (wire != null) {
            WireConnection.Result open = wire.openResult();
            if (open != null) streamMore(null, open, WireConnection.RESUME_BUFFER, 0, 0, false);
        }
        WireConnection.Result r;
        try {
            r = sender.send(sql);
        } catch (IOException e) {
            // #956 (coordinator decision): a char_varchar_encoding decode error
            // is the driver's own read error. The server ran the text with no
            // error, so the transaction stays usable (no 25P02 after it).
            boolean serverFailed = !(e instanceof WireConnection.CharDecodeFailure);
            if (inTx && serverFailed) txFailed = true;
            boolean ignored = track();   // "BEGIN; bad" ends with the BEGIN applied
            if (inTx && serverFailed) txFailed = true;
            if (!serverFailed && ignored) txFailed = true;   // the tags say the server ignored a statement
            // Rule F: a closed session has no transaction (the server rolls it back).
            if (!sender.open()) { inTx = false; txFailed = false; }
            throw e;
        }
        boolean ignoredNow = track();
        // #1064 (9.10.1): a cancel request went out for this run, and the
        // answer still ended with no error: the cancel crossed the 'Z'. In a
        // transaction the server then aborts it and sends a late 'E' and 'Z'.
        // Wait a short time for them and read them here, so the next
        // statement never reads them as its own answer.
        String late = lateCancelAnswer();
        if (late != null) {
            if (inTx) txFailed = true;
            throw new WireConnection.LateCancelAbort(late);
        }
        if (ignoredNow) {
            txFailed = true;
            throw new SQLException("the server ignored the statement: the transaction is aborted because an"
                + " earlier statement in it failed; call rollback()", "25P02");
        }
        return r;
    }

    /**
     * #816: read more of the streamed set r (see WireConnection.resume).
     * asRun: register the read as a run of st, so Statement.cancel() reaches
     * a read that waits on the server. A read inside another run (the start
     * of a new query) must not replace that run. Returns the error that ended
     * the answer, mapped to a SQLException, or null. The error stays on
     * r.failure too, so a later read of the set throws it.
     */
    SQLException streamMore(SmartWireStatement st, WireConnection.Result r, int mode, int fetch, int keepFrom, boolean asRun) {
        return streamMore(st, r, mode, fetch, keepFrom, asRun, 0);
    }

    /**
     * #816: as above; timeoutMs > 0 is the rest of the query timeout. The
     * timer runs only while this call waits for the server, so the time of
     * the application between two next() calls never counts.
     */
    SQLException streamMore(SmartWireStatement st, WireConnection.Result r, int mode, int fetch, int keepFrom,
                            boolean asRun, long timeoutMs) {
        if (wire == null) return null;
        synchronized (queryLock) {
            if (wire.openResult() != r) return null;
            long id = asRun ? beginRun(st) : 0;
            final java.util.concurrent.atomic.AtomicBoolean fired = new java.util.concurrent.atomic.AtomicBoolean();
            java.util.concurrent.ScheduledFuture<?> timer = null;
            if (asRun && timeoutMs > 0 && wire.hasBackendKey())
                timer = SmartWireStatement.schedule(() -> SmartWireStatement.async(() -> {
                    try {
                        fired.set(true);
                        if (!cancelRun(id)) fired.set(false);
                    } catch (SQLException | RuntimeException e) {
                        fired.set(false);
                        LOG.warning("query timeout expired in a result set read but the cancel failed: " + e.getMessage());
                    }
                }), timeoutMs);
            IOException err = null;
            // #828 (owner decision): a drain (mode DISCARD: ResultSet.close,
            // Statement.close, Connection.close) has a no-data limit. The
            // socket read timeout restarts at each read, so a slow answer that
            // keeps coming ends with no error; a silent server ends the drain.
            // It is set and reset here, under the query lock, so no other read inherits it.
            int oldTimeout = mode == WireConnection.RESUME_DISCARD
                ? wire.setIdleReadTimeout((int) Math.min(Integer.MAX_VALUE, Math.max(1, drainTimeoutMs))) : -1;
            try {
                wire.resume(r, mode, fetch, keepFrom);
            } catch (OutOfMemoryError e) {
                err = outOfMemory(wire, e);
            } catch (RuntimeException | LinkageError e) {
                err = internalWireError(wire, e);
            } catch (IOException e) {
                err = e;
            } finally {
                if (oldTimeout >= 0) wire.setIdleReadTimeout(oldTimeout);
            }
            SQLException mapped = null;
            try {
                if (err != null) {
                    r.failure = err;
                    // As tracked0: the server ended the answer with an error.
                    // #956: a decode error alone leaves the transaction usable.
                    boolean serverFailed = !(err instanceof WireConnection.CharDecodeFailure);
                    if (inTx && serverFailed) txFailed = true;
                    boolean ignored = track();
                    if (inTx && serverFailed) txFailed = true;
                    if (!serverFailed && ignored) txFailed = true;
                    if (!sender.open()) { inTx = false; txFailed = false; }
                    if (asRun) awaitCancels();
                    boolean cancelled = (asRun && wasCancelled(id)) || r.cancelSent;
                    if (fired.get() && cancelled && SmartWireStatement.cancelText(String.valueOf(err.getMessage())))
                        mapped = new SQLTimeoutException("the query timeout expired while the driver waited for rows;"
                            + " the driver cancelled the statement (server: " + err.getMessage() + ")", "57014", err);
                    else if (mode == WireConnection.RESUME_DISCARD && !wire.isOpen()) mapped = drainTimeoutError(err);
                    else mapped = streamError(err, cancelled);
                } else if (!r.more) {
                    // The tags of the statements after the set (for example a COMMIT).
                    if (track()) txFailed = true;
                    // #1064: a cancel that crossed the 'Z' of the set (see tracked0).
                    try {
                        String late = lateCancelAnswer();
                        if (late != null) {
                            if (inTx) txFailed = true;
                            r.failure = new WireConnection.LateCancelAbort(late);
                        }
                    } catch (IOException e) { r.failure = e; }
                    if (r.failure != null) {
                        boolean cancelled = (asRun && wasCancelled(id)) || r.cancelSent;
                        mapped = fired.get() && cancelled
                            ? new SQLTimeoutException("the query timeout expired while the driver waited for rows;"
                                + " the driver cancelled the statement (server: " + r.failure.getMessage() + ")", "57014", r.failure)
                            : streamError(r.failure, cancelled);
                    }
                }
            } finally {
                if (timer != null) timer.cancel(false);
                if (asRun) { endRun(id); awaitCancels(); }
            }
            return mapped;
        }
    }

    private boolean isOpenSession() { return sender.open(); }

    /**
     * #1064: after an answer that ended with no error. When a cancel request
     * of this session went out and a transaction is open, wait at most
     * lateCancelErrorWaitMs for the late answer of the cancel and return the
     * server text; null when none came. A protocol error closes the session.
     */
    private String lateCancelAnswer() throws IOException {
        if (wire == null) return null;
        awaitCancels();   // a send in progress ends first (EOF of its socket)
        if (!wire.lateCancelPossible() || !inTx) return null;
        String late;
        try { late = wire.takeLateCancel(WireConnection.lateCancelErrorWaitMs); }
        catch (IOException e) {
            if (!sender.open()) { inTx = false; txFailed = false; }
            throw e;
        }
        return late;
    }

    /**
     * #816 (review of PR #824): Statement.cancel() between two batch reads.
     * No run is registered then, so cancelRunning finds nothing. When the
     * open streamed set belongs to st, send the cancel request. sendCancel
     * waits until the server closes the cancel socket (the cancel is applied),
     * and nothing else goes out before the drain reads the answer to its
     * 'Z', so the cancel cannot reach a later statement (#188). The next read
     * or close of the set reads the rest; next() then throws 57014.
     */
    boolean cancelStream(SmartWireStatement st, WireConnection.Result r) throws SQLException {
        if (wire == null || r == null || closed || !sender.open() || wire.openResult() != r) return false;
        if (!wire.hasBackendKey()) throw new SQLException(NO_CANCEL_KEY);
        r.cancelSent = true;
        try {
            warnPlainCancelOnce(wire.isTls());
            // #1064 (9.10.1): the rest of the set, with its 'Z', can be here
            // already. Hold the cancel until a read of the set must wait for
            // the server; the 'Z' voids it. The 30 s bound sends it also when
            // the caller reads no more.
            WireConnection.Hold h = wire.holdCancel(true);
            if (h == null) { wire.sendCancel(); return true; }
            if (h.voided()) { r.cancelSent = false; return false; }
            SmartWireStatement.async(() -> {
                try {
                    if (!h.await() || !h.claim()) return;
                } catch (InterruptedException e) { Thread.currentThread().interrupt(); return; }
                // The end of a call waits for this send (F2 addendum 3).
                synchronized (cancelLock) { cancelsInFlight++; }
                try {
                    if (wire.busyGeneration() == h.gen) { warnPlainCancelOnce(wire.isTls()); wire.sendCancel(); }
                } catch (IOException | RuntimeException e) {
                    LOG.warning("the held cancel request of the open result set failed: " + e.getMessage());
                } finally {
                    releaseCancelCount();
                }
            });
            return true;
        } catch (IOException e) {
            r.cancelSent = false;
            throw new SQLException("cancel of the open result set failed: " + e.getMessage(), e);
        }
    }

    /** #816: the SQLException for an error that ended a streamed answer. */
    SQLException streamError(IOException e, boolean cancelled) {
        String m = String.valueOf(e.getMessage());
        if (cancelled && SmartWireStatement.cancelText(m))
            return new SQLException("Query failed: the statement was cancelled (server: " + m + ")", "57014", e);
        if (e instanceof OutOfMemoryRecovered) return new SQLException("Query failed: " + m, "53200", e);
        // #956: CHAR or VARCHAR bytes that char_varchar_encoding refused; the session is in step.
        if (e instanceof WireConnection.CharDecodeFailure) return new java.sql.SQLDataException("Query failed: " + m, "22021", e);
        if (e instanceof InternalWireError || isClosed())
            return new SQLNonTransientConnectionException("Query failed: " + m
                + (m.contains("the connection is closed") ? "" : "; the connection is closed"), "08006", e);
        if (serverAnswered(e)) return SqlStates.exception("Query failed: " + m, m, e);
        return new SQLException("Query failed: " + m, e);
    }

    private boolean cancelledCurrentRun() {
        synchronized (cancelLock) { return runId != 0 && (cancelledRun == runId || stoppedRun == runId); }
    }

    /** Follow the command tags of the last query; true when the server ignored a statement. */
    private boolean track() {
        String tx = sender.txTag();
        if ("BEGIN".equals(tx)) { inTx = true; txFailed = false; }
        else if ("COMMIT".equals(tx) || "ROLLBACK".equals(tx)) {
            inTx = false; txFailed = false;
            // SQL text "INSERT a; COMMIT; INSERT b" in manual-commit mode:
            // INSERT b ran after the COMMIT, outside any transaction, and the
            // server committed it. A later rollback() cannot undo it.
            if (!autoCommit && sender.tagsAfterTx() > 0)
                LOG.warning("SQL text ended the transaction with " + tx + " and ran " + sender.tagsAfterTx()
                    + " more statement(s) after it in auto-commit; rollback() cannot undo them");
        }
        return sender.abortState();
    }

    private static SQLException aborted() {
        return new SQLException("the transaction is aborted because a statement in it failed;"
            + " call rollback() before the next statement", "25P02");
    }

    /** First keyword ROLLBACK, after blanks and comments: allowed in a failed transaction (ends it). */
    static boolean isRollback(String sql) { return firstKeyword(sql, "ROLLBACK"); }

    /** First keyword COMMIT (also COMMIT WORK), after blanks and comments. */
    static boolean isCommit(String sql) { return firstKeyword(sql, "COMMIT"); }

    /** #249: first keyword END (END, END WORK, END TRANSACTION): NPS runs it as COMMIT. */
    static boolean isEnd(String sql) { return firstKeyword(sql, "END"); }

    private static boolean firstKeyword(String sql, String kw) {
        if (sql == null) return false;
        int i = 0, n = sql.length();
        while (i < n) {
            char ch = sql.charAt(i);
            if (Character.isWhitespace(ch)) i++;
            else if (sql.startsWith("--", i)) i = biz.smartassociates.smartwire.jdbc.proto.SqlLexer.lineCommentEnd(sql, i);   // CR or LF ends it
            else if (sql.startsWith("/*", i)) {   // #185: block comments nest
                i = biz.smartassociates.smartwire.jdbc.proto.SqlLexer.skipBlockComment(sql, i);
                if (i < 0) return false;
            }
            else break;
        }
        int k = kw.length();
        return sql.regionMatches(true, i, kw, 0, k)
            && (i + k == n || !(Character.isLetterOrDigit(sql.charAt(i + k)) || sql.charAt(i + k) == '_'));
    }

    private void txQuery(String sql) throws SQLException {
        try {
            connTracked(sql);
        } catch (IOException e) {
            throw new SQLException(sql + " failed: " + e.getMessage(), e);
        }
    }

    @Override
    public void setAutoCommit(boolean v) throws SQLException {
        checkOpen();
        refuseInBlock("setAutoCommit()");
        if (v == autoCommit) return;
        // JDBC: switching auto-commit on commits the open transaction.
        if (v && inTx) commit();
        autoCommit = v;
    }

    @Override public boolean getAutoCommit() throws SQLException { checkOpen(); return autoCommit; }

    @Override
    public void commit() throws SQLException {
        checkOpen();
        refuseInBlock("commit()");
        // In auto-commit mode only a transaction that SQL text opened (BEGIN) can be committed.
        if (autoCommit && !inTx) throw new SQLException("commit() in auto-commit mode: call setAutoCommit(false) first", "25000");
        if (!inTx) return;   // nothing ran since the last commit or rollback
        if (txFailed) {
            txQuery("ROLLBACK");
            throw new SQLException("the transaction was rolled back, not committed: a statement in it failed", "40000");
        }
        try {
            connTracked("COMMIT");
        } catch (IOException e) {
            boolean answered = sender.open() && serverAnswered(e);
            // #249: never send ROLLBACK on a dead socket. On a live socket the
            // ROLLBACK ends whatever is left, so the next statement starts clean.
            if (sender.open()) {
                try { connTracked("ROLLBACK"); } catch (IOException | SQLException re) {
                    LOG.warning("ROLLBACK after a failed COMMIT failed: " + re.getMessage());
                }
            }
            inTx = false; txFailed = false;
            // #249: only an error answer of the server makes the outcome known.
            // A lost connection or an unread answer leaves it unknown.
            if (!answered) throw commitOutcomeUnknown(e);
            throw new SQLException("COMMIT failed, the transaction is rolled back: " + e.getMessage(), "40000", e);
        }
        // #282: the tag COMMIT with the notice "COMMIT ignored": the server
        // had aborted the transaction and rolled it back.
        String ignored = commitIgnoredNotice(sender.notices());
        if (ignored != null) throw commitIgnored(ignored);
        // #249: a ROLLBACK tag ends the transaction too, so the inTx check
        // alone let a rolled-back COMMIT return as a success.
        if ("ROLLBACK".equals(sender.txTag())) throw rolledBackNotCommitted();
        if (inTx) throw new SQLException("COMMIT did not end the transaction (last transaction tag " + sender.txTag() + ")", "40000");
    }

    @Override
    public void rollback() throws SQLException {
        checkOpen();
        refuseInBlock("rollback()");
        if (autoCommit && !inTx) throw new SQLException("rollback() in auto-commit mode: call setAutoCommit(false) first", "25000");
        if (!inTx) return;
        txQuery("ROLLBACK");
    }

    // ---- CATALOG-AND-LOAD.md section 6: transaction(work) ----------------------

    /** True while the work of transaction() runs. */
    private volatile boolean txBlock;

    private void refuseInBlock(String what) throws SQLException {
        // An early commit() would make the rest of the work a second
        // transaction, and an error after it could no longer undo the
        // committed part.
        if (txBlock) throw new SQLException(what + " inside transaction(): the transaction ends at the end of the work", "25000");
    }

    @Override public <T> T transaction(SmartWireSession.Work<T> work) throws SQLException {
        return runTransaction(this, work);
    }

    /**
     * Section 6 (item 10 of the port rules): the work of one transaction.
     * exposed is the connection that the work gets: this connection, or the
     * handle of a pooled connection, so that the statements of the work
     * belong to the handle and close with it (item 16).
     */
    <T> T runTransaction(Connection exposed, SmartWireSession.Work<T> work) throws SQLException {
        checkOpen();
        if (work == null) throw new SQLException("transaction(): the work is null", "HY009");
        if (txBlock)
            throw new SQLException("nested transaction(): NPS has no savepoints, so the work of a transaction cannot hold"
                + " another one", "25000");
        if (inTx || txFailed)
            // With auto-commit off, a statement before the call opened a
            // transaction. The commit at the end would commit that work too.
            throw new SQLException("transaction(): a transaction is already open; call commit() or rollback() first", "25000");
        boolean saved = autoCommit;
        autoCommit = false;   // the next statement of the work sends BEGIN
        txBlock = true;
        T result;
        try {
            result = work.run(exposed);
        } catch (Throwable t) {
            txBlock = false;
            try {
                if (!isClosed() && (inTx || txFailed)) rollback();
            } catch (SQLException | RuntimeException rb) {
                // The error of the work is the one the caller needs. A failed
                // ROLLBACK closes or breaks the connection, and the server rolls
                // back the transaction of a closed session.
                // Log privacy: the message of t can hold row data (a load names
                // its bad rows), so WARNING names only its class and SQLSTATE.
                LOG.warning("transaction(): the ROLLBACK after " + t.getClass().getName()
                    + (t instanceof SQLException ? " (SQLSTATE " + ((SQLException) t).getSQLState() + ")" : "") + " failed: " + rb);
                if (LOG.isLoggable(java.util.logging.Level.FINE)) LOG.fine("transaction(): the error before the failed ROLLBACK: " + t);
                t.addSuppressed(rb);
            } finally {
                autoCommit = saved;
            }
            throw t;
        }
        txBlock = false;
        try {
            if (exposed != this && exposed.isClosed()) {
                // The work closed its pooled handle. The handle cleanup could not
                // end the transaction (it is refused inside the work), so roll
                // back here: a commit would write the work of a closed handle.
                if (!isClosed() && (inTx || txFailed)) rollback();
                throw new SQLException("transaction(): the work closed its connection handle; the transaction is rolled"
                    + " back, not committed", "08003");
            }
            // commit() rolls back a failed transaction and throws 40000: never a false success.
            if (inTx || txFailed) commit();
            else checkOpen();   // a work that closed the connection never reads as a commit
        } finally {
            autoCommit = saved;
        }
        return result;
    }

    /**
     * NPS runs every transaction as SERIALIZABLE. It accepts SET ... ISOLATION
     * LEVEL for every level and changes nothing (measured with two sessions
     * on NPS 11.2). JDBC lets a driver use a stricter level than the one
     * asked for, so every level except NONE is accepted as SERIALIZABLE.
     */
    @Override
    public void setTransactionIsolation(int level) throws SQLException {
        checkOpen();
        switch (level) {
            case TRANSACTION_READ_UNCOMMITTED: case TRANSACTION_READ_COMMITTED:
            case TRANSACTION_REPEATABLE_READ: case TRANSACTION_SERIALIZABLE:
                if (level != TRANSACTION_SERIALIZABLE && LOG.isLoggable(java.util.logging.Level.FINE))
                    LOG.fine("isolation level " + level + " runs as SERIALIZABLE: NPS has no other level");
                return;
            case TRANSACTION_NONE:
                throw new SQLException("TRANSACTION_NONE is not supported: NPS always runs statements in a transaction", "HY024");
            default:
                throw new SQLException("unknown transaction isolation level " + level, "HY024");
        }
    }

    @Override public int getTransactionIsolation() throws SQLException { checkOpen(); return TRANSACTION_SERIALIZABLE; }

    // ---- catalog / metadata ------------------------------------------------

    /** #349: the database of the session; setCatalog changes it with SET CATALOG. */
    private volatile String catalog;
    @Override public String getCatalog() { return catalog != null ? catalog : database; }
    /**
     * #349: DBeaver switches the active database with setCatalog. Before, the
     * call did nothing, so the tool showed one database and queried another.
     * NPS has SET CATALOG (live, 7.2 and 11.2); a refusal reaches the caller.
     */
    @Override public void setCatalog(String name) throws SQLException {
        checkOpen();
        if (name == null || name.isEmpty() || name.equals(getCatalog())) return;
        sessionCommand("SET CATALOG " + ident(name));
        catalog = name;
    }
    /** #349: the server knows the current schema; ask it (SQL text can change it). */
    @Override public String getSchema() throws SQLException {
        checkOpen();
        try {
            WireConnection.Result r = metaQuery("SELECT CURRENT_SCHEMA");
            return r.rows.isEmpty() ? null : r.rows.get(0)[0];
        } catch (IOException e) {
            throw SqlStates.exception("getSchema failed: " + e.getMessage(), e.getMessage(), e);
        }
    }
    /**
     * #1031: the database and the schema of the session, as the server names
     * them, in one query. A pooled handle close restores both with SET
     * CATALOG and SET SCHEMA. Null when the server sent no row.
     */
    String[] serverPlace() throws SQLException {
        checkOpen();
        try {
            WireConnection.Result r = metaQuery("SELECT CURRENT_CATALOG, CURRENT_SCHEMA");
            if (r.rows.isEmpty() || r.rows.get(0).length < 2) return null;
            return new String[]{r.rows.get(0)[0], r.rows.get(0)[1]};
        } catch (IOException e) {
            throw SqlStates.exception("SELECT CURRENT_CATALOG, CURRENT_SCHEMA failed: " + e.getMessage(), e.getMessage(), e);
        }
    }
    @Override public void setSchema(String schema) throws SQLException {
        checkOpen();
        if (schema == null || schema.isEmpty()) throw new SQLException("setSchema: the schema name is empty", "HY024");
        sessionCommand("SET SCHEMA " + ident(schema));
    }
    private volatile boolean readOnly;
    @Override public boolean isReadOnly() throws SQLException { checkOpen(); return readOnly; }
    /**
     * #349: NPS has SET SESSION READ ONLY: the server then refuses INSERT,
     * UPDATE, DELETE and DDL (live, 7.2 and 11.2). Before, the hint did
     * nothing and a read-only connection wrote. JDBC forbids the call inside
     * a transaction.
     */
    @Override public void setReadOnly(boolean ro) throws SQLException {
        checkOpen();
        if (ro == readOnly) return;
        if (inTx) throw new SQLException("setReadOnly: a transaction is open; commit or roll back first", "25001");
        sessionCommand(ro ? "SET SESSION READ ONLY" : "SET SESSION READ WRITE");
        readOnly = ro;
    }

    /** #349: a session command outside any transaction; a server error keeps its SQLSTATE. */
    private void sessionCommand(String sql) throws SQLException {
        try {
            synchronized (queryLock) {
                if (txFailed) throw aborted();
                connTracked(sql);
            }
        } catch (IOException e) {
            throw SqlStates.exception(sql + " failed: " + e.getMessage(), e.getMessage(), e);
        }
    }

    /** An NPS identifier: plain when NPS folds it to itself, else quoted. */
    static String ident(String name) {
        if (name.matches("[A-Z_][A-Z0-9_$]*")) return name;
        return "\"" + name.replace("\"", "\"\"") + "\"";
    }
    // ---- #956: DDL reconstruction (SmartWireCatalog) --------------------------

    /** #956: the NPS release numbers of this session, read once (the catalog rows have version ranges). */
    private int[] catalogVersion;

    private int[] catalogVersion() throws SQLException {
        synchronized (queryLock) {
            if (catalogVersion != null) return catalogVersion;
            // The version query is a row of the file too. Its range must hold
            // every release, so the lowest supported release picks it.
            java.util.Map<String, Object> row = CatalogQueries.query(CatalogQueries.shipped(), "nps_version", new int[]{7, 2});
            java.util.List<java.util.Map<String, String>> rows =
                catalogRows(row, CatalogQueries.build(row, java.util.Collections.<String, Object>emptyMap()));
            if (rows.size() != 1 || rows.get(0).get("version") == null)
                throw new SQLException("the server gave no version text; the driver cannot choose the catalog queries", "XX000");
            catalogVersion = CatalogQueries.parseVersion(rows.get(0).get("version"));
            return catalogVersion;
        }
    }

    /**
     * #956: run one catalog query. It never opens a transaction (metaQuery).
     * A failed read is an error; the column count must match the 'columns'
     * of the query row, so a changed view never gives a value under a wrong name.
     */
    private java.util.List<java.util.Map<String, String>> catalogRows(java.util.Map<String, Object> queryRow, String sql) throws SQLException {
        WireConnection.Result r = catalogResult(queryRow, sql);
        java.util.List<?> cols = (java.util.List<?>) queryRow.get("columns");
        java.util.List<java.util.Map<String, String>> out = new java.util.ArrayList<>();
        for (String[] row : r.rows) {
            if (row.length != cols.size())
                throw new SQLException("catalog query '" + queryRow.get("key") + "' gave " + row.length + " columns, not the "
                    + cols.size() + " of catalog-queries.json", "XX000");
            java.util.Map<String, String> m = new java.util.LinkedHashMap<>();
            for (int i = 0; i < row.length; i++) m.put(cols.get(i).toString(), row[i]);
            out.add(m);
        }
        return out;
    }

    /** #956: the complete row set of one catalog query; a failed read is an error, never an empty set. */
    private WireConnection.Result catalogResult(java.util.Map<String, Object> queryRow, String sql) throws SQLException {
        WireConnection.Result r;
        try { r = metaQuery(sql); }
        catch (IOException e) {
            String m = String.valueOf(e.getMessage());
            if (serverAnswered(e)) throw SqlStates.exception("catalog query '" + queryRow.get("key") + "' failed: " + m, m, e);
            throw new SQLException("catalog query '" + queryRow.get("key") + "' failed: " + m, isClosed() ? "08006" : null, e);
        }
        if (r == null) throw new SQLException("catalog query '" + queryRow.get("key") + "' gave no row set", "XX000");
        if (r.more) throw new SQLException("catalog query '" + queryRow.get("key") + "': the row set is not complete", "XX000");
        return r;
    }

    // ---- CATALOG-AND-LOAD.md sections 3 to 5: the catalog lists and the DDL export ----

    /**
     * The generic catalog query: the rows as a client-side result set, as
     * DatabaseMetaData gives them. The columns carry the names of the file
     * and the types of the server. The server must give exactly the columns
     * of the file (names and count): a view of another NPS release with
     * other columns must never put a value under a wrong name.
     */
    @Override public ResultSet catalogQuery(String key, java.util.Map<String, ?> params) throws SQLException {
        checkOpen();
        if (key == null || key.trim().isEmpty()) throw new SQLException("catalogQuery: the query key is empty", "HY024");
        java.util.Map<String, Object> doc = CatalogQueries.shipped();
        java.util.Map<String, Object> row = CatalogQueries.query(doc, key.trim(), catalogVersion());
        // build(): a null value takes the default of the file (parameter_contract.null_means_default).
        WireConnection.Result r = catalogResult(row, CatalogQueries.build(row,
            params == null ? java.util.Collections.<String, Object>emptyMap() : params));
        java.util.List<?> cols = (java.util.List<?>) row.get("columns");
        String[] names = new String[cols.size()];
        for (int i = 0; i < names.length; i++) names[i] = cols.get(i).toString().toLowerCase(java.util.Locale.ROOT);
        boolean same = r.cols() == names.length;
        for (int i = 0; same && i < names.length; i++) same = names[i].equals(String.valueOf(r.colNames[i]).toLowerCase(java.util.Locale.ROOT));
        if (!same)
            throw new SQLException("catalog query '" + key + "': the server gave the columns " + String.join(", ", r.colNames)
                + ", and catalog-queries.json names " + String.join(", ", names), "XX000");
        if (r.rows.isEmpty() && "not_found".equals(row.get("empty_means")))
            throw new SQLException("catalog query '" + key + "' found no row: no such object (a name is the name as NPS stores it,"
                + " so an unquoted name is upper case)", "42704");
        WireConnection.Result out = new WireConnection.Result(names, r.oids, r.typmods, r.typmodHeader);
        out.rows.addAll(r.rows);
        return new SmartWireResultSet(null, out);
    }

    /** CATALOG-AND-LOAD.md 5.1: the identifier_case of the server, read once for each connection. */
    private volatile String identifierCase;

    @Override public String getIdentifierCase() throws SQLException {
        checkOpen();
        String known = identifierCase;
        if (known != null) return known;
        java.util.Map<String, Object> doc = CatalogQueries.shipped();
        int[] version = catalogVersion();
        synchronized (queryLock) {
            if (identifierCase != null) return identifierCase;
            java.util.Map<String, Object> row = CatalogQueries.query(doc, String.valueOf(CatalogQueries.folds(doc).get("query")), version);
            java.util.List<java.util.Map<String, String>> rows = catalogRows(row, CatalogQueries.build(row, java.util.Collections.<String, Object>emptyMap()));
            if (rows.size() != 1)
                throw new SQLException("the server gave " + rows.size() + " identifier_case rows, not 1", "XX000");
            String value = rows.get(0).get("identifier_case");
            // An unknown case is an error now, and it is not kept: a guess
            // would fold every later name the wrong way.
            CatalogQueries.foldOf(doc, value);
            identifierCase = value;
            return value;
        }
    }

    /** A name of the caller as SQL reads it (5.1); the identifier_case query runs only for a plain name. */
    private String fold(String name) throws SQLException {
        return CatalogQueries.foldName(CatalogQueries.shipped(), this::getIdentifierCase, name);
    }

    // ---- CATALOG-AND-LOAD.md section 7: the bulk load (SmartWireLoad) ----------

    @Override public SmartWireLoad.Result loadRows(String table, java.util.List<?> rows, SmartWireLoad.Options options) throws SQLException {
        checkOpen();
        return BulkLoad.loadRows(this, table, rows, options);
    }

    @Override public SmartWireLoad.Result loadCsv(String table, java.nio.file.Path path, SmartWireLoad.CsvOptions options) throws SQLException {
        checkOpen();
        return BulkLoad.loadCsv(this, table, path, options);
    }

    /** Section 7: the NPS release numbers of this session (the rows of bulk-load.json have version ranges). */
    int[] loadVersion() throws SQLException { return catalogVersion(); }

    /** Section 7: the rows of the catalog query 'columns' for one relation; empty when it does not exist. */
    java.util.List<java.util.Map<String, String>> relationColumns(String schema, String relation) throws SQLException {
        java.util.Map<String, Object> row = CatalogQueries.query(CatalogQueries.shipped(), "columns", catalogVersion());
        java.util.Map<String, Object> params = new java.util.HashMap<>();
        params.put("schema", schema);
        params.put("relation", relation);
        return catalogRows(row, CatalogQueries.build(row, params));
    }

    /** Section 7: a statement failed in the open transaction, so the server ignores the rest until ROLLBACK. */
    boolean txFailedNow() { return txFailed; }

    /** Section 7: the localDataDir of the session, or null. */
    String localDataDir() { return wire == null ? null : wire.localDataDir; }

    @Override public java.util.List<String> exportDdl(String schema, String database, java.util.List<String> objects) throws SQLException {
        checkOpen();
        java.util.Map<String, Object> doc = CatalogQueries.shipped();
        int[] version = catalogVersion();
        // 5.1: "admin" exports ADMIN on an UPPERCASE server; "\"admin\"" finds no schema there.
        String s = fold(schema), d = fold(database);
        // One lock for all the queries of the export, as getDdl does.
        synchronized (queryLock) {
            return CatalogQueries.exportDdl(doc, version, s, d, objects, this::catalogRows);
        }
    }

    @Override public java.util.List<String> getDdlKinds() throws SQLException {
        checkOpen();
        return CatalogQueries.ddlKinds(CatalogQueries.shipped(), catalogVersion());
    }

    @Override public String getDdl(String kind, String schema, String name) throws SQLException {
        return String.join("\n", getDdlStatements(kind, null, schema, name, null));
    }

    @Override public java.util.List<String> getDdlStatements(String kind, String database, String schema, String name, String arguments)
            throws SQLException {
        checkOpen();
        if (kind == null || kind.trim().isEmpty()) throw new SQLException("getDdl: the object kind is empty", "HY024");
        java.util.Map<String, Object> doc = CatalogQueries.shipped();
        int[] version = catalogVersion();
        String k = kind.trim().toLowerCase(java.util.Locale.ROOT);
        if (!CatalogQueries.ddlKinds(doc, version).contains(k))
            throw new SQLException("getDdl: no DDL rule for the object kind '" + k + "' on this server; the kinds are "
                + CatalogQueries.ddlKinds(doc, version), "HY024");
        // 5.1: the names of the caller fold; the current database is a name as
        // NPS stores it and does not fold. The arguments of a procedure are type text.
        java.util.Map<String, Object> params = CatalogQueries.ddlParams(CatalogQueries.ddlObject(doc, k, version),
            fold(database), getCatalog(), fold(schema), fold(name), arguments);
        // One lock for all the queries of the object: no other statement of
        // this connection runs between them.
        synchronized (queryLock) {
            return CatalogQueries.renderDdl(doc, k, version, params, this::catalogRows);
        }
    }

    @Override public DatabaseMetaData getMetaData() throws SQLException {
        checkOpen();
        return new SmartWireDatabaseMetaData(this, wire);
    }
    @Override public SQLWarning getWarnings() throws SQLException { checkOpen(); return warnings(connectionNotices); }
    @Override public void clearWarnings() throws SQLException { checkOpen(); connectionNotices.clear(); connectionNoticeChars = 0; }
    /**
     * #691: the driver reads a result set to its end from memory and keeps it
     * after commit() and rollback() (live, NPS 7.2 and 11.2: 131072 rows read
     * to the end after a commit in the middle). So it holds cursors over
     * commit, and says so. Before, it reported CLOSE_CURSORS_AT_COMMIT.
     */
    @Override public int getHoldability() { return ResultSet.HOLD_CURSORS_OVER_COMMIT; }
    /**
     * #598, #691: the driver has only HOLD_CURSORS_OVER_COMMIT. A request for
     * CLOSE_CURSORS_AT_COMMIT leaves an SQLWarning, as a createStatement
     * downgrade does (#349).
     */
    @Override public void setHoldability(int h) throws SQLException {
        checkOpen();
        if (h != ResultSet.HOLD_CURSORS_OVER_COMMIT && h != ResultSet.CLOSE_CURSORS_AT_COMMIT)
            throw new SQLException("holdability must be HOLD_CURSORS_OVER_COMMIT (1) or CLOSE_CURSORS_AT_COMMIT (2), got " + h, "HY024");
        downgraded(ResultSet.TYPE_FORWARD_ONLY, ResultSet.CONCUR_READ_ONLY, h);
    }
    @Override public Map<String, Class<?>> getTypeMap() { return java.util.Collections.emptyMap(); }
    @Override public void setTypeMap(Map<String, Class<?>> map) { }
    /** #400: the text that the driver sends for a SQL text with JDBC escapes. */
    @Override public String nativeSQL(String sql) throws SQLException { checkOpen(); return Escapes.translate(sql); }
    /**
     * #349: an unknown client info name throws SQLClientInfoException; the
     * value was dropped in silence before. #691: ApplicationName is the
     * session's CLIENT_APPLICATION_NAME, the same row as the URL property
     * ApplicationName (#381), with the same value check. Pools set it here.
     */
    @Override public void setClientInfo(String name, String value) throws SQLClientInfoException {
        if (APP_INFO.equalsIgnoreCase(name)) { setApplicationName(value); return; }
        java.util.Map<String, ClientInfoStatus> failed = new java.util.HashMap<>();
        failed.put(String.valueOf(name), ClientInfoStatus.REASON_UNKNOWN_PROPERTY);
        throw new SQLClientInfoException("setClientInfo: the driver supports no client info property ('" + name + "')",
            "HY024", failed);
    }
    @Override public void setClientInfo(Properties properties) throws SQLClientInfoException {
        if (properties == null || properties.isEmpty()) return;
        java.util.Map<String, ClientInfoStatus> failed = new java.util.HashMap<>();
        for (String n : properties.stringPropertyNames()) if (!APP_INFO.equalsIgnoreCase(n)) failed.put(n, ClientInfoStatus.REASON_UNKNOWN_PROPERTY);
        if (failed.isEmpty()) {   // #691: JDBC: set all or none
            for (String n : properties.stringPropertyNames()) setApplicationName(properties.getProperty(n));
            return;
        }
        throw new SQLClientInfoException("setClientInfo: the driver supports no client info property " + failed.keySet(),
            "HY024", failed);
    }
    @Override public String getClientInfo(String name) throws SQLException {
        checkOpen();
        return APP_INFO.equalsIgnoreCase(name) ? applicationName : null;   // #691
    }
    @Override public Properties getClientInfo() throws SQLException {
        checkOpen();
        Properties p = new Properties();
        String a = applicationName;
        if (a != null) p.setProperty(APP_INFO, a);   // #691
        return p;
    }

    /** #691: SET CLIENT_APPLICATION_NAME through the session-settings row. A null value clears it. */
    private void setApplicationName(String value) throws SQLClientInfoException {
        java.util.Map<String, ClientInfoStatus> failed = java.util.Collections.singletonMap(APP_INFO, ClientInfoStatus.REASON_VALUE_INVALID);
        try {
            checkOpen();
            SessionSettings.Row r = SessionSettings.shippedCatalog().lookup(APP_ROW);
            if (r == null) throw new SQLException("the session-settings catalog has no row " + APP_ROW);
            String checked = SessionSettings.checkValue(r, value == null ? "" : value, "setClientInfo");
            metaQuery(SessionSettings.buildSql(r, checked));
            applicationName = value == null ? null : checked;
        } catch (SQLException | IOException e) {
            throw new SQLClientInfoException("setClientInfo(ApplicationName) failed: " + e.getMessage(),
                e instanceof SQLException && ((SQLException) e).getSQLState() != null ? ((SQLException) e).getSQLState() : "HY000", failed, e);
        }
    }
    @Override public int getNetworkTimeout() throws SQLException { checkOpen(); return 0; }
    /**
     * #349: a network timeout is a socket read timeout, and a read timeout
     * closes the socket under a running query. That restarts NPS 7.2 (#188).
     * So the driver refuses it with SQLFeatureNotSupportedException, and a
     * pool knows that it is not in effect (before, the call did nothing in
     * silence). isValid(t) and setQueryTimeout use cancel and drain instead.
     */
    @Override public void setNetworkTimeout(Executor executor, int milliseconds) throws SQLException {
        checkOpen();
        if (milliseconds < 0) throw new SQLException("setNetworkTimeout: the timeout must be 0 or more, got " + milliseconds, "HY024");
        if (milliseconds == 0) return;   // no timeout: what the driver does
        throw new SQLFeatureNotSupportedException("setNetworkTimeout: a socket read timeout would close the connection"
            + " under a running query, which restarts NPS 7.2; use isValid(timeout) or setQueryTimeout", "0A000");
    }
    /** #188: JDBC abort() returns at once; the close (cancel, drain, close) runs on the executor. */
    @Override public void abort(Executor executor) throws SQLException {
        if (executor == null) throw new SQLException("abort: the executor is null", "HY000");
        if (closed) return;
        executor.execute(() -> {
            try { close(); }
            catch (SQLException | RuntimeException e) { LOG.warning("abort(): the close failed: " + e.getMessage()); }
        });
    }

    @Override public <T> T unwrap(Class<T> iface) throws SQLException {
        if (iface.isInstance(this)) return iface.cast(this);
        throw new SQLException("Not a wrapper for " + iface);
    }
    @Override public boolean isWrapperFor(Class<?> iface) { return iface.isInstance(this); }

    private void checkOpen() throws SQLException {
        if (isClosed()) throw new SQLException("Connection is closed", "08003");   // #861: a pool reads class 08 as "evict"
    }
    private static SQLFeatureNotSupportedException unsupported(String what) {
        return new SQLFeatureNotSupportedException("netezza-jdbc: " + what + " not supported yet", "0A000");   // #688
    }

    // ---- prepared statements (client-side injection-safe interpolation) ----
    @Override public PreparedStatement prepareStatement(String sql) throws SQLException {
        checkOpen();
        return new SmartWirePreparedStatement(this, wire, sql);
    }
    // Result-set type/concurrency/holdability and generated-key hints are
    // accepted and ignored (result sets are forward-only and read-only).
    @Override public PreparedStatement prepareStatement(String sql, int a, int b) throws SQLException {
        PreparedStatement p = prepareStatement(sql); downgraded(a, b, ResultSet.HOLD_CURSORS_OVER_COMMIT); return p;
    }
    @Override public PreparedStatement prepareStatement(String sql, int a, int b, int c) throws SQLException {
        PreparedStatement p = prepareStatement(sql); downgraded(a, b, c); return p;
    }
    /** #349: NO_GENERATED_KEYS runs as prepareStatement(sql); a request for keys is refused, not ignored. */
    @Override public PreparedStatement prepareStatement(String sql, int autoGeneratedKeys) throws SQLException {
        SmartWireStatement.checkKeys(autoGeneratedKeys);
        return prepareStatement(sql);
    }
    @Override public PreparedStatement prepareStatement(String sql, int[] columnIndexes) throws SQLException { throw unsupported("generated keys (prepareStatement with column indexes)"); }
    @Override public PreparedStatement prepareStatement(String sql, String[] columnNames) throws SQLException { throw unsupported("generated keys (prepareStatement with column names)"); }

    // ---- not-yet-supported surface ----------------------------------------
    // #137: {call p(?)} and {? = call p(?)} run as NPS CALL; type,
    // concurrency and holdability hints are ignored as for prepareStatement.
    @Override public CallableStatement prepareCall(String sql) throws SQLException {
        checkOpen();
        return new SmartWireCallableStatement(this, wire, sql);
    }
    @Override public CallableStatement prepareCall(String sql, int a, int b) throws SQLException {
        CallableStatement c = prepareCall(sql); downgraded(a, b, ResultSet.HOLD_CURSORS_OVER_COMMIT); return c;
    }
    @Override public CallableStatement prepareCall(String sql, int a, int b, int c) throws SQLException {
        CallableStatement cs = prepareCall(sql); downgraded(a, b, c); return cs;
    }
    @Override public Savepoint setSavepoint() throws SQLException { throw unsupported("setSavepoint"); }
    @Override public Savepoint setSavepoint(String name) throws SQLException { throw unsupported("setSavepoint"); }
    @Override public void rollback(Savepoint savepoint) throws SQLException { throw unsupported("rollback(savepoint)"); }
    @Override public void releaseSavepoint(Savepoint savepoint) throws SQLException { throw unsupported("releaseSavepoint"); }
    /** #403: an empty in-memory Clob or Blob; setClob or setBlob sends its value as text or as x'..'. */
    @Override public Clob createClob() throws SQLException { checkOpen(); return new Lobs.MemClob(""); }
    @Override public Blob createBlob() throws SQLException { checkOpen(); return new Lobs.MemBlob(new byte[0]); }
    @Override public NClob createNClob() throws SQLException { checkOpen(); return new Lobs.MemClob(""); }   // #688
    @Override public SQLXML createSQLXML() throws SQLException { throw unsupported("createSQLXML"); }
    @Override public Array createArrayOf(String typeName, Object[] elements) throws SQLException { throw unsupported("createArrayOf"); }
    @Override public Struct createStruct(String typeName, Object[] attributes) throws SQLException { throw unsupported("createStruct"); }
}
