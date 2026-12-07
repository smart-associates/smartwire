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
 * <p>Placeholders inside string literals, double-quoted identifiers and
 * {@code --} or block comments in the SQL template are intentionally left
 * untouched; an unterminated literal, identifier or block comment fails the
 * prepare with an {@link SQLException} (GH #80, see {@link #scanPlaceholders}).
 */
class SmartWirePreparedStatement extends UnsupportedPreparedStatement {

    private final String sql;
    private Object[] params;
    /** #183: true for each parameter the caller set (NULL included); an unset one is refused, never sent as NULL. */
    private boolean[] bound;

    SmartWirePreparedStatement(SmartWireConnection c, WireConnection wire, String sql) throws SQLException {
        super(c, wire);
        requireText(sql);   // #149: a null text gave a NullPointerException here
        this.sql = sql;
        this.params = new Object[countPlaceholders(sql)];
        this.bound = new boolean[params.length];
    }

    /** The caller's index of placeholder k (1-based); {@link SmartWireCallableStatement} shifts past the return value. */
    int callerIndex(int k) { return k; }

    /** Count '?' placeholders outside literals, identifiers and comments (GH #80). */
    private static int countPlaceholders(String s) throws SQLException {
        final int[] n = {0};
        scanPlaceholders(s, i -> n[0]++);
        return n[0];
    }

    /** Called with the index of each real '?' placeholder. */
    interface PlaceholderSink { void at(int index) throws SQLException; }

    /**
     * The placeholder lexer (GH #80). It must agree with the server lexer
     * about what is outside SQL text, or a bound value can become SQL. It
     * skips {@code '...'} literals and {@code "..."} identifiers (a doubled
     * quote is an escape), {@code --} comments to end of line and
     * block comments. An unterminated literal, identifier or block comment
     * throws, because a guess there is unsafe.
     */
    static void scanPlaceholders(String s, PlaceholderSink sink) throws SQLException {
        int n = s.length();
        int i = 0;
        while (i < n) {
            char ch = s.charAt(i);
            if (ch == '\'' || ch == '"') {
                i++;
                while (true) {
                    if (i >= n) throw new SQLException(ch == '\''
                            ? "unterminated string literal in SQL text"
                            : "unterminated quoted identifier in SQL text", "42601");
                    if (s.charAt(i) == ch) {
                        i++;
                        if (i < n && s.charAt(i) == ch) { i++; continue; }
                        break;
                    }
                    i++;
                }
            } else if (ch == '-' && i + 1 < n && s.charAt(i + 1) == '-') {
                while (i < n && s.charAt(i) != '\n') i++;
            } else if (ch == '/' && i + 1 < n && s.charAt(i + 1) == '*') {
                int depth = 0;
                while (true) {
                    if (i >= n) throw new SQLException("unterminated block comment in SQL text", "42601");
                    if (s.charAt(i) == '/' && i + 1 < n && s.charAt(i + 1) == '*') {
                        if (depth > 0) throw new SQLException("nested block comment in SQL text (refused: the server's nesting rule is not assumed)", "42601");
                        depth++; i += 2;
                    }
                    else if (s.charAt(i) == '*' && i + 1 < n && s.charAt(i + 1) == '/') {
                        depth--; i += 2;
                        if (depth == 0) break;
                    } else i++;
                }
            } else {
                if (ch == '?') sink.at(i);
                i++;
            }
        }
    }

    // ---- parameter setters -------------------------------------------------

    /** Bind one value. {@link SmartWireCallableStatement} overrides it to shift past the return value (#137). */
    void set(int idx, Object v) throws SQLException {
        if (idx < 1 || idx > params.length)
            throw new SQLException("Parameter index out of range: " + idx + " (have " + params.length + ")");
        params[idx - 1] = v;
        bound[idx - 1] = true;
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
    @Override public void clearParameters() throws SQLException {
        params = new Object[params.length];
        bound = new boolean[params.length];
    }

    // ---- literal rendering (the security boundary) -------------------------

    /** Turn one bound value into a SQL literal. */
    static String literal(Object v) throws SQLException {
        if (v == null) return "NULL";
        // A number gets a leading space so its sign cannot join the
        // template text: "100-?" with -1 must not render "100--1", where "--"
        // starts a line comment and drops the rest of the statement (#46).
        // #93: NaN and infinity have no SQL literal; " NaN" / " Infinity"
        // would reach the server as a bare identifier. Refuse them.
        if ((v instanceof Double && !Double.isFinite((Double) v))
                || (v instanceof Float && !Float.isFinite((Float) v)))
            throw new SQLException("NaN and infinity have no SQL literal: " + v, "22000");
        if (v instanceof Number) return " " + v;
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

    /** Substitute bound parameters for real '?' placeholders (see {@link #scanPlaceholders}). */
    String render() throws SQLException {
        // #183: JDBC requires an error for a parameter that is not set; it was sent as NULL.
        for (int k = 0; k < bound.length; k++)
            if (!bound[k]) throw new SQLException("parameter " + callerIndex(k + 1) + " is not set; set it"
                + " (setNull for NULL) before the statement runs; nothing was sent to the server", "07001");
        StringBuilder out = new StringBuilder(sql.length() + 32);
        final int[] st = {0, 0};   // [0] = next parameter, [1] = start of pending verbatim text
        scanPlaceholders(sql, i -> {
            if (st[0] >= params.length) throw new SQLException("Too few parameters bound");
            out.append(sql, st[1], i).append(literal(params[st[0]++]));
            st[1] = i + 1;
        });
        // params has one slot per placeholder of this same scan of the final
        // sql, so every slot is used here; the 07001 check above covers unset ones.
        out.append(sql, st[1], sql.length());
        return out.toString();
    }

    // ---- execution (render, then run through the simple-query path) --------

    // #160: render() runs before the Statement guard; it needs its own.
    @Override public ResultSet executeQuery() throws SQLException { return super.executeQuery(rendered()); }
    @Override public int executeUpdate() throws SQLException { return super.executeUpdate(rendered()); }
    @Override public boolean execute() throws SQLException { return super.execute(rendered()); }

    /** #138: add the current parameter set; it is rendered now, so a missing parameter fails here. */
    @Override public void addBatch() throws SQLException {
        checkOpen();
        addRenderedBatch(rendered());
    }

    /** JDBC: a PreparedStatement takes no SQL text in addBatch. */
    @Override public void addBatch(String sql) throws SQLException {
        throw new SQLException("addBatch(String) cannot be called on a PreparedStatement; use addBatch()", "HY000");
    }

    private String rendered() throws SQLException {
        try { return render(); }
        catch (RuntimeException | LinkageError | OutOfMemoryError e) { throw internal(e); }
    }

    /** Number of '?' placeholders in the SQL that is sent. */
    final int placeholderCount() { return params.length; }

    @Override
    public ParameterMetaData getParameterMetaData() throws SQLException {
        return parameterMetaData(params.length, 0);
    }

    /**
     * Parameter type reflection is not implemented; expose the count so
     * tools that only ask "how many params?" still work. {@code outIndex}
     * is the one OUT parameter (the #137 return value), or 0 for none.
     */
    static ParameterMetaData parameterMetaData(final int count, final int outIndex) {
        return new ParameterMetaData() {
            @Override public int getParameterCount() { return count; }
            @Override public int isNullable(int p) { return ParameterMetaData.parameterNullableUnknown; }
            @Override public boolean isSigned(int p) { return true; }
            @Override public int getPrecision(int p) { return 0; }
            @Override public int getScale(int p) { return 0; }
            @Override public int getParameterType(int p) { return Types.OTHER; }
            @Override public String getParameterTypeName(int p) { return "OTHER"; }
            @Override public String getParameterClassName(int p) { return "java.lang.Object"; }
            @Override public int getParameterMode(int p) { return p == outIndex ? ParameterMetaData.parameterModeOut : ParameterMetaData.parameterModeIn; }
            @Override public <T> T unwrap(Class<T> iface) throws SQLException {
                if (iface.isInstance(this)) return iface.cast(this);
                throw new SQLException("Not a wrapper for " + iface);
            }
            @Override public boolean isWrapperFor(Class<?> iface) { return iface.isInstance(this); }
        };
    }
}
