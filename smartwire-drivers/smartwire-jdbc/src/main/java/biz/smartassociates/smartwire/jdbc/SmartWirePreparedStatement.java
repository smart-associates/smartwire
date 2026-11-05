package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.math.BigDecimal;
import java.sql.*;

/**
 * A {@link PreparedStatement} that binds parameters by safe client-side
 * interpolation.
 *
 * <p>NPS's simple-query channel (the one this driver uses) has no server-side
 * bind protocol, so we substitute each {@code ?} placeholder with a correctly
 * quoted literal before sending. Correctness here is a security boundary, so
 * the rules are deliberate and documented:
 *
 * <ul>
 *   <li><b>Strings</b> are wrapped in single quotes with every embedded single
 *       quote doubled ({@code '} → {@code ''}). On NPS a backslash inside a
 *       string is a literal backslash (standard-conforming strings), so no
 *       backslash escaping is needed or wanted — doubling the quote is the
 *       complete and correct defence against injection.</li>
 *   <li><b>Numbers/booleans</b> are emitted bare (never quoted).</li>
 *   <li><b>Dates/times</b> use unambiguous {@code DATE '...'} / {@code TIME}/
 *       {@code TIMESTAMP} literals matching the ISO DateStyle we set at
 *       connect.</li>
 *   <li><b>NULL</b> emits the bare keyword {@code NULL}.</li>
 * </ul>
 *
 * <p>Placeholders inside string literals or comments in the SQL template are
 * intentionally left untouched (see {@link #render()}).
 */
final class SmartWirePreparedStatement extends UnsupportedPreparedStatement {

    private final String sql;
    private Object[] params;

    SmartWirePreparedStatement(SmartWireConnection c, WireConnection wire, String sql) {
        super(c, wire);
        this.sql = sql;
        this.params = new Object[countPlaceholders(sql)];
    }

    /** Count '?' placeholders that are NOT inside a string literal. */
    private static int countPlaceholders(String s) {
        int n = 0; boolean inStr = false;
        for (int i = 0; i < s.length(); i++) {
            char ch = s.charAt(i);
            if (ch == '\'') inStr = !inStr;
            else if (ch == '?' && !inStr) n++;
        }
        return n;
    }

    // ---- parameter setters -------------------------------------------------

    private void set(int idx, Object v) throws SQLException {
        if (idx < 1 || idx > params.length)
            throw new SQLException("Parameter index out of range: " + idx + " (have " + params.length + ")");
        params[idx - 1] = v;
    }

    @Override public void setNull(int i, int sqlType) throws SQLException { set(i, null); }
    @Override public void setNull(int i, int sqlType, String typeName) throws SQLException { set(i, null); }
    @Override public void setBoolean(int i, boolean x) throws SQLException { set(i, x); }
    @Override public void setByte(int i, byte x) throws SQLException { set(i, x); }
    @Override public void setShort(int i, short x) throws SQLException { set(i, x); }
    @Override public void setInt(int i, int x) throws SQLException { set(i, x); }
    @Override public void setLong(int i, long x) throws SQLException { set(i, x); }
    @Override public void setFloat(int i, float x) throws SQLException { set(i, x); }
    @Override public void setDouble(int i, double x) throws SQLException { set(i, x); }
    @Override public void setBigDecimal(int i, BigDecimal x) throws SQLException { set(i, x); }
    @Override public void setString(int i, String x) throws SQLException { set(i, x); }
    @Override public void setDate(int i, Date x) throws SQLException { set(i, x); }
    @Override public void setTime(int i, Time x) throws SQLException { set(i, x); }
    @Override public void setTimestamp(int i, Timestamp x) throws SQLException { set(i, x); }
    @Override public void setObject(int i, Object x) throws SQLException { set(i, x); }
    @Override public void setObject(int i, Object x, int targetSqlType) throws SQLException { set(i, x); }
    @Override public void clearParameters() throws SQLException { params = new Object[params.length]; }

    // ---- literal rendering (the security boundary) -------------------------

    /** Turn one bound value into a SQL literal. */
    static String literal(Object v) throws SQLException {
        if (v == null) return "NULL";
        // A number is wrapped in parentheses so its sign cannot join the
        // template text: "100-?" with -1 must not render "100--1", where "--"
        // starts a line comment and drops the rest of the statement (#46).
        if (v instanceof Number) return "(" + v + ")";
        if (v instanceof Boolean) return v.toString();
        if (v instanceof Date) return "DATE '" + v + "'";
        if (v instanceof Time) return "TIME '" + v + "'";
        if (v instanceof Timestamp) return "TIMESTAMP '" + escape(v.toString()) + "'";
        // Everything else is treated as text: single-quote and double any quote.
        return "'" + escape(v.toString()) + "'";
    }

    /**
     * Double every single quote — the complete injection defence on NPS.
     *
     * <p>Also rejects an embedded NUL byte. The simple-query wire message is
     * the SQL text followed by a single trailing NUL (see the {@code 'P'}
     * frame in the wire protocol), so the appliance reads the query as a
     * NUL-terminated string. A parameter value containing {@code '\0'} would
     * truncate the rendered SQL at that byte — silently dropping everything
     * after it, including the closing quote and any trailing predicate an
     * application relies on for authorization (e.g. {@code ... AND owner_id
     * = '<param>' AND deleted = false}). That is a NUL-truncation injection
     * vector, not merely data corruption, so it is refused via a
     * {@link SQLException} rather than passed through.
     */
    private static String escape(String s) throws SQLException {
        if (s.indexOf('\0') >= 0) {
            throw new SQLException("parameter value contains a NUL byte, which would truncate the query on the wire");
        }
        return s.replace("'", "''");
    }

    /** Substitute bound parameters for '?' placeholders outside string literals. */
    String render() throws SQLException {
        StringBuilder out = new StringBuilder(sql.length() + 32);
        boolean inStr = false; int p = 0;
        for (int i = 0; i < sql.length(); i++) {
            char ch = sql.charAt(i);
            if (ch == '\'') inStr = !inStr;
            if (ch == '?' && !inStr) {
                if (p >= params.length) throw new SQLException("Too few parameters bound");
                out.append(literal(params[p++]));
            } else {
                out.append(ch);
            }
        }
        if (p != params.length) throw new SQLException("Parameter " + (p + 1) + " was never set");
        return out.toString();
    }

    // ---- execution (render, then run through the simple-query path) --------

    @Override public ResultSet executeQuery() throws SQLException { return super.executeQuery(render()); }
    @Override public int executeUpdate() throws SQLException { return super.executeUpdate(render()); }
    @Override public boolean execute() throws SQLException { return super.execute(render()); }

    @Override
    public ParameterMetaData getParameterMetaData() throws SQLException {
        // Parameter type reflection is not implemented; expose the count so
        // tools that only ask "how many params?" still work.
        final int count = params.length;
        return new ParameterMetaData() {
            @Override public int getParameterCount() { return count; }
            @Override public int isNullable(int p) { return ParameterMetaData.parameterNullableUnknown; }
            @Override public boolean isSigned(int p) { return true; }
            @Override public int getPrecision(int p) { return 0; }
            @Override public int getScale(int p) { return 0; }
            @Override public int getParameterType(int p) { return Types.OTHER; }
            @Override public String getParameterTypeName(int p) { return "OTHER"; }
            @Override public String getParameterClassName(int p) { return "java.lang.Object"; }
            @Override public int getParameterMode(int p) { return ParameterMetaData.parameterModeIn; }
            @Override public <T> T unwrap(Class<T> iface) throws SQLException {
                if (iface.isInstance(this)) return iface.cast(this);
                throw new SQLException("Not a wrapper for " + iface);
            }
            @Override public boolean isWrapperFor(Class<?> iface) { return iface.isInstance(this); }
        };
    }
}
