package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.io.IOException;
import java.sql.*;

/**
 * A simple (non-prepared) {@link Statement}. Sends the SQL text straight to NPS
 * over the shared {@link WireConnection} and, for row-returning queries, wraps
 * the decoded rows in a {@link SmartWireResultSet}.
 *
 * <p>Only the simple-query path is implemented here. Parameterised
 * {@link PreparedStatement} with injection-safe client-side interpolation is a
 * later increment.
 *
 * <p>#150: a SQL text with several statements gives one result per
 * statement, in order: a row set or an update count. execute() exposes the
 * first; getMoreResults() moves to the next. When statement k fails, the
 * SQLException says how many statements before it ran: in auto-commit mode
 * NPS has committed them (measured on NPS 7.2 and 11.2).
 */
class SmartWireStatement implements Statement, SmartWireStatus {

    private final SmartWireConnection connection;
    private final WireConnection wire;
    private SmartWireResultSet currentResultSet;
    private long updateCount = -1;   // #598: long, see getLargeUpdateCount
    /** #635: the row count of the whole SQL text for executeUpdate, or -1 for a text of one statement. */
    private long textCount = -1;
    /** #150: the results after the current one, in order. */
    private final java.util.ArrayDeque<WireConnection.Step> moreResults = new java.util.ArrayDeque<>();
    /** #151: the notices of the last execute, as SQLWarnings; cleared at the next execute. */
    private java.util.List<String> notices = java.util.Collections.emptyList();
    /** #150: row sets kept open by getMoreResults(KEEP_CURRENT_RESULT). */
    private final java.util.List<SmartWireResultSet> keptResultSets = new java.util.ArrayList<>();
    private boolean closed;
    /** #102: seconds; 0 = no limit. The session setting query_timeout gives
     *  the default, setQueryTimeout replaces it. */
    private int queryTimeout;

    /** Tests: runs at the start of a timer task, before the run-id check. */
    static volatile Runnable timerHookForTests;
    /** Tests (review L8): runs after the query of a run, before the run reads its results. */
    static volatile Runnable afterQueryForTests;

    /** One daemon timer for all statements. It never blocks: when a timer
     *  fires, it hands the cancel to CANCELLER. A cancel can block in its
     *  connect for up to 5 s, and on the timer thread that delayed the
     *  timeouts of every other statement in the process (found under load). */
    private static final java.util.concurrent.ScheduledThreadPoolExecutor TIMER;
    /** Daemon threads that send the cancels; idle threads end after 30 s. */
    private static final java.util.concurrent.ExecutorService CANCELLER;
    static {
        TIMER = new java.util.concurrent.ScheduledThreadPoolExecutor(1, r -> {
            Thread t = new Thread(r, "smartwire-query-timeout");
            t.setDaemon(true);
            t.setContextClassLoader(null);   // review L5: a static thread must not pin an application class loader
            return t;
        });
        TIMER.setRemoveOnCancelPolicy(true);
        java.util.concurrent.ThreadPoolExecutor c = new java.util.concurrent.ThreadPoolExecutor(
            0, Integer.MAX_VALUE, 30, java.util.concurrent.TimeUnit.SECONDS,
            new java.util.concurrent.SynchronousQueue<>(), r -> {
                Thread t = new Thread(r, "smartwire-query-cancel");
                t.setDaemon(true);
                t.setContextClassLoader(null);   // review L5
                return t;
            });
        CANCELLER = c;
    }

    SmartWireStatement(SmartWireConnection connection, WireConnection wire) {
        this.connection = connection;
        this.wire = wire;
        // A unit test builds statements with no connection (literal checks only).
        this.queryTimeout = connection == null ? 0 : connection.defaultQueryTimeout();
        if (connection != null) connection.track(this);   // #402: Connection.close closes it
    }

    /** The server text of a cancelled statement (measured on NPS 7.2 and 11.2). */
    static final String QUERY_CANCELLED = "Query was cancelled";
    /** #188 (F2 addendum): the server text when the cancel lands inside an NZPLSQL statement. */
    static final String BLOCK_ABORTED = "Current transaction block is aborted";
    /** #465: the server text when the cancel lands in a running scan (live, NPS 11.2: a cancelled cross join). */
    static final String ROLLED_BACK_BY_CLIENT = "Transaction rolled back by client";

    /**
     * #465: the server text of a statement that a cancel stopped. A caller
     * checks it only when the driver sent a cancel for the run. Before, NPS
     * 11.2's "Transaction rolled back by client" was not in the list, so a
     * timeout or cancel gave a plain SQLException with SQLSTATE null.
     */
    static boolean cancelText(String m) {
        return m.contains(QUERY_CANCELLED) || m.contains(BLOCK_ABORTED) || m.contains(ROLLED_BACK_BY_CLIENT);
    }

    /** #188: run r on the timer thread after ms milliseconds (the drain deadline). */
    static java.util.concurrent.ScheduledFuture<?> schedule(Runnable r, long ms) {
        return TIMER.schedule(r, ms, java.util.concurrent.TimeUnit.MILLISECONDS);
    }

    /** #188: run r on a cancel thread (a send or a close can block; the timer thread never does). */
    static void async(Runnable r) { CANCELLER.execute(r); }

    /** #188 review L4: the batch that runs now, its cancel flag and its one timeout deadline. */
    private volatile boolean batchActive, batchCancelled;
    private volatile long batchDeadlineNanos;

    /** Run one statement with the timeout and cancel guard of section 7. */
    /** #150: the results of the last run, read under the query lock. */
    private java.util.List<WireConnection.Step> runSteps;

    /** Rule F: a second thread on the same connection waits here until the
     *  first has read its whole answer and its results. */
    private WireConnection.Result run(String sql, String failPrefix) throws SQLException {
        requireText(sql);
        synchronized (connection.queryLock) { return run0(sql, failPrefix); }
    }

    private WireConnection.Result run0(String sql, String failPrefix) throws SQLException {
        runSteps = null;
        statusMessage = null;   // a failed run has no tag of its own
        final int timeout = queryTimeout;
        final java.util.concurrent.atomic.AtomicBoolean fired = new java.util.concurrent.atomic.AtomicBoolean();
        connection.requireCancelKey(timeout);   // 9.6.1: before the statement is sent
        // Review L4: in a batch, one deadline for the whole executeBatch.
        final long deadline = batchDeadlineNanos;
        final long timeoutMs = deadline != 0 ? Math.max(1, (deadline - System.nanoTime()) / 1_000_000L) : timeout * 1000L;
        final long run = connection.beginRun(this);
        java.util.concurrent.ScheduledFuture<?> timer = null;
        try {
            if (timeout > 0) {
                timer = TIMER.schedule(() -> CANCELLER.execute(() -> {
                    Runnable hook = timerHookForTests;
                    if (hook != null) hook.run();
                    try {
                        // 9.6.2: only this run; a late timer does nothing.
                        fired.set(true);   // before the send: the error can arrive at once
                        if (!connection.cancelRun(run)) fired.set(false);
                    } catch (SQLException | RuntimeException e) {
                        fired.set(false);   // 9.9.3: a later error is not a timeout
                        SmartWireConnection.LOG.warning("query timeout of " + timeout
                            + " s expired but the cancel failed, the statement runs on: " + e.getMessage()
                            + (e.getCause() != null ? " (cause: " + e.getCause() + ")" : ""));
                    }
                }), timeoutMs, java.util.concurrent.TimeUnit.MILLISECONDS);
            }
            // #161: a limit goes to the server as LIMIT n when the SQL allows it;
            // the wire layer stores at most n rows of any statement.
            if (wire != null) {
                wire.maxRows = maxRows;
                // #816: a row set streams in batches of the fetch size.
                wire.fetchSize = streams() ? effectiveFetchSize(fetchSize) : 0;
            }
            WireConnection.Result r;
            try {
                r = connection.statementQuery(MaxRows.apply(sql, maxRows));   // #140: BEGIN first in manual-commit mode
                Runnable hook = afterQueryForTests;
                if (hook != null) hook.run();
            } finally {
                notices = connection.statementNotices();   // #151: also the notices before an error
            }
            // Section 6 (statusmessage): read the tag before the next query of
            // the connection replaces it. A set that streams has no tag yet.
            String tag = connection.lastCommandTag();
            runSteps = connection.lastSteps();
            // #816: a streamed set is always the last result known now.
            streamed = null;
            if (runSteps != null && !runSteps.isEmpty()) {
                WireConnection.Result last = runSteps.get(runSteps.size() - 1).rows;
                if (last != null && last.more) streamed = last;
            }
            statusMessage = streamed == null ? tag : null;
            notices = withCapWarnings(notices, runSteps);
            // #150 (security review): the wire layer stores at most MAX_STEPS
            // results. The statements past it ran on the server (the server
            // did not fail, so the transaction state is not touched), but
            // their results are gone: never let that read as success.
            int dropped = connection.droppedSteps();
            if (dropped > 0)
                throw new SQLException("the SQL text gave more than " + WireConnection.MAX_STEPS
                    + " results; every statement ran on the server, but the driver dropped the results of the last "
                    + dropped + " statement(s). Send at most " + WireConnection.MAX_STEPS + " statements per execute.", "54000");
            return r;
        } catch (IOException e) {
            // #188 (F2): the cancel and the drain did not end the statement in
            // time, so the drain deadline closed the session.
            if (connection.drainAborted(run)) {
                // S2 (review of #278): the drain close can cut a COMMIT of the
                // text. Its answer is lost, so the outcome is unknown (08007).
                if (SmartWireConnection.commitTextOnly(sql))
                    throw new SQLNonTransientConnectionException(failPrefix + "commit outcome unknown: the statement"
                        + " did not end within " + SmartWireConnection.drainDeadlineMs / 1000.0 + " s after the cancel"
                        + " request, so the driver closed the connection; whether the COMMIT took effect is not known ("
                        + e.getMessage() + ")", "08007", e);
                throw new SQLNonTransientConnectionException(failPrefix + "the statement did not end within "
                    + SmartWireConnection.drainDeadlineMs / 1000.0 + " s after the cancel request, so the driver closed"
                    + " the connection (" + e.getMessage() + ")", "08006", e);
            }
            connection.awaitCancels();   // a cancel counts once its send ended (addendum 4)
            boolean cancelled = connection.wasCancelled(run);
            // #188: a cancel that hit BEGIN or COMMIT: the driver rolls back, so the transaction state is certain.
            String settled = cancelled ? connection.settleAfterCancel() : "";
            String m = String.valueOf(e.getMessage());
            // A timeout only when the timer fired AND the server reports the
            // cancel: while a failed cancel is still in progress, the flag is
            // set, and an unrelated error of the statement must stay itself
            // (9.9.3; found by a CI run under load). NPS gives one of two texts (F2 addendum).
            if (fired.get() && cancelled && cancelText(m))
                throw new SQLTimeoutException("the query timeout of " + timeout
                    + " s expired; the driver cancelled the statement (server: " + m + ")" + settled, "57014", e);
            if (cancelled && cancelText(m))
                throw new SQLException(failPrefix + "the statement was cancelled (server: " + m + ")" + settled, "57014", e);
            // #473: the driver cancelled and drained after an OutOfMemoryError; the session is in step.
            if (e instanceof SmartWireConnection.OutOfMemoryRecovered)
                throw new SQLException(failPrefix + e.getMessage(), "53200", e);
            // #956: char_varchar_encoding refused the bytes of a CHAR or VARCHAR
            // value. The driver read the answer to its 'Z', so the session is in
            // step. 22021: character not in repertoire. No ranBefore(): the server
            // completed every statement of the text, and the message says so.
            if (e instanceof WireConnection.CharDecodeFailure)
                throw new java.sql.SQLDataException(failPrefix + e.getMessage(), "22021", e);
            if (e instanceof SmartWireConnection.InternalWireError)
                throw new SQLNonTransientConnectionException(failPrefix + e.getMessage(), "08006", e);
            // #249: the connection failed during a COMMIT or END of the text.
            // The answer is lost, so the outcome is unknown, never "rolled back".
            if (connection.isClosed() && SmartWireConnection.commitTextOnly(sql))
                throw SmartWireConnection.commitOutcomeUnknown(e);
            // Rule F: the wire layer closed the session (its read position was unknown).
            if (connection.isClosed())
                throw new SQLNonTransientConnectionException(failPrefix + e.getMessage()
                    + "; the connection is closed", "08006", e);
            // S4 (review of #278): the server answered the text with an error
            // before a COMMIT of it ended (no COMMIT tag came). The server
            // committed nothing, so the outcome is known: 40000, as commit().
            if (SmartWireConnection.serverAnswered(e) && SmartWireConnection.commitTextOnly(sql)
                    && !"COMMIT".equals(connection.lastTxTag())) {
                String ran = ranBefore();
                connection.endRefusedCommit();
                throw new SQLException(failPrefix + "the transaction was not committed: the server answered with an"
                    + " error before the COMMIT ended (" + e.getMessage() + ")" + ran, "40000", e);
            }
            // #349: the server answered with an error text: give it a SQLSTATE,
            // so a caller (Spring, a tool) can classify it. A failure with no
            // server answer keeps the old form.
            // #871: a local-file error of an external-table load or unload. Its
            // SQLSTATE was null, and the suffix counted the tag of the failed
            // statement itself as a statement that ran before it.
            if (e instanceof WireConnection.ExtLocalFailure) {
                int before = ((WireConnection.ExtLocalFailure) e).stepsBefore;
                if (SmartWireConnection.serverAnswered(e))
                    throw SqlStates.exception(failPrefix + e.getMessage() + ranBefore(before), e.getMessage(), e);
                throw new SQLException(failPrefix + e.getMessage() + ranBefore(before), "HY000", e);
            }
            if (SmartWireConnection.serverAnswered(e))
                throw SqlStates.exception(failPrefix + e.getMessage() + ranBefore(), e.getMessage(), e);
            throw new SQLException(failPrefix + e.getMessage() + ranBefore(), e);
        } finally {
            if (timer != null) timer.cancel(false);
            if (wire != null) { wire.maxRows = 0; wire.fetchSize = 0; }   // metadata and BEGIN of later runs read whole answers
            connection.endRun(run);
            // #188 (F2 addendum 3): a cancel in flight must finish (EOF) before the caller sends more.
            connection.awaitCancels();
        }
    }

    /**
     * #150: after a failed query, the statements of the same SQL text that ran
     * before the failure. NPS keeps their effect in auto-commit mode (measured:
     * "INSERT ...; SELECT * FROM no_such_table" inserts the row), so the
     * caller must know. Empty when the first statement failed.
     */
    private String ranBefore() {
        return ranBefore(-1);
    }

    /** limit: the count of statements that were complete before the failing one, or -1 for all kept results. */
    private String ranBefore(int limit) {
        java.util.List<WireConnection.Step> done = connection.lastSteps();
        int n = done == null ? 0 : (limit >= 0 ? Math.min(limit, done.size()) : done.size());
        if (n == 0) return "";
        return " (statement " + (n + 1) + " of the SQL text failed; the " + n
            + " statement(s) before it ran" + (connection.inTransaction() ? ")" : " and are committed)");
    }

    /**
     * #150 review M2: maxRows counts the rows of the whole SQL text, so a
     * later row set can lose rows or come back empty. Say so in a warning,
     * so an empty set never reads as a set with no rows on the server.
     * The first set is the normal JDBC case and gets no warning.
     */
    private static java.util.List<String> withCapWarnings(java.util.List<String> notices,
                                                         java.util.List<WireConnection.Step> steps) {
        if (steps == null) return notices;
        java.util.List<String> out = null;
        for (int i = 1; i < steps.size(); i++) {
            WireConnection.Result r = steps.get(i).rows;
            if (r == null || r.droppedRows == 0) continue;
            if (out == null) out = new java.util.ArrayList<>(notices);
            out.add("maxRows " + r.cap + " counts the rows of all result sets of the SQL text: result set " + (i + 1)
                + " kept " + r.rows.size() + " row(s) and dropped " + r.droppedRows + " row(s)");
        }
        return out == null ? notices : out;
    }

    /**
     * #149: an empty or blank SQL text is refused before anything is sent.
     * NPS answers it with EmptyQueryResponse, which has no result and no
     * row count; a caller that sends it has a defect (for example a script
     * splitter that gives an empty last statement), so it gets a clear error.
     */
    static void requireText(String sql) throws SQLException {
        if (sql == null || sql.trim().isEmpty())
            throw new SQLException("the SQL text is " + (sql == null ? "null" : "empty or only blanks")
                + "; nothing was sent to the server", "42601");
    }

    /**
     * #160: a client-side defect (not on the wire: {@link #run} handles that)
     * reaches the caller as a SQLException with the real cause, never as an
     * unchecked exception.
     */
    static SQLException internal(Throwable e) {
        SmartWireConnection.LOG.log(java.util.logging.Level.WARNING, "netezza-jdbc internal error", e);
        return new SQLException("netezza-jdbc internal error: " + e, "XX000", e);
    }

    @Override
    public ResultSet executeQuery(String sql) throws SQLException { return executeQueryText(escaped(sql)); }

    /**
     * #402: PreparedStatement forbids executeQuery(String) and calls this form with
     * its own rendered SQL, so the public String methods can throw there.
     */
    ResultSet executeQueryText(String sql) throws SQLException {
        try { return executeQueryImpl(sql); }
        catch (RuntimeException | LinkageError | OutOfMemoryError e) { throw internal(e); }
    }

    /** #506: the SQL text of the last execute, for the source table of its result. */
    String resultSql;

    private ResultSet executeQueryImpl(String sql) throws SQLException {
        checkOpen();
        clearResults();
        resultSql = sql;
        WireConnection.Result r = run(sql, "Query failed: ");
        java.util.List<WireConnection.Step> steps = runSteps;
        runSteps = null;   // review M4: the results move to moreResults; keep no second reference
        if (steps != null) {
            // #150: the first row set; the results after it stay for getMoreResults().
            while (!steps.isEmpty() && steps.get(0).rows == null) steps.remove(0);
            if (steps.isEmpty()) throw new SQLException("Query returned no result set: " + sql, "02000");   // review L7: no data
            r = steps.remove(0).rows;
            moreResults.addAll(steps);
        }
        if (r == null) throw new SQLException("Query returned no result set: " + sql, "02000");   // review L7: no data
        currentResultSet = new SmartWireResultSet(this, r);
        updateCount = -1;
        return currentResultSet;
    }

    @Override
    public boolean execute(String sql) throws SQLException { return executeText(escaped(sql)); }

    boolean executeText(String sql) throws SQLException {
        try { return executeImpl(sql); }
        catch (RuntimeException | LinkageError | OutOfMemoryError e) { throw internal(e); }
    }

    private boolean executeImpl(String sql) throws SQLException {
        checkOpen();
        clearResults();
        resultSql = sql;
        {
            WireConnection.Result r = run(sql, "Statement failed: ");
            java.util.List<WireConnection.Step> steps = runSteps;
            runSteps = null;   // review M4: the results move to moreResults; keep no second reference
            if (steps != null && !steps.isEmpty()) {
                // #150: the first result now, the others through getMoreResults().
                if (steps.size() > 1) textCount = textCount(steps);
                WireConnection.Step first = steps.remove(0);
                moreResults.addAll(steps);
                return show(first);
            }
            if (steps != null) {
                // No statement at all (comment-only SQL): no row set, count 0.
                currentResultSet = null;
                updateCount = 0;
                return false;
            }
            if (r != null) {
                // Row-returning statement: expose it via getResultSet().
                currentResultSet = new SmartWireResultSet(this, r);
                updateCount = -1;
                return true;
            }
            // DDL / DML with no result set: the affected-row count comes from
            // the command tag ("INSERT 0 5" / "UPDATE 3"); tags without a
            // count (CREATE, DROP, SET ...) report 0 (not -1 = "no more results").
            currentResultSet = null;
            updateCount = Math.max(connection.lastUpdateCount(), 0);
            return false;
        }
    }

    @Override
    public int executeUpdate(String sql) throws SQLException { return executeUpdateText(escaped(sql)); }

    int executeUpdateText(String sql) throws SQLException { return clamp(executeLargeUpdateText(sql)); }

    /** #598: JDBC int count forms give Integer.MAX_VALUE for a larger count; the Large forms give the count. */
    static int clamp(long n) { return n > Integer.MAX_VALUE ? Integer.MAX_VALUE : (int) n; }

    long executeLargeUpdateText(String sql) throws SQLException {
        executeText(sql);
        // Review L7: JDBC executeUpdate takes no statement that returns rows.
        // The text ran on the server; say so, never return 0 for rows.
        if (!rowsAllowedInUpdate() && (currentResultSet != null || moreRowSets())) {
            clearResults();
            throw new SQLException("executeUpdate: a statement of the SQL text returned a result set (the text ran);"
                + " use execute() or executeQuery() for statements that return rows", "07000");
        }
        // #635 (owner rule, the same in every driver): executeUpdate of a text
        // with several statements returns the total count, not the first one.
        if (textCount >= 0) return textCount;
        return updateCount < 0 ? 0 : updateCount;
    }

    /**
     * #635: the sum of the INSERT, UPDATE, DELETE and MERGE counts of the text.
     * A text with no such statement gives the count of its last statement.
     */
    static long textCount(java.util.List<WireConnection.Step> steps) {
        long total = 0;
        boolean dml = false;
        for (WireConnection.Step s : steps) {
            String t = s.tag == null ? "" : s.tag.toUpperCase(java.util.Locale.ROOT);
            if (s.rows == null && (t.startsWith("INSERT ") || t.startsWith("UPDATE ")
                    || t.startsWith("DELETE ") || t.startsWith("MERGE "))) {
                total += Math.max(s.updateCount, 0);
                dml = true;
            }
        }
        if (dml) return total;
        WireConnection.Step last = steps.get(steps.size() - 1);
        return Math.max(last.updateCount, 0);
    }

    /** A procedure call returns a row and still allows executeUpdate (CallableStatement). */
    boolean rowsAllowedInUpdate() { return false; }

    private boolean moreRowSets() {
        for (WireConnection.Step s : moreResults) if (s.rows != null) return true;
        return false;
    }

    /** #150: make one result the current one; true for a row set. */
    private boolean show(WireConnection.Step step) {
        if (step.rows != null) {
            currentResultSet = new SmartWireResultSet(this, step.rows);
            updateCount = -1;
            return true;
        }
        currentResultSet = null;
        updateCount = step.updateCount;
        return false;
    }

    /** #150: a new execute closes every result of the last one (JDBC). */
    private void clearResults() {
        notices = java.util.Collections.emptyList();   // #151: JDBC clears the chain at each execute
        internalClose = true;   // #349: the close of the old results does not complete the statement
        try {
            if (currentResultSet != null) currentResultSet.close();
            for (SmartWireResultSet r : keptResultSets) r.close();
        } finally { internalClose = false; }
        keptResultSets.clear();
        moreResults.clear();
        // #816: a streamed set that no ResultSet showed yet: read its rest and drop it.
        WireConnection.Result s = streamed;
        streamed = null;
        if (s != null && s.more) {
            SQLException e = connection.streamMore(this, s, WireConnection.RESUME_DISCARD, 0, 0, true);
            if (e != null) SmartWireConnection.LOG.warning("the rest of an unread result set ended with an error: " + e.getMessage());
        }
        currentResultSet = null;
        updateCount = -1;
        textCount = -1;
    }

    @Override public ResultSet getResultSet() { return currentResultSet; }
    @Override public int getUpdateCount() { return clamp(updateCount); }
    @Override public boolean getMoreResults() throws SQLException { return getMoreResults(CLOSE_CURRENT_RESULT); }

    /** #150: move to the next result of the SQL text. */
    @Override public boolean getMoreResults(int current) throws SQLException {
        checkOpen();
        if (current != CLOSE_CURRENT_RESULT && current != KEEP_CURRENT_RESULT && current != CLOSE_ALL_RESULTS)
            throw new SQLException("getMoreResults: unknown value " + current, "HY024");
        internalClose = true;   // #349: a move to the next result does not complete the statement
        try {
            if (currentResultSet != null) {
                if (current == KEEP_CURRENT_RESULT) keptResultSets.add(currentResultSet);
                else currentResultSet.close();
            }
            if (current == CLOSE_ALL_RESULTS) {
                for (SmartWireResultSet r : keptResultSets) r.close();
                keptResultSets.clear();
            }
        } finally { internalClose = false; }
        if (moreResults.isEmpty() && streamed != null) {
            // #816: the results after a streamed set arrive when the set ends.
            // A kept set stays readable (its rest goes to memory); a closed one
            // was read to its end by its close.
            WireConnection.Result s = streamed;
            streamed = null;
            if (s.more) connection.streamMore(this, s, WireConnection.RESUME_BUFFER, 0, 0, true);
            if (s.tail != null) moreResults.addAll(s.tail);
            if (s.failure != null && !keptOpen(s)) throw connection.streamError(s.failure, false);
        }
        WireConnection.Step next = moreResults.poll();
        if (next == null) { currentResultSet = null; updateCount = -1; return false; }
        return show(next);
    }

    @Override public void close() {
        closed = true;
        clearResults();
        if (connection != null) connection.forget(this);
    }
    @Override public boolean isClosed() { return closed; }
    /** #1031: the logical handle of a pooled connection that made this statement, or null. */
    volatile Connection handle;
    /** #1031: the statement object of that handle (ResultSet.getStatement gives it), or null. */
    volatile Statement facade;
    /** The pooled handle when there is one (#1031), so that rs.getStatement().getConnection().close() closes only the handle. */
    @Override public Connection getConnection() { Connection h = handle; return h != null ? h : connection; }
    SmartWireConnection connectionForMeta() { return connection; }

    // Reasonable no-op/default behaviour for the common tuning knobs.
    /** #161: 0 = no limit. */
    private int maxRows;
    @Override public int getMaxRows() throws SQLException { checkOpen(); return maxRows; }
    @Override public void setMaxRows(int max) throws SQLException {
        checkOpen();
        if (max < 0) throw new SQLException("max rows must be 0 (no limit) or more, got " + max, "HY024");
        maxRows = max;
    }
    @Override public int getMaxFieldSize() { return 0; }
    @Override public void setMaxFieldSize(int max) { }
    @Override public int getQueryTimeout() { return queryTimeout; }
    @Override public void setQueryTimeout(int seconds) throws SQLException {
        if (seconds < 0) throw new SQLException("query timeout must be 0 (no limit) or more seconds (got " + seconds + ")");
        queryTimeout = seconds;
    }
    /**
     * #400: JDBC escapes are translated by default (JDBC 4.2, 13.4). A caller
     * that sends a literal '{' to the server can switch it off.
     */
    private boolean escapeProcessing = true;
    @Override public void setEscapeProcessing(boolean enable) throws SQLException { checkOpen(); escapeProcessing = enable; }

    /** #400: the text with its escapes translated, unless the caller switched escape processing off. */
    private String escaped(String sql) throws SQLException { return escapeProcessing ? Escapes.translate(sql) : sql; }
    @Override public int getFetchDirection() { return ResultSet.FETCH_FORWARD; }
    @Override public void setFetchDirection(int direction) { }
    private int fetchSize;
    int fetchSizeHint() { return fetchSize; }

    /**
     * #816: the rows per batch when the caller set no fetch size. A result
     * streams in batches of this size, so 1,000,000 rows need the memory of
     * one batch. 1000 narrow rows cost well under 1 MB.
     */
    static final int DEFAULT_FETCH_SIZE = 1000;
    static int effectiveFetchSize(int hint) { return hint > 0 ? hint : DEFAULT_FETCH_SIZE; }

    /** #816: false where the driver needs the whole set (the return row of a CallableStatement). */
    boolean streams() { return true; }

    /** #816: the streamed set of the last execute that may still have rows on the socket, or null. */
    private WireConnection.Result streamed;

    private boolean keptOpen(WireConnection.Result r) {
        for (SmartWireResultSet k : keptResultSets) if (!k.isClosed() && k.resultIs(r)) return true;
        return false;
    }

    /** #816: the next batch of the streamed set r of a ResultSet of this statement. */
    SQLException fetchMore(WireConnection.Result r, int fetch, int keepFrom) {
        // #816 (rule from the .NET review): the query timeout counts only the
        // time the driver waits for the server: the execute, plus each batch
        // read. The time of the application between next() calls never counts,
        // so a slow reader of a finished query reads every row.
        // Review of PR #824: the timeout applies to EACH batch read on its own
        // (one read may wait up to setQueryTimeout seconds), not as one total
        // budget: a total ran out over many fast batches and cancelled sound
        // reads. Inside executeBatch, the batch deadline stays the limit.
        long budget = 0;
        long deadline = batchDeadlineNanos;
        if (deadline != 0) budget = Math.max(1, (deadline - System.nanoTime()) / 1_000_000L);
        else if (queryTimeout > 0) budget = queryTimeout * 1000L;
        return connection.streamMore(this, r, WireConnection.RESUME_NEXT, effectiveFetchSize(fetch), keepFrom, true, budget);
    }

    /** #816: a ResultSet closed before its end: read the rest of its set and drop it (never close the socket). */
    SQLException discardStream(WireConnection.Result r) {
        // #828 (owner rule): an early close never sends a cancel. It reads the
        // rest of the answer and drops it. Only Statement.cancel() and the
        // query timeout send a cancel.
        return connection.streamMore(this, r, WireConnection.RESUME_DISCARD, 0, 0, true);
    }

    SQLException streamError(IOException e) { return connection.streamError(e, false); }
    @Override public int getFetchSize() throws SQLException { checkOpen(); return fetchSize; }
    @Override public void setFetchSize(int rows) throws SQLException {
        checkOpen();
        if (rows < 0) throw new SQLException("fetch size must be 0 or more, got " + rows, "HY024");
        fetchSize = rows;   // #816: the batch size of a streamed result; 0 = DEFAULT_FETCH_SIZE
    }
    @Override public int getResultSetConcurrency() { return ResultSet.CONCUR_READ_ONLY; }
    @Override public int getResultSetType() { return ResultSet.TYPE_FORWARD_ONLY; }
    @Override public int getResultSetHoldability() { return ResultSet.HOLD_CURSORS_OVER_COMMIT; }   // #691
    @Override public void setPoolable(boolean poolable) { }
    @Override public boolean isPoolable() { return false; }
    /** #349: JDBC: close the statement when all its result sets are closed. Before, the call did nothing. */
    private boolean closeOnCompletion;
    /** True while the driver itself closes result sets (a new execute, getMoreResults). */
    private boolean internalClose;
    @Override public void closeOnCompletion() throws SQLException { checkOpen(); closeOnCompletion = true; }
    @Override public boolean isCloseOnCompletion() throws SQLException { checkOpen(); return closeOnCompletion; }

    /** #349: a caller closed rs; with closeOnCompletion, close the statement when no result set is open. */
    void resultSetClosed(SmartWireResultSet rs) {
        if (!closeOnCompletion || internalClose || closed) return;
        if (currentResultSet != null && !currentResultSet.isClosed()) return;
        for (SmartWireResultSet k : keptResultSets) if (!k.isClosed()) return;
        close();
    }
    @Override public SQLWarning getWarnings() throws SQLException { checkOpen(); return SmartWireConnection.warnings(notices); }
    @Override public void clearWarnings() throws SQLException { checkOpen(); notices = java.util.Collections.emptyList(); }
    @Override public void setCursorName(String name) { }
    /** #102: a real cancel. It does nothing when no statement of this
     *  Statement runs, so it never reaches another session or statement. */
    @Override public void cancel() throws SQLException {
        if (closed) throw new SQLException("Statement is closed", "HY010");   // #861: same state as CallableStatement
        if (batchActive) batchCancelled = true;   // review L4: also between two batch statements
        if (connection.cancelRunning(this)) return;
        // #816: no read runs now, but a streamed set of this statement can
        // still have rows on the socket (the caller is between two next() calls).
        WireConnection.Result s = streamed;
        if (s == null && currentResultSet != null) s = currentResultSet.streamResult();
        if (s != null && s.more) connection.cancelStream(this, s);
    }

    @Override public <T> T unwrap(Class<T> iface) throws SQLException {
        if (iface.isInstance(this)) return iface.cast(this);
        throw new SQLException("Not a wrapper for " + iface);
    }
    @Override public boolean isWrapperFor(Class<?> iface) { return iface.isInstance(this); }

    void checkOpen() throws SQLException {
        if (connection.isClosed()) throw new SQLException("Connection is closed", "08003");   // (#29)
        if (closed) throw new SQLException("Statement is closed", "HY010");   // #861: same state as CallableStatement
    }
    static SQLFeatureNotSupportedException unsupported(String what) {
        return new SQLFeatureNotSupportedException("netezza-jdbc: " + what + " not supported yet");
    }

    // ---- batches (#138) ------------------------------------------------------
    // The owner approved a client-side loop: each statement runs in order
    // through execute(), so the #140 transaction state, the timeout and the
    // warnings act as for one statement. In auto-commit mode each statement
    // commits on its own; for all-or-nothing, call setAutoCommit(false).
    // The external-table fast path of the issue is not in this change.

    /** The SQL texts of the batch, in order. */
    private final java.util.List<String> batch = new java.util.ArrayList<>();

    @Override public void addBatch(String sql) throws SQLException {
        checkOpen();
        requireText(sql);
        batch.add(escaped(sql));
    }

    /** #138: a PreparedStatement adds its rendered text here. */
    final void addRenderedBatch(String sql) { batch.add(sql); }

    @Override public void clearBatch() throws SQLException { checkOpen(); batch.clear(); }

    /** #184: the fast path sent the batch as one load; the loop texts go. */
    final void discardRenderedBatch() { batch.clear(); }

    /**
     * #184: run the load statement of the batch fast path, with its rows
     * registered on the wire for the length of the run, through the same
     * run() as every statement: the #140 BEGIN in manual-commit mode, the
     * timeout and the #188 cancel and drain apply. Returns the row count of
     * the command tag, or -1 when the answer is not one INSERT tag.
     */
    final int runLoad(String sql, WireConnection.MemLoad rows) throws SQLException {
        checkOpen();
        clearResults();
        java.util.List<WireConnection.Step> steps;
        synchronized (connection.queryLock) {
            wire.setMemLoad(rows);
            try { run(sql, "Batch load failed: "); }
            finally { wire.setMemLoad(null); }
            steps = runSteps;
            runSteps = null;
        }
        if (steps == null || steps.size() != 1 || steps.get(0).rows != null) return -1;
        String tag = steps.get(0).tag;
        return tag != null && tag.startsWith("INSERT ") ? clamp(steps.get(0).updateCount) : -1;
    }

    @Override public int[] executeBatch() throws SQLException {
        try { return executeBatchImpl(); }
        catch (RuntimeException | LinkageError | OutOfMemoryError e) { throw internal(e); }
        finally { statusMessage = null; }   // a batch has one tag per statement, not one status
    }

    /** Section 6: the last command tag of the last execute (see SmartWireStatus). */
    private volatile String statusMessage;

    @Override public String getStatusMessage() throws SQLException { checkOpen(); return statusMessage; }

    /** A batch path of a subclass ends with no status (see SmartWireStatus). */
    void clearStatusMessage() { statusMessage = null; }

    private int[] executeBatchImpl() throws SQLException {
        checkOpen();
        java.util.List<String> todo = new java.util.ArrayList<>(batch);
        batch.clear();   // JDBC: the batch is empty after executeBatch, also after a failure
        int[] counts = new int[todo.size()];
        // Review M3: each execute clears the chain, so keep the notices of
        // every batch statement here and show them all at the end.
        java.util.ArrayDeque<String> kept = new java.util.ArrayDeque<>();
        long[] keptChars = {0};
        batchCancelled = false;
        batchDeadlineNanos = queryTimeout > 0 ? System.nanoTime() + queryTimeout * 1_000_000_000L : 0;
        batchActive = true;
        try {
        for (int i = 0; i < todo.size(); i++) {
            // Review L4: cancel() between two statements stops the batch, and
            // the query timeout counts for the whole batch.
            if (batchCancelled)
                throw new BatchUpdateException("the batch was cancelled before statement " + (i + 1) + " of " + todo.size()
                    + ranNote(i), "57014", 0, java.util.Arrays.copyOf(counts, i));
            if (batchDeadlineNanos != 0 && System.nanoTime() >= batchDeadlineNanos)
                throw new BatchUpdateException("the query timeout of " + queryTimeout + " s of the batch expired before statement "
                    + (i + 1) + " of " + todo.size() + ranNote(i), "57014", 0, java.util.Arrays.copyOf(counts, i),
                    new SQLTimeoutException("query timeout of " + queryTimeout + " s expired", "57014"));
            boolean rows;
            try {
                rows = executeImpl(todo.get(i));
            } catch (SQLException e) {
                notices = keep(kept, keptChars, notices);
                throw new BatchUpdateException("batch statement " + (i + 1) + " of " + todo.size() + " failed: "
                    + e.getMessage() + ranNote(i), e.getSQLState(), e.getErrorCode(),
                    java.util.Arrays.copyOf(counts, i), e);
            }
            if (rows) {
                // #989: a CallableStatement batch: the one-row return value of a
                // procedure is not a result set of the batch.
                int c = batchCountOfRows();
                if (c != REFUSE_ROWS) {
                    counts[i] = c;
                    keep(kept, keptChars, notices);
                    continue;
                }
                // Review L7: the statement ran. In manual-commit mode it ran in the
                // transaction, which stays open and not failed; the caller decides
                // to commit or roll back.
                java.util.List<String> all = keep(kept, keptChars, notices);
                clearResults();
                notices = all;
                throw new BatchUpdateException("batch statement " + (i + 1) + " of " + todo.size()
                    + " returned a result set; a batch takes only statements that return an update count"
                    + " (the statement ran)" + ranNote(i), "0A000", 0, java.util.Arrays.copyOf(counts, i));
            }
            counts[i] = clamp(Math.max(updateCount, 0));
            keep(kept, keptChars, notices);
        }
        } finally {
            batchActive = false;
            batchDeadlineNanos = 0;
        }
        java.util.List<String> all = new java.util.ArrayList<>(kept);
        clearResults();
        notices = all;
        return counts;
    }

    /** #989: batchCountOfRows() refuses a batch element that returned rows. */
    static final int REFUSE_ROWS = Integer.MIN_VALUE;

    /**
     * #989: the update count of a batch element that returned rows, or
     * REFUSE_ROWS. JDBC refuses a batch element with a result set, so a
     * Statement and a PreparedStatement always refuse it.
     */
    int batchCountOfRows() throws SQLException { return REFUSE_ROWS; }

    /** Add notices to the batch chain with the cap of one chain (count and size); returns the chain. */
    private static java.util.List<String> keep(java.util.ArrayDeque<String> kept, long[] chars, java.util.List<String> add) {
        for (String n : add) {
            kept.addLast(n);
            chars[0] += n.length();
            while (kept.size() > 1 && (kept.size() > SmartWireConnection.MAX_WARNINGS
                    || chars[0] > WireConnection.MAX_NOTICE_BYTES))
                chars[0] -= kept.removeFirst().length();
        }
        return new java.util.ArrayList<>(kept);
    }

    /** What happened to the statements before a failed batch statement. */
    private String ranNote(int done) throws SQLException {
        if (done == 0) return "";
        return connection.getAutoCommit() ? "; the " + done + " statement(s) before it ran and are committed"
            : "; the " + done + " statement(s) before it ran in the transaction";
    }
    @Override public ResultSet getGeneratedKeys() throws SQLException { throw unsupported("getGeneratedKeys"); }
    // #401: the driver reports JDBC 4.2, so the Large methods must work. The
    // interface defaults throw UnsupportedOperationException, a RuntimeException
    // that code which catches SQLException (Spring, pools) never catches. The
    // counts of NPS fit in int here, so the Large forms widen the int forms.
    @Override public long executeLargeUpdate(String sql) throws SQLException { return executeLargeUpdateText(escaped(sql)); }
    @Override public long[] executeLargeBatch() throws SQLException {
        int[] n = executeBatch();
        long[] out = new long[n.length];
        for (int i = 0; i < n.length; i++) out[i] = n[i];
        return out;
    }
    @Override public long getLargeUpdateCount() throws SQLException { return updateCount; }
    @Override public long getLargeMaxRows() throws SQLException { return getMaxRows(); }
    @Override public void setLargeMaxRows(long max) throws SQLException {
        if (max > Integer.MAX_VALUE)
            throw new SQLException("max rows must be at most " + Integer.MAX_VALUE + ", got " + max, "HY024");
        setMaxRows((int) max);   // a negative value fails there, with the same message as setMaxRows
    }
    /**
     * #349: NO_GENERATED_KEYS asks for nothing, so the call runs as the call
     * without the flag (before, it threw). A request for keys is refused:
     * NPS has no generated keys. Any other value is an error.
     */
    static void checkKeys(int autoGeneratedKeys) throws SQLException {
        if (autoGeneratedKeys == NO_GENERATED_KEYS) return;
        if (autoGeneratedKeys == RETURN_GENERATED_KEYS)
            throw new SQLFeatureNotSupportedException("netezza-jdbc: generated keys not supported (NPS has none)", "0A000");
        throw new SQLException("autoGeneratedKeys must be NO_GENERATED_KEYS or RETURN_GENERATED_KEYS, got " + autoGeneratedKeys, "HY024");
    }
    @Override public long executeLargeUpdate(String sql, int autoGeneratedKeys) throws SQLException { checkKeys(autoGeneratedKeys); return executeLargeUpdate(sql); }
    @Override public long executeLargeUpdate(String sql, int[] columnIndexes) throws SQLException { throw unsupported("executeLargeUpdate(columnIndexes)"); }
    @Override public long executeLargeUpdate(String sql, String[] columnNames) throws SQLException { throw unsupported("executeLargeUpdate(columnNames)"); }
    @Override public int executeUpdate(String sql, int autoGeneratedKeys) throws SQLException { checkKeys(autoGeneratedKeys); return executeUpdate(sql); }
    @Override public int executeUpdate(String sql, int[] columnIndexes) throws SQLException { throw unsupported("executeUpdate(columnIndexes)"); }
    @Override public int executeUpdate(String sql, String[] columnNames) throws SQLException { throw unsupported("executeUpdate(columnNames)"); }
    @Override public boolean execute(String sql, int autoGeneratedKeys) throws SQLException { checkKeys(autoGeneratedKeys); return execute(sql); }
    @Override public boolean execute(String sql, int[] columnIndexes) throws SQLException { throw unsupported("execute(columnIndexes)"); }
    @Override public boolean execute(String sql, String[] columnNames) throws SQLException { throw unsupported("execute(columnNames)"); }
}
