package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.io.InputStream;
import java.io.Reader;
import java.math.BigDecimal;
import java.net.URL;
import java.sql.*;
import java.util.Calendar;
import java.util.Map;

/**
 * Forward-only, read-only {@link ResultSet} over the decoded rows of one query.
 *
 * <p>The NPS wire layer ({@link WireConnection}) already decodes every value to
 * a Java {@code String} with the correct charset (UTF-8 on our sessions; see
 * {@code WireConnection.decodeText}). This class turns those strings into the
 * typed getters JDBC callers expect ({@code getInt}, {@code getLong},
 * {@code getBigDecimal}, ...) and tracks SQL NULL for {@link #wasNull()}.
 *
 * <p>Only the widely-used getters and navigation methods are implemented; every
 * other {@link ResultSet} method throws {@link SQLFeatureNotSupportedException}
 * (see the stub block at the bottom of the file). Cursor scrolling, updates,
 * and streaming LOBs are out of scope for this increment.
 */
final class SmartWireResultSet extends UnsupportedResultSet {

    private final SmartWireStatement statement;
    private final WireConnection.Result result;
    private final SmartWireResultSetMetaData meta;
    private int rowIndex = -1;   // -1 = before first row (JDBC cursor convention)
    private boolean lastWasNull; // set by every getter, read by wasNull()
    private boolean closed;

    SmartWireResultSet(SmartWireStatement statement, WireConnection.Result result) {
        this.statement = statement;
        this.result = result;
        this.meta = new SmartWireResultSetMetaData(result);
    }

    /** A second, independent cursor over the same rows (#137: the CallableStatement return row). */
    SmartWireResultSet newCursor() { return new SmartWireResultSet(statement, result); }

    // ---- navigation --------------------------------------------------------

    @Override
    public boolean next() throws SQLException {
        checkOpen();
        if (rowIndex + 1 >= result.rows.size()) { rowIndex = result.rows.size(); return false; }
        rowIndex++;
        return true;
    }

    @Override public void close() { closed = true; }
    @Override public boolean isClosed() { return closed; }
    @Override public boolean wasNull() { return lastWasNull; }

    // ---- column lookup -----------------------------------------------------

    /** JDBC columns are 1-based; return the raw decoded String or null. */
    private String cell(int columnIndex) throws SQLException {
        checkOpen();
        if (rowIndex < 0 || rowIndex >= result.rows.size())
            throw new SQLException("No current row (call next() first)");
        if (columnIndex < 1 || columnIndex > result.colNames.length)
            throw new SQLException("Column index out of range: " + columnIndex);
        String v = result.rows.get(rowIndex)[columnIndex - 1];
        lastWasNull = (v == null);
        return v;
    }

    @Override
    public int findColumn(String columnLabel) throws SQLException {
        for (int i = 0; i < result.colNames.length; i++) {
            if (result.colNames[i].equalsIgnoreCase(columnLabel)) return i + 1;
        }
        throw new SQLException("No such column: " + columnLabel);
    }

    // ---- typed getters by index -------------------------------------------

    @Override public String getString(int c) throws SQLException { return cell(c); }

    @Override public boolean getBoolean(int c) throws SQLException {
        String v = cell(c);
        if (v == null) return false;
        v = v.trim();
        // NPS renders BOOL as t/f; also accept the usual truthy spellings.
        return v.equalsIgnoreCase("t") || v.equalsIgnoreCase("true") || v.equals("1");
    }

    @Override public byte getByte(int c) throws SQLException { String v = cell(c); return v == null ? 0 : Byte.parseByte(v.trim()); }
    @Override public short getShort(int c) throws SQLException { String v = cell(c); return v == null ? 0 : Short.parseShort(v.trim()); }
    @Override public int getInt(int c) throws SQLException { String v = cell(c); return v == null ? 0 : Integer.parseInt(v.trim()); }
    @Override public long getLong(int c) throws SQLException { String v = cell(c); return v == null ? 0L : Long.parseLong(v.trim()); }
    @Override public float getFloat(int c) throws SQLException { String v = cell(c); return v == null ? 0f : Float.parseFloat(v.trim()); }
    @Override public double getDouble(int c) throws SQLException { String v = cell(c); return v == null ? 0d : Double.parseDouble(v.trim()); }

    @Override public BigDecimal getBigDecimal(int c) throws SQLException { String v = cell(c); return v == null ? null : new BigDecimal(v.trim()); }
    @Override @Deprecated public BigDecimal getBigDecimal(int c, int scale) throws SQLException {
        BigDecimal b = getBigDecimal(c); return b == null ? null : b.setScale(scale, java.math.RoundingMode.HALF_UP);
    }

    @Override public Date getDate(int c) throws SQLException { String v = cell(c); return v == null ? null : Date.valueOf(v.trim()); }
    @Override public Time getTime(int c) throws SQLException { String v = cell(c); return v == null ? null : Time.valueOf(v.trim()); }
    @Override public Timestamp getTimestamp(int c) throws SQLException { String v = cell(c); return v == null ? null : Timestamp.valueOf(v.trim()); }

    @Override
    public Object getObject(int c) throws SQLException {
        // Map by SQL type so callers get sensible Java types, not just Strings.
        String v = cell(c);
        if (v == null) return null;
        switch (meta.oid(c)) {
            case 21: case 23: return Integer.valueOf(v.trim());        // int2/int4
            case 20: return Long.valueOf(v.trim());                    // int8
            case 700: return Float.valueOf(v.trim());                  // float4
            case 701: return Double.valueOf(v.trim());                 // float8
            case 1700: return new BigDecimal(v.trim());                // numeric
            case 16: return getBoolean(c);                             // bool
            default: return v;                                         // text/date/time as String
        }
    }

    // ---- typed getters by label (delegate to index) -----------------------

    @Override public String getString(String c) throws SQLException { return getString(findColumn(c)); }
    @Override public boolean getBoolean(String c) throws SQLException { return getBoolean(findColumn(c)); }
    @Override public byte getByte(String c) throws SQLException { return getByte(findColumn(c)); }
    @Override public short getShort(String c) throws SQLException { return getShort(findColumn(c)); }
    @Override public int getInt(String c) throws SQLException { return getInt(findColumn(c)); }
    @Override public long getLong(String c) throws SQLException { return getLong(findColumn(c)); }
    @Override public float getFloat(String c) throws SQLException { return getFloat(findColumn(c)); }
    @Override public double getDouble(String c) throws SQLException { return getDouble(findColumn(c)); }
    @Override public BigDecimal getBigDecimal(String c) throws SQLException { return getBigDecimal(findColumn(c)); }
    @Override @Deprecated public BigDecimal getBigDecimal(String c, int s) throws SQLException { return getBigDecimal(findColumn(c), s); }
    @Override public Date getDate(String c) throws SQLException { return getDate(findColumn(c)); }
    @Override public Time getTime(String c) throws SQLException { return getTime(findColumn(c)); }
    @Override public Timestamp getTimestamp(String c) throws SQLException { return getTimestamp(findColumn(c)); }
    @Override public Object getObject(String c) throws SQLException { return getObject(findColumn(c)); }

    // ---- metadata / misc ---------------------------------------------------

    @Override public ResultSetMetaData getMetaData() { return meta; }
    @Override public Statement getStatement() { return statement; }
    @Override public SQLWarning getWarnings() { return null; }
    @Override public void clearWarnings() { }
    @Override public int getType() { return TYPE_FORWARD_ONLY; }
    @Override public int getConcurrency() { return CONCUR_READ_ONLY; }
    @Override public int getFetchDirection() { return FETCH_FORWARD; }
    @Override public void setFetchDirection(int d) { }
    @Override public int getFetchSize() { return result.rows.size(); }
    @Override public void setFetchSize(int rows) { }
    @Override public String getCursorName() throws SQLException { throw unsupported("getCursorName"); }
    @Override public boolean isBeforeFirst() { return rowIndex < 0 && !result.rows.isEmpty(); }
    @Override public boolean isAfterLast() { return rowIndex >= result.rows.size() && !result.rows.isEmpty(); }
    @Override public boolean isFirst() { return rowIndex == 0; }
    @Override public boolean isLast() { return rowIndex == result.rows.size() - 1; }
    @Override public int getRow() { return rowIndex < 0 || rowIndex >= result.rows.size() ? 0 : rowIndex + 1; }
    @Override public int getHoldability() { return CLOSE_CURSORS_AT_COMMIT; }

    @Override public <T> T unwrap(Class<T> iface) throws SQLException {
        if (iface.isInstance(this)) return iface.cast(this);
        throw new SQLException("Not a wrapper for " + iface);
    }
    @Override public boolean isWrapperFor(Class<?> iface) { return iface.isInstance(this); }

    private void checkOpen() throws SQLException {
        if (closed) throw new SQLException("ResultSet is closed");
    }

    // ===== Unsupported ResultSet surface ====================================
    // Everything below is out of scope for this increment: scrollable cursors,
    // updatable rows, streaming LOBs, and the legacy getUnicodeStream path.
    // Each throws a clear SQLFeatureNotSupportedException rather than returning
    // a misleading default.
}
