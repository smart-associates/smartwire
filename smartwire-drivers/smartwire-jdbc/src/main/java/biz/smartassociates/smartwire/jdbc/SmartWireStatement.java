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
 * later increment; batch execution and multiple result sets are out of scope.
 */
class SmartWireStatement implements Statement {

    private final SmartWireConnection connection;
    private final WireConnection wire;
    private SmartWireResultSet currentResultSet;
    private int updateCount = -1;
    private boolean closed;

    SmartWireStatement(SmartWireConnection connection, WireConnection wire) {
        this.connection = connection;
        this.wire = wire;
    }

    @Override
    public ResultSet executeQuery(String sql) throws SQLException {
        checkOpen();
        try {
            WireConnection.Result r = wire.query(sql);
            if (r == null) throw new SQLException("Query returned no result set: " + sql);
            currentResultSet = new SmartWireResultSet(this, r);
            updateCount = -1;
            return currentResultSet;
        } catch (IOException e) {
            throw new SQLException("Query failed: " + e.getMessage(), e);
        }
    }

    @Override
    public boolean execute(String sql) throws SQLException {
        checkOpen();
        try {
            WireConnection.Result r = wire.query(sql);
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
            updateCount = Math.max(wire.lastUpdateCount, 0);
            return false;
        } catch (IOException e) {
            throw new SQLException("Statement failed: " + e.getMessage(), e);
        }
    }

    @Override
    public int executeUpdate(String sql) throws SQLException {
        execute(sql);
        return updateCount < 0 ? 0 : updateCount;
    }

    @Override public ResultSet getResultSet() { return currentResultSet; }
    @Override public int getUpdateCount() { return updateCount; }
    @Override public boolean getMoreResults() { currentResultSet = null; updateCount = -1; return false; }
    @Override public boolean getMoreResults(int current) { return getMoreResults(); }

    @Override public void close() { closed = true; if (currentResultSet != null) currentResultSet.close(); }
    @Override public boolean isClosed() { return closed; }
    @Override public Connection getConnection() { return connection; }

    // Reasonable no-op/default behaviour for the common tuning knobs.
    @Override public int getMaxRows() { return 0; }
    @Override public void setMaxRows(int max) { }
    @Override public int getMaxFieldSize() { return 0; }
    @Override public void setMaxFieldSize(int max) { }
    @Override public int getQueryTimeout() { return 0; }
    @Override public void setQueryTimeout(int seconds) { }
    @Override public void setEscapeProcessing(boolean enable) { }
    @Override public int getFetchDirection() { return ResultSet.FETCH_FORWARD; }
    @Override public void setFetchDirection(int direction) { }
    @Override public int getFetchSize() { return 0; }
    @Override public void setFetchSize(int rows) { }
    @Override public int getResultSetConcurrency() { return ResultSet.CONCUR_READ_ONLY; }
    @Override public int getResultSetType() { return ResultSet.TYPE_FORWARD_ONLY; }
    @Override public int getResultSetHoldability() { return ResultSet.CLOSE_CURSORS_AT_COMMIT; }
    @Override public void setPoolable(boolean poolable) { }
    @Override public boolean isPoolable() { return false; }
    @Override public void closeOnCompletion() { }
    @Override public boolean isCloseOnCompletion() { return false; }
    @Override public SQLWarning getWarnings() { return null; }
    @Override public void clearWarnings() { }
    @Override public void setCursorName(String name) { }
    @Override public void cancel() { }

    @Override public <T> T unwrap(Class<T> iface) throws SQLException {
        if (iface.isInstance(this)) return iface.cast(this);
        throw new SQLException("Not a wrapper for " + iface);
    }
    @Override public boolean isWrapperFor(Class<?> iface) { return iface.isInstance(this); }

    void checkOpen() throws SQLException {
        if (closed) throw new SQLException("Statement is closed");
        if (connection.isClosed()) throw new SQLException("Connection is closed");   // (#29)
    }
    static SQLFeatureNotSupportedException unsupported(String what) {
        return new SQLFeatureNotSupportedException("netezza-jdbc: " + what + " not supported yet");
    }

    // ---- batch / generated keys: not supported in this increment ----------
    @Override public void addBatch(String sql) throws SQLException { throw unsupported("addBatch"); }
    @Override public void clearBatch() throws SQLException { throw unsupported("clearBatch"); }
    @Override public int[] executeBatch() throws SQLException { throw unsupported("executeBatch"); }
    @Override public ResultSet getGeneratedKeys() throws SQLException { throw unsupported("getGeneratedKeys"); }
    @Override public int executeUpdate(String sql, int autoGeneratedKeys) throws SQLException { throw unsupported("executeUpdate(autoGeneratedKeys)"); }
    @Override public int executeUpdate(String sql, int[] columnIndexes) throws SQLException { throw unsupported("executeUpdate(columnIndexes)"); }
    @Override public int executeUpdate(String sql, String[] columnNames) throws SQLException { throw unsupported("executeUpdate(columnNames)"); }
    @Override public boolean execute(String sql, int autoGeneratedKeys) throws SQLException { throw unsupported("execute(autoGeneratedKeys)"); }
    @Override public boolean execute(String sql, int[] columnIndexes) throws SQLException { throw unsupported("execute(columnIndexes)"); }
    @Override public boolean execute(String sql, String[] columnNames) throws SQLException { throw unsupported("execute(columnNames)"); }
}
