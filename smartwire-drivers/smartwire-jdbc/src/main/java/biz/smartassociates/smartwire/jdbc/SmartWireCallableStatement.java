package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.math.BigDecimal;
import java.sql.*;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * A {@link CallableStatement} for NZPLSQL stored procedures (#137).
 *
 * <p>NPS runs a procedure with {@code CALL name(args)}. The server returns
 * one row with one column, named after the procedure, that holds the
 * procedure's RETURN value (live on NPS 7.2 and 11.2). NPS procedures have
 * no OUT or INOUT arguments. So this class:
 *
 * <ul>
 *   <li>rewrites the JDBC escapes {@code {call p(?, ?)}} and
 *       {@code {? = call p(?, ?)}} to {@code CALL p(?, ?)}. SQL that is not
 *       in this form (for example {@code EXEC p(?)}) is sent unchanged;</li>
 *   <li>binds IN parameters through the {@link SmartWirePreparedStatement}
 *       literal rules. In the {@code ? =} form, parameter 1 is the return
 *       value and the first argument is parameter 2;</li>
 *   <li>accepts {@code registerOutParameter} only for parameter 1 of the
 *       {@code ? =} form. Any other index throws
 *       {@link SQLFeatureNotSupportedException}, because NPS has no OUT
 *       arguments and a silent null would read as a real value;</li>
 *   <li>reads the return value with the index getters on parameter 1 after
 *       an execute. The procedure's result set stays available through
 *       {@link #getResultSet()} with its own cursor.</li>
 * </ul>
 */
final class SmartWireCallableStatement extends UnsupportedCallableStatement {

    /** {@code [?=] call name...} inside or outside {@code { }}; group 1 is the "? =" part. */
    private static final Pattern CALL = Pattern.compile(
        "^\\s*(\\?\\s*=\\s*)?call\\s+(\\S.*?)\\s*$", Pattern.CASE_INSENSITIVE | Pattern.DOTALL);

    /** The SQL that is sent, and whether the caller asked for the return value. */
    static final class Rewrite {
        final String sql;
        final boolean hasReturn;
        Rewrite(String sql, boolean hasReturn) { this.sql = sql; this.hasReturn = hasReturn; }
    }

    /**
     * Rewrite a JDBC call escape to NPS {@code CALL}. Only the outer form is
     * changed; the procedure name and the argument text go to the server
     * as written, and the placeholder lexer of the prepared statement still
     * decides what a '?' is.
     */
    static Rewrite rewrite(String sql) throws SQLException {
        if (sql == null) throw new SQLException("SQL is null", "42601");
        String body = sql.trim();
        boolean braced = body.startsWith("{");
        if (braced) {
            if (!body.endsWith("}")) throw new SQLException("unterminated JDBC escape: " + sql, "42601");
            body = body.substring(1, body.length() - 1);
        }
        Matcher m = CALL.matcher(body);
        if (!m.matches()) {
            if (braced) throw new SQLException("not a JDBC call escape ({call p(...)} or {? = call p(...)}): " + sql, "42601");
            return new Rewrite(sql, false);
        }
        return new Rewrite("CALL " + m.group(2), m.group(1) != null);
    }

    private final boolean hasReturn;
    /** A second cursor on the last call's result row, or null before an execute. */
    private SmartWireResultSet returnRow;

    SmartWireCallableStatement(SmartWireConnection c, WireConnection wire, String sql) throws SQLException {
        this(c, wire, rewrite(sql));
    }

    private SmartWireCallableStatement(SmartWireConnection c, WireConnection wire, Rewrite r) throws SQLException {
        super(c, wire, r.sql);
        this.hasReturn = r.hasReturn;
    }

    // ---- parameters --------------------------------------------------------

    /** Shift past the return value: in {@code {? = call p(?)}} the first argument is parameter 2. */
    @Override
    void set(int idx, Object v) throws SQLException {
        if (hasReturn) {
            if (idx == 1) throw new SQLException("parameter 1 is the return value of {? = call ...}; it cannot be set", "07009");
            // Report the caller's index, not the shifted one.
            if (idx < 1 || idx > placeholderCount() + 1)
                throw new SQLException("Parameter index out of range: " + idx + " (have " + (placeholderCount() + 1)
                    + ", parameter 1 is the return value)", "07009");
            idx--;
        }
        super.set(idx, v);
    }

    @Override int callerIndex(int k) { return hasReturn ? k + 1 : k; }

    private SQLException noOutParameter(int idx) {
        String why = hasReturn
            ? "only parameter 1 (the return value of {? = call ...}) is an OUT parameter"
            : "use {? = call p(...)} to read the procedure's return value";
        return new SQLFeatureNotSupportedException("netezza-jdbc: parameter " + idx
            + " cannot be an OUT parameter: NPS procedures have no OUT or INOUT arguments; " + why, "0A000");
    }

    private void checkOut(int idx) throws SQLException {
        if (!hasReturn || idx != 1) throw noOutParameter(idx);
    }

    @Override public void registerOutParameter(int i, int sqlType) throws SQLException { checkOut(i); }
    @Override public void registerOutParameter(int i, int sqlType, int scale) throws SQLException { checkOut(i); }
    @Override public void registerOutParameter(int i, int sqlType, String typeName) throws SQLException { checkOut(i); }
    @Override public void registerOutParameter(int i, SQLType sqlType) throws SQLException { checkOut(i); }
    @Override public void registerOutParameter(int i, SQLType sqlType, int scale) throws SQLException { checkOut(i); }
    @Override public void registerOutParameter(int i, SQLType sqlType, String typeName) throws SQLException { checkOut(i); }

    @Override
    public ParameterMetaData getParameterMetaData() throws SQLException {
        return hasReturn ? parameterMetaData(placeholderCount() + 1, 1) : super.getParameterMetaData();
    }

    // ---- execution ---------------------------------------------------------

    @Override public ResultSet executeQuery() throws SQLException {
        returnRow = null;
        ResultSet rs = super.executeQuery();
        capture();
        return rs;
    }

    @Override public int executeUpdate() throws SQLException {
        returnRow = null;
        int n = super.executeUpdate();
        capture();
        return n;
    }

    @Override public boolean execute() throws SQLException {
        returnRow = null;
        boolean r = super.execute();
        capture();
        return r;
    }

    /** Review L7: a call returns a row; executeUpdate of a call stays allowed. */
    @Override boolean rowsAllowedInUpdate() { return true; }

    /** #816: capture() reads the return row with second cursors over the same rows, so the set never streams. */
    @Override boolean streams() { return false; }

    /**
     * #989: a batch of calls. JDBC allows no OUT parameter in a batch, and
     * the return value of {@code {? = call ...}} is OUT parameter 1, so that
     * form is refused before anything is added or sent. Use {@code {call ...}}.
     */
    @Override public void addBatch() throws SQLException {
        if (hasReturn)
            throw new SQLException("a batch cannot return the value of {? = call ...}: JDBC allows no OUT parameter"
                + " in a batch; use {call p(...)} in the batch", "0A000");
        super.addBatch();
    }

    @Override public int[] executeBatch() throws SQLException {
        returnRow = null;
        return super.executeBatch();
    }

    /**
     * #989: every NPS procedure call returns one row of one column, its
     * RETURN value (live on NPS 7.2 and 11.2). In a batch that row is the
     * return value, not a result set, so the element counts as
     * SUCCESS_NO_INFO: the call ran, and NPS gives no row count for it.
     * Any other shape (a RETURNS REFTABLE procedure) is a real result set,
     * which JDBC refuses in a batch (BatchUpdateException, 0A000).
     */
    @Override int batchCountOfRows() throws SQLException {
        ResultSet rs = getResultSet();
        if (!(rs instanceof SmartWireResultSet)) return REFUSE_ROWS;
        SmartWireResultSet count = ((SmartWireResultSet) rs).newCursor();
        int rows = 0;
        while (rows < 2 && count.next()) rows++;
        return count.getMetaData().getColumnCount() == 1 && rows == 1 ? Statement.SUCCESS_NO_INFO : REFUSE_ROWS;
    }

    /**
     * Keep a separate cursor on the return row, so the caller's result set is
     * not consumed. A scalar RETURN is exactly one row of one column. Anything
     * else (a REFTABLE procedure) is refused: its first cell would read as a
     * plausible but wrong return value.
     */
    private void capture() throws SQLException {
        if (!hasReturn) return;
        ResultSet rs = getResultSet();
        if (!(rs instanceof SmartWireResultSet))
            throw new SQLException("{? = call ...} returned no result row: the statement is not a procedure call", "02000");
        SmartWireResultSet row = ((SmartWireResultSet) rs).newCursor();
        int cols = row.getMetaData().getColumnCount();
        int rows = 0;
        SmartWireResultSet count = ((SmartWireResultSet) rs).newCursor();
        while (rows < 2 && count.next()) rows++;
        if (cols != 1 || rows != 1)
            throw new SQLException("{? = call ...} expects one scalar RETURN value, but the procedure ran and returned "
                + cols + " column(s) and " + (rows > 1 ? "more than one row" : rows + " row(s)")
                + " (a RETURNS REFTABLE procedure?); use {call ...} and read getResultSet()", "21000");
        row.next();
        returnRow = row;
    }

    /** The return row for getter {@code idx}. */
    private SmartWireResultSet ret(int idx) throws SQLException {
        checkOut(idx);
        return returnRow();
    }

    private SmartWireResultSet returnRow() throws SQLException {
        if (isClosed()) throw new SQLException("CallableStatement is closed", "HY010");
        if (returnRow == null) throw new SQLException("no return value: execute the statement first", "24000");
        return returnRow;
    }

    // ---- return value getters (parameter 1 of {? = call ...}) --------------

    @Override public boolean wasNull() throws SQLException { return returnRow().wasNull(); }
    @Override public String getString(int i) throws SQLException { return ret(i).getString(1); }
    @Override public String getNString(int i) throws SQLException { return ret(i).getString(1); }
    @Override public boolean getBoolean(int i) throws SQLException { return ret(i).getBoolean(1); }
    @Override public byte getByte(int i) throws SQLException { return ret(i).getByte(1); }
    @Override public short getShort(int i) throws SQLException { return ret(i).getShort(1); }
    @Override public int getInt(int i) throws SQLException { return ret(i).getInt(1); }
    @Override public long getLong(int i) throws SQLException { return ret(i).getLong(1); }
    @Override public float getFloat(int i) throws SQLException { return ret(i).getFloat(1); }
    @Override public double getDouble(int i) throws SQLException { return ret(i).getDouble(1); }
    @Override public BigDecimal getBigDecimal(int i) throws SQLException { return ret(i).getBigDecimal(1); }
    @Override @Deprecated public BigDecimal getBigDecimal(int i, int scale) throws SQLException { return ret(i).getBigDecimal(1, scale); }
    @Override public Date getDate(int i) throws SQLException { return ret(i).getDate(1); }
    @Override public Time getTime(int i) throws SQLException { return ret(i).getTime(1); }
    @Override public Timestamp getTimestamp(int i) throws SQLException { return ret(i).getTimestamp(1); }
    @Override public Object getObject(int i) throws SQLException { return ret(i).getObject(1); }
}
