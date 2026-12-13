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
    /** Review M4: replaced by an empty Result on close(), so the rows can be collected. */
    private WireConnection.Result result;
    private final SmartWireResultSetMetaData meta;
    private int rowIndex = -1;   // -1 = before first row (JDBC cursor convention)
    private boolean lastWasNull; // set by every getter, read by wasNull()
    private boolean closed;

    SmartWireResultSet(SmartWireStatement statement, WireConnection.Result result) {
        this.statement = statement;
        this.result = result;
        // #506: the statement text lets the metadata find the source table.
        this.meta = new SmartWireResultSetMetaData(result,
            statement == null ? null : statement.connectionForMeta(), statement == null ? null : statement.resultSql);
        this.fetchSize = statement == null ? 0 : statement.fetchSizeHint();
    }

    /** A second, independent cursor over the same rows (#137: the CallableStatement return row). */
    SmartWireResultSet newCursor() { return new SmartWireResultSet(statement, result); }

    // ---- navigation --------------------------------------------------------

    @Override
    public boolean next() throws SQLException {
        checkOpen();
        // #816: a streamed set holds one batch; read the next one from the
        // socket when the cursor passes the end of the buffer.
        while (rowIndex + 1 >= result.rows.size()) {
            if (!result.more) {
                rowIndex = result.rows.size();
                // An error after the last row must never read as the end of the set.
                if (result.failure != null) throw failure();
                return false;
            }
            fetch(result.rows.size());
        }
        rowIndex++;
        return true;
    }

    /** #816: the error that ended the answer, as the caller gets it. */
    private SQLException failure() {
        if (streamFailure != null) return streamFailure;
        return statement != null ? statement.streamError(result.failure)
            : new SQLException("Query failed: " + result.failure.getMessage(), result.failure);
    }
    private SQLException streamFailure;

    /** #816: drop the buffered rows before keepFrom and read the next batch. */
    private void fetch(int keepFrom) throws SQLException {
        if (statement == null) throw new SQLException("the result set has rows on the socket but no statement", "XX000");
        long before = result.consumed;
        SQLException e = statement.fetchMore(result, fetchSize, keepFrom);
        if (e != null) streamFailure = e;
        rowIndex -= (int) (result.consumed - before);
        if (result.more && result.rows.size() <= rowIndex + 1)
            throw new SQLException("the driver read no new row of a streamed result set", "XX000");
    }

    /** #816: the set of this cursor while rows of it wait on the socket, or null. */
    WireConnection.Result streamResult() { return result.more ? result : null; }

    /** #816: true when this cursor reads r. */
    boolean resultIs(WireConnection.Result r) { return result == r; }

    @Override public void close() {
        boolean was = closed;
        closed = true;
        if (!was && statement != null) statement.resultSetClosed(this);   // #349: closeOnCompletion
        // #816: rows of the set still on the socket: read and drop them. A
        // close of the socket mid-answer restarts NPS 7.2 (#188), and the
        // next statement needs the session in step.
        if (result.more && statement != null) {
            SQLException e = statement.discardStream(result);
            if (e != null) SmartWireConnection.LOG.warning("the rest of a closed result set ended with an error: " + e.getMessage());
        }
        // Review M4: drop the rows; the column names and types stay for the metadata.
        if (!result.rows.isEmpty()) result = result.shape();
    }
    @Override public boolean isClosed() { return closed; }
    @Override public boolean wasNull() { return lastWasNull; }

    // ---- column lookup -----------------------------------------------------

    /** JDBC columns are 1-based; return the raw decoded String or null. */
    private String cell(int columnIndex) throws SQLException {
        checkOpen();
        if (rowIndex < 0 || rowIndex >= result.rows.size())
            throw new SQLException("No current row (call next() first)", "24000");   // #861
        if (columnIndex < 1 || columnIndex > result.colNames.length)
            throw new SQLException("Column index out of range: " + columnIndex, "07009");
        String v = result.rows.get(rowIndex)[columnIndex - 1];
        lastWasNull = (v == null);
        return v;
    }

    @Override
    public int findColumn(String columnLabel) throws SQLException {
        for (int i = 0; i < result.colNames.length; i++) {
            if (result.colNames[i].equalsIgnoreCase(columnLabel)) return i + 1;
        }
        throw new SQLException("No such column: " + columnLabel, "42703");   // as the server answers an undefined column
    }

    // ---- typed getters by index -------------------------------------------

    /**
     * #331: a binary cell holds one char per byte (ISO-8859-1, see
     * WireConnection.decodeCell). getString must not hand that out as text:
     * bytes above 0x7F would read as wrong characters. It returns the bytes as
     * upper-case hex with no prefix (the form NPS hex_to_binary accepts).
     * getBytes is the way to read the raw bytes.
     */
    private boolean isBinary(int c) { return WireConnection.isBinaryOid(meta.oid(c)); }   // #354: also ST_GEOMETRY

    private static final char[] HEX = "0123456789ABCDEF".toCharArray();

    private static String hex(String cell) {
        char[] out = new char[cell.length() * 2];
        for (int i = 0; i < cell.length(); i++) {
            int b = cell.charAt(i) & 0xFF;
            out[2 * i] = HEX[b >> 4];
            out[2 * i + 1] = HEX[b & 15];
        }
        return new String(out);
    }

    @Override public String getString(int c) throws SQLException {
        String v = cell(c);
        return v != null && isBinary(c) ? hex(v) : v;
    }

    /**
     * #331: the raw bytes of a VARBINARY or ST_GEOMETRY column. A text column
     * gives its value in UTF-8, the client encoding of the session (#354): the
     * driver has the decoded text, not the stored LATIN9 bytes. This is the
     * same rule as PostgreSQL JDBC.
     */
    @Override public byte[] getBytes(int c) throws SQLException {
        String v = cell(c);
        if (v == null) return null;
        return v.getBytes(isBinary(c) ? java.nio.charset.StandardCharsets.ISO_8859_1 : java.nio.charset.StandardCharsets.UTF_8);
    }

    /** #354: the bytes of getBytes as a stream (the driver holds the whole value in memory). */
    @Override public java.io.InputStream getBinaryStream(int c) throws SQLException {
        byte[] b = getBytes(c);
        return b == null ? null : new java.io.ByteArrayInputStream(b);
    }
    @Override public java.io.InputStream getBinaryStream(String c) throws SQLException { return getBinaryStream(findColumn(c)); }

    /** #403: the text of getString as a stream, Clob or Blob (NPS has no LOB type; the value is in memory). */
    @Override public java.io.Reader getCharacterStream(int c) throws SQLException {
        String v = getString(c);
        return v == null ? null : new java.io.StringReader(v);
    }
    @Override public java.io.Reader getCharacterStream(String c) throws SQLException { return getCharacterStream(findColumn(c)); }
    @Override public Clob getClob(int c) throws SQLException {
        String v = getString(c);
        return v == null ? null : new Lobs.MemClob(v);
    }
    @Override public Clob getClob(String c) throws SQLException { return getClob(findColumn(c)); }
    /** #688: NPS sends NCHAR/NVARCHAR as UTF-8 text like any other text, so
     *  the national-character getters are the text getters (Hibernate
     *  @Nationalized reads with getNString). */
    @Override public String getNString(int c) throws SQLException { return getString(c); }
    @Override public String getNString(String c) throws SQLException { return getString(findColumn(c)); }
    @Override public java.io.Reader getNCharacterStream(int c) throws SQLException { return getCharacterStream(c); }
    @Override public java.io.Reader getNCharacterStream(String c) throws SQLException { return getCharacterStream(findColumn(c)); }
    @Override public NClob getNClob(int c) throws SQLException {
        String v = getString(c);
        return v == null ? null : new Lobs.MemClob(v);
    }
    @Override public NClob getNClob(String c) throws SQLException { return getNClob(findColumn(c)); }
    @Override public Blob getBlob(int c) throws SQLException {
        byte[] v = getBytes(c);
        return v == null ? null : new Lobs.MemBlob(v);
    }
    @Override public Blob getBlob(String c) throws SQLException { return getBlob(findColumn(c)); }

    @Override public boolean getBoolean(int c) throws SQLException {
        String v = cell(c);
        if (v == null) return false;
        // Speed: the driver itself writes "true" and "false" (the text of a BOOLEAN cell); these two
        // need no trim, no lower-case copy and no switch.
        if (v.equals("true")) return true;
        if (v.equals("false")) return false;
        String t = v.trim().toLowerCase(java.util.Locale.ROOT);
        // NPS renders BOOL as t/f. #229: only a boolean spelling converts
        // (the set pgjdbc accepts); any other text throws 22018, as the
        // other getters do since #160. It returned false, a wrong read that
        // looked like a real false.
        switch (t) {
            case "t": case "true": case "1": case "y": case "yes": case "on": return true;
            case "f": case "false": case "0": case "n": case "no": case "off": return false;
            default: throw cannotConvert(c, "boolean", v.trim(), "22018", null);
        }
    }

    // #160: a value that does not convert throws SQLException, never a
    // NumberFormatException or IllegalArgumentException. A tool that catches
    // SQLException (DBeaver shows any other exception as "Internal jdbc
    // driver error") then sees the column, the type and the value.

    /** A whole number for getByte..getLong. "3", "3.00" and "-7.9" convert (truncated, as pgjdbc does). */
    private long whole(int c, String type, long min, long max) throws SQLException {
        String v = cell(c);
        if (v == null) return 0;
        String t = v.trim();
        try { long n = Long.parseLong(t); if (n >= min && n <= max) return n; }
        catch (NumberFormatException e) { /* not a plain long: try a decimal below */ }
        BigDecimal b = decimal(c, t, type);
        // compareTo first: it compares exponents, so "1e999999999" costs nothing.
        // Rescale only a value in range with |b| >= 1: its scale is then smaller
        // than its digit count, so setScale cannot compute a huge power of 10.
        if (b.compareTo(BigDecimal.valueOf(min).subtract(BigDecimal.ONE)) <= 0
            || b.compareTo(BigDecimal.valueOf(max).add(BigDecimal.ONE)) >= 0)
            throw outOfRange(c, type, t);
        if (b.abs().compareTo(BigDecimal.ONE) < 0) return 0;
        BigDecimal w = b.setScale(0, java.math.RoundingMode.DOWN);
        if (w.compareTo(BigDecimal.valueOf(min)) < 0 || w.compareTo(BigDecimal.valueOf(max)) > 0)
            throw outOfRange(c, type, t);
        return w.longValue();
    }

    private BigDecimal decimal(int c, String t, String type) throws SQLException {
        try { return new BigDecimal(t); }
        catch (NumberFormatException e) { throw cannotConvert(c, type, t, "22018", e); }
    }

    private SQLException outOfRange(int c, String type, String t) {
        return new SQLDataException("column " + c + " (" + typeName(c) + ") value " + quote(t)
            + " is out of range for " + type, "22003");
    }

    private SQLException cannotConvert(int c, String type, String t, String state, Exception cause) {
        return new SQLDataException("column " + c + " (" + typeName(c) + ") value " + quote(t)
            + " cannot be read as " + type, state, cause);
    }

    private String typeName(int c) {
        return meta.getColumnTypeName(c);
    }

    /** At most 64 characters of the value, so a long text does not flood the message. */
    private static String quote(String t) {
        return "'" + (t.length() > 64 ? t.substring(0, 64) + "..." : t) + "'";
    }

    @Override public byte getByte(int c) throws SQLException { return (byte) whole(c, "byte", Byte.MIN_VALUE, Byte.MAX_VALUE); }
    @Override public short getShort(int c) throws SQLException { return (short) whole(c, "short", Short.MIN_VALUE, Short.MAX_VALUE); }
    @Override public int getInt(int c) throws SQLException { return (int) whole(c, "int", Integer.MIN_VALUE, Integer.MAX_VALUE); }
    @Override public long getLong(int c) throws SQLException { return whole(c, "long", Long.MIN_VALUE, Long.MAX_VALUE); }

    @Override public float getFloat(int c) throws SQLException {
        String v = cell(c);
        if (v == null) return 0f;
        // Float.parseFloat for a number: a cast of the double can round twice.
        try { double d = special(v.trim()); return d != 0 ? (float) d : Float.parseFloat(v.trim()); }
        catch (NumberFormatException e) { throw cannotConvert(c, "float", v.trim(), "22018", e); }
    }

    @Override public double getDouble(int c) throws SQLException {
        String v = cell(c);
        if (v == null) return 0d;
        try { return parseFloating(v.trim()); }
        catch (NumberFormatException e) { throw cannotConvert(c, "double", v.trim(), "22018", e); }
    }

    /**
     * #507: NPS writes a computed FLOAT4 NaN or infinity as nan, inf, -inf,
     * and a stored one (and FLOAT8) as NaN, Infinity. Java parses only the
     * second form, so a computed REAL made the whole row unreadable.
     */
    static double parseFloating(String t) {
        double d = special(t);
        return d == 0 ? Double.parseDouble(t) : d;
    }

    /** NaN or an infinity for the special forms, else 0 (then the caller parses the number). */
    private static double special(String t) {
        // Speed: a number starts with a digit; every special form starts with a letter or a sign.
        // Skipping the lower-case copy for the digit case gives the same answer (0, so the caller parses it).
        if (!t.isEmpty()) { char c0 = t.charAt(0); if (c0 >= '0' && c0 <= '9') return 0; }
        switch (t.toLowerCase(java.util.Locale.ROOT)) {
            case "nan": return Double.NaN;
            case "inf": case "+inf": case "infinity": case "+infinity": return Double.POSITIVE_INFINITY;
            case "-inf": case "-infinity": return Double.NEGATIVE_INFINITY;
            default: return 0;
        }
    }

    @Override public BigDecimal getBigDecimal(int c) throws SQLException {
        String v = cell(c);
        return v == null ? null : decimal(c, v.trim(), "BigDecimal");
    }
    @Override @Deprecated public BigDecimal getBigDecimal(int c, int scale) throws SQLException {
        BigDecimal b = getBigDecimal(c); return b == null ? null : b.setScale(scale, java.math.RoundingMode.HALF_UP);
    }

    /** hh:mm:ss, alone or after the date of a timestamp; a fraction may follow. A zone
     *  offset (TIMETZ) does not match: dropping it would return a wrong time (review). */
    private static final java.util.regex.Pattern TIME = java.util.regex.Pattern.compile("^(?:\\d{4}-\\d{2}-\\d{2}[ T])?(\\d{2}:\\d{2}:\\d{2})(?:\\.(\\d+))?$");

    @Override public Date getDate(int c) throws SQLException { return getDate(c, (Calendar) null); }

    /**
     * #359: the date fields of the server text in the zone of cal (the JVM
     * default zone when cal is null). A BC value gives a java.sql.Date before
     * year 1 (GregorianCalendar ERA=BC); #357 refused it with 22007 because
     * Date.valueOf cannot hold the era. A timestamp gives its date part.
     */
    @Override public Date getDate(int c, Calendar cal) throws SQLException {
        String v = cell(c);
        if (v == null) return null;
        String t = v.trim();
        try { return Temporal.date(fields(c, t, "Date"), cal); }
        catch (IllegalArgumentException e) { throw cannotConvert(c, "Date", t, "22007", e); }
    }

    /** #359: the fields of a date or timestamp text, else 22007. */
    private Temporal.Fields fields(int c, String t, String type) throws SQLException {
        Temporal.Fields f = Temporal.parse(t);
        if (f == null) throw cannotConvert(c, type, t, "22007", null);
        return f;
    }

    @Override public Time getTime(int c) throws SQLException {
        String v = cell(c);
        if (v == null) return null;
        String t = v.trim();
        java.util.regex.Matcher m = TIME.matcher(t);
        try {
            if (m.matches()) {
                Time base = Time.valueOf(m.group(1));
                // #229: keep the milliseconds of the fraction (java.sql.Time holds no more);
                // getObject returns this Time, so it must not drop the fraction to whole seconds.
                String frac = m.group(2);
                if (frac == null) return base;
                int ms = Integer.parseInt((frac + "000").substring(0, 3));
                return new Time(base.getTime() + ms);
            }
        }
        catch (IllegalArgumentException e) { throw cannotConvert(c, "Time", t, "22007", e); }
        throw cannotConvert(c, "Time", t, "22007", null);
    }

    /** #229: hh:mm:ss[.f] then the zone offset +hh[:mm] (NPS writes "03:04:05+01"). */
    private static final java.util.regex.Pattern TIMETZ =
        java.util.regex.Pattern.compile("^(\\d{2}:\\d{2}:\\d{2}(?:\\.\\d{1,9})?)([+-])(\\d{2})(?::?(\\d{2}))?$");

    private java.time.OffsetTime offsetTime(int c, String v) throws SQLException {
        String t = v.trim();
        java.util.regex.Matcher m = TIMETZ.matcher(t);
        if (!m.matches()) throw cannotConvert(c, "OffsetTime", t, "22007", null);
        try {
            int h = Integer.parseInt(m.group(3)), mi = m.group(4) == null ? 0 : Integer.parseInt(m.group(4));
            int sign = "-".equals(m.group(2)) ? -1 : 1;
            return java.time.OffsetTime.of(java.time.LocalTime.parse(m.group(1)),
                java.time.ZoneOffset.ofHoursMinutes(sign * h, sign * mi));
        } catch (RuntimeException e) { throw cannotConvert(c, "OffsetTime", t, "22007", e); }
    }

    @Override public Timestamp getTimestamp(int c) throws SQLException { return getTimestamp(c, (Calendar) null); }

    /** #359: the fields of the server text in the zone of cal; a BC value keeps its era (see getDate). */
    @Override public Timestamp getTimestamp(int c, Calendar cal) throws SQLException {
        String v = cell(c);
        if (v == null) return null;
        String t = v.trim();
        try { return Temporal.timestamp(fields(c, t, "Timestamp"), cal); }
        catch (IllegalArgumentException e) { throw cannotConvert(c, "Timestamp", t, "22007", e); }
    }

    /** #359: the time of day in the zone of cal, with the milliseconds. */
    @Override public Time getTime(int c, Calendar cal) throws SQLException {
        if (cal == null) return getTime(c);
        java.time.LocalTime lt = localTime(c);
        return lt == null ? null : Temporal.time(lt, cal);
    }

    private java.time.LocalTime localTime(int c) throws SQLException {
        String v = cell(c);
        if (v == null) return null;
        String t = v.trim();
        java.util.regex.Matcher m = TIME.matcher(t);
        try { if (m.matches()) return java.time.LocalTime.parse(m.group(1) + (m.group(2) == null ? "" : "." + m.group(2))); }
        catch (RuntimeException e) { throw cannotConvert(c, "LocalTime", t, "22007", e); }
        throw cannotConvert(c, "LocalTime", t, "22007", null);
    }

    /**
     * #359: JDBC 4.2 getObject(col, Class). DATE gives LocalDate, TIME gives
     * LocalTime, TIMESTAMP gives LocalDateTime, TIMETZ gives OffsetTime (with
     * the proleptic year for BC: 44 BC is year -43). NPS TIMESTAMP has no
     * zone, so OffsetDateTime reads it at UTC, as pgjdbc does. A class that
     * has no conversion throws 22018; it never returns null or a guess.
     */
    @Override public <T> T getObject(int c, Class<T> type) throws SQLException {
        if (type == null) throw new SQLException("getObject: type is null", "HY009");
        String v = cell(c);
        if (v == null) { lastWasNull = true; return null; }
        String t = v.trim();
        Object o;
        try {
            if (type == java.time.LocalDate.class) o = Temporal.localDate(fields(c, t, "LocalDate"));
            else if (type == java.time.LocalDateTime.class) o = Temporal.localDateTime(fields(c, t, "LocalDateTime"));
            else if (type == java.time.OffsetDateTime.class)
                o = Temporal.localDateTime(fields(c, t, "OffsetDateTime")).atOffset(java.time.ZoneOffset.UTC);
            else if (type == java.time.LocalTime.class) o = localTime(c);
            else if (type == java.time.OffsetTime.class) o = offsetTime(c, v);
            else if (type == String.class) o = getString(c);
            else if (type == Integer.class) o = getInt(c);
            else if (type == Long.class) o = getLong(c);
            else if (type == Short.class) o = getShort(c);
            else if (type == Byte.class) o = getByte(c);
            else if (type == Double.class) o = getDouble(c);
            else if (type == Float.class) o = getFloat(c);
            else if (type == Boolean.class) o = getBoolean(c);
            else if (type == BigDecimal.class) o = getBigDecimal(c);
            else if (type == java.math.BigInteger.class) o = getBigDecimal(c).toBigIntegerExact();
            else if (type == Date.class) o = getDate(c);
            else if (type == Time.class) o = getTime(c);
            else if (type == Timestamp.class) o = getTimestamp(c);
            else if (type == byte[].class) o = getBytes(c);
            else if (type.isInstance(getObject(c))) o = getObject(c);
            else throw cannotConvert(c, type.getName(), t, "22018", null);
        } catch (java.time.DateTimeException e) {
            throw cannotConvert(c, type.getSimpleName(), t, "22007", e);
        } catch (ArithmeticException e) {
            throw cannotConvert(c, type.getSimpleName(), t, "22018", e);
        }
        return type.cast(o);
    }

    @Override
    public Object getObject(int c) throws SQLException {
        // Map by SQL type so callers get sensible Java types, not just Strings.
        String v = cell(c);
        if (v == null) return null;
        switch (meta.oid(c)) {
            case 21: case 23: case 2500: return getInt(c);             // int2/int4/byteint (#229)
            case 20: return getLong(c);                                // int8
            case 700: return getFloat(c);                              // float4
            case 701: return getDouble(c);                             // float8
            case 1700: return getBigDecimal(c);                        // numeric
            case 16: return getBoolean(c);                             // bool
            // #229: the class that getColumnClassName names, so a tool that
            // casts getObject to it does not fail with ClassCastException.
            case 1082: return getDate(c);                              // date
            case 1083: return getTime(c);                              // time
            case 1114: case 1184: return getTimestamp(c);              // timestamp
            case 1266: return offsetTime(c, v);                        // timetz
            case WireConnection.OID_VARBINARY: return getBytes(c);     // #331: byte[], as getColumnClassName says
            // #792: ST_GEOMETRY holds raw bytes too. The default branch gave a
            // String with one char per byte, and a tool that wrote it back failed.
            case WireConnection.OID_GEOMETRY: return getBytes(c);
            default: return v;                                         // text, interval as String
        }
    }

    // ---- typed getters by label (delegate to index) -----------------------

    @Override public String getString(String c) throws SQLException { return getString(findColumn(c)); }
    @Override public byte[] getBytes(String c) throws SQLException { return getBytes(findColumn(c)); }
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
    @Override public <T> T getObject(String c, Class<T> type) throws SQLException { return getObject(findColumn(c), type); }
    @Override public Date getDate(String c, Calendar cal) throws SQLException { return getDate(findColumn(c), cal); }
    @Override public Time getTime(String c, Calendar cal) throws SQLException { return getTime(findColumn(c), cal); }
    @Override public Timestamp getTimestamp(String c, Calendar cal) throws SQLException { return getTimestamp(findColumn(c), cal); }

    // ---- metadata / misc ---------------------------------------------------

    @Override public ResultSetMetaData getMetaData() { return meta; }
    /** #1031: through a pooled handle, the statement object of the handle (rs.getStatement() == st). */
    @Override public Statement getStatement() {
        Statement f = statement == null ? null : statement.facade;
        return f != null ? f : statement;
    }
    @Override public SQLWarning getWarnings() { return null; }
    @Override public void clearWarnings() { }
    @Override public int getType() { return TYPE_FORWARD_ONLY; }
    @Override public int getConcurrency() { return CONCUR_READ_ONLY; }
    @Override public int getFetchDirection() { return FETCH_FORWARD; }
    @Override public void setFetchDirection(int d) { }
    /** #402, #816: the batch size of a streamed set; 0 = the driver default. */
    private int fetchSize;
    @Override public int getFetchSize() throws SQLException { checkOpen(); return fetchSize; }
    @Override public void setFetchSize(int rows) throws SQLException {
        checkOpen();
        if (rows < 0) throw new SQLException("fetch size must be 0 or more, got " + rows, "HY024");
        fetchSize = rows;
    }
    @Override public String getCursorName() throws SQLException { throw unsupported("getCursorName"); }
    @Override public boolean isBeforeFirst() { return rowIndex < 0 && !result.rows.isEmpty(); }
    @Override public boolean isAfterLast() {
        return !result.more && rowIndex >= result.rows.size() && (result.consumed > 0 || !result.rows.isEmpty());
    }
    @Override public boolean isFirst() { return rowIndex == 0 && result.consumed == 0; }
    // #402: with no rows, "size - 1" is -1 and equals the before-first index, so
    // an empty result said "last". JDBC: false for an empty result, error when closed.
    @Override public boolean isLast() throws SQLException {
        checkOpen();
        if (rowIndex < 0 || rowIndex != result.rows.size() - 1) return false;
        // #816: the last buffered row; read on (keep this row) to see whether more come.
        while (result.more && rowIndex == result.rows.size() - 1) fetch(rowIndex);
        return rowIndex == result.rows.size() - 1;
    }
    @Override public int getRow() { return rowIndex < 0 || rowIndex >= result.rows.size() ? 0 : (int) Math.min(Integer.MAX_VALUE, result.consumed + rowIndex + 1); }
    @Override public int getHoldability() { return HOLD_CURSORS_OVER_COMMIT; }   // #691

    @Override public <T> T unwrap(Class<T> iface) throws SQLException {
        if (iface.isInstance(this)) return iface.cast(this);
        throw new SQLException("Not a wrapper for " + iface);
    }
    @Override public boolean isWrapperFor(Class<?> iface) { return iface.isInstance(this); }

    private void checkOpen() throws SQLException {
        if (closed) throw new SQLException("ResultSet is closed", "24000");
    }

    // ===== Unsupported ResultSet surface ====================================
    // Everything below is out of scope for this increment: scrollable cursors,
    // updatable rows, streaming LOBs, and the legacy getUnicodeStream path.
    // Each throws a clear SQLFeatureNotSupportedException rather than returning
    // a misleading default.
}
