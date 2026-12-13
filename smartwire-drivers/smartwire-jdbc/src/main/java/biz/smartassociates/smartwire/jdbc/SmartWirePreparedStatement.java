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

    /** #184: the INSERT shape of the batch fast path, or null: the #138 loop only. */
    private final ExtBatch.Shape fastShape;
    /** #184: a snapshot of the parameters of each addBatch, for the fast path. */
    private final java.util.List<Object[]> fastRows = new java.util.ArrayList<>();
    /** The loop text of a fast-path row that holds a value ExtBatch cannot copy, by row number. */
    private final java.util.Map<Integer, String> fastTexts = new java.util.HashMap<>();
    private final SmartWireConnection conn;
    private final WireConnection wireRef;

    SmartWirePreparedStatement(SmartWireConnection c, WireConnection wire, String sql) throws SQLException {
        super(c, wire);
        requireText(sql);   // #149: a null text gave a NullPointerException here
        // #400: translate the JDBC escapes of the template once, before the
        // placeholder count, so {fn LCASE(?)} binds as LOWER(?).
        sql = Escapes.translate(sql);
        this.sql = sql;
        this.params = new Object[countPlaceholders(sql)];
        this.bound = new boolean[params.length];
        this.conn = c;
        this.wireRef = wire;
        // #184: only with the property on, and only for the exact INSERT shape.
        ExtBatch.Shape shape = c != null && c.batchExternalTable && getClass() == SmartWirePreparedStatement.class
            ? ExtBatch.parse(sql) : null;
        this.fastShape = shape != null && shape.params == params.length ? shape : null;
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
     * quote is an escape), {@code --} comments to the first CR or LF and
     * block comments, which nest as on the server (#185). An unterminated literal, identifier or block comment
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
                // NPS ends the comment at a CR too (5.1 rule 9). With LF alone,
                // "SELECT 1 --'" CR ", '" LF "?" read the literal as comment and
                // put the bound value into SQL code; now the open literal throws.
                i = biz.smartassociates.smartwire.jdbc.proto.SqlLexer.lineCommentEnd(s, i);
            } else if (ch == '/' && i + 1 < n && s.charAt(i + 1) == '*') {
                // #185: NPS nests block comments; the shared lexer follows it.
                i = biz.smartassociates.smartwire.jdbc.proto.SqlLexer.skipBlockComment(s, i);
                if (i < 0) throw new SQLException("unterminated block comment in SQL text", "42601");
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
            throw new SQLException("Parameter index out of range: " + idx + " (have " + params.length + ")", "07009");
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
    // #479: NPS NCHAR and NVARCHAR take the same UTF-8 text literal as
    // VARCHAR (live: BMP and supplementary characters round-trip), so the N
    // setters bind as setString. They threw, and Hibernate @Nationalized failed.
    @Override public void setNString(int i, String x) throws SQLException { setString(i, x); }
    @Override public void setNCharacterStream(int i, java.io.Reader r) throws SQLException { setString(i, readText(r, -1, "setNCharacterStream")); }
    @Override public void setNCharacterStream(int i, java.io.Reader r, long n) throws SQLException { setString(i, readText(r, n, "setNCharacterStream")); }
    @Override public void setNClob(int i, java.io.Reader r) throws SQLException { setString(i, readText(r, -1, "setNClob")); }
    @Override public void setNClob(int i, java.io.Reader r, long n) throws SQLException { setString(i, readText(r, n, "setNClob")); }
    @Override public void setNClob(int i, java.sql.NClob x) throws SQLException {
        setString(i, x == null ? null : readText(x.getCharacterStream(), x.length(), "setNClob"));
    }

    /**
     * #479: the text of a reader; n &lt; 0 reads to the end, else exactly n
     * characters. A reader that ends early is an error, never a short value.
     * NPS holds at most 64000 bytes in a character column; the server refuses
     * a longer value.
     */
    static String readText(java.io.Reader r, long n, String method) throws SQLException {
        if (r == null) return null;
        if (n > Integer.MAX_VALUE - 8) throw new SQLException(method + ": length " + n + " is too large", "22001");
        StringBuilder b = new StringBuilder(n < 0 ? 256 : (int) Math.min(n, 65536));
        char[] buf = new char[8192];
        try {
            while (n < 0 || b.length() < n) {
                int want = n < 0 ? buf.length : (int) Math.min(buf.length, n - b.length());
                int got = r.read(buf, 0, want);
                if (got < 0) break;
                b.append(buf, 0, got);
            }
        } catch (java.io.IOException e) {
            throw new SQLException(method + ": the reader failed: " + e.getMessage(), "HY000", e);
        }
        if (n >= 0 && b.length() < n)
            throw new SQLException(method + ": the reader ended after " + b.length() + " of " + n + " characters", "22023");
        return b.toString();
    }
    /** #331: the bytes go as a hex literal x'..' (see {@link #literal}); the array is copied at bind time. */
    @Override public void setBytes(int i, byte[] x) throws SQLException {
        // #354: NPS holds at most 64000 bytes in a VARBINARY or ST_GEOMETRY.
        // A longer value failed on the server with an error that echoed the
        // whole hex literal (128 KB of text). Refuse it here with a short message.
        if (x != null && x.length > MAX_BINARY)
            throw new SQLDataException("setBytes: the value has " + x.length + " bytes; NPS VARBINARY holds at most "
                + MAX_BINARY + " bytes", "22001");
        set(i, x == null ? null : x.clone());
    }
    // #403: streams and LOBs bind as their whole value (NPS has no LOB type;
    // the statement text carries every value). A length reads that many
    // characters or bytes; a shorter stream is an error, never a short value.
    @Override public void setCharacterStream(int i, java.io.Reader r) throws SQLException { setString(i, Lobs.read(r, -1)); }
    @Override public void setCharacterStream(int i, java.io.Reader r, int len) throws SQLException { setString(i, Lobs.read(r, len)); }
    @Override public void setCharacterStream(int i, java.io.Reader r, long len) throws SQLException { setString(i, Lobs.read(r, len)); }
    @Override public void setBinaryStream(int i, java.io.InputStream in) throws SQLException { setBytes(i, Lobs.read(in, -1)); }
    @Override public void setBinaryStream(int i, java.io.InputStream in, int len) throws SQLException { setBytes(i, Lobs.read(in, len)); }
    @Override public void setBinaryStream(int i, java.io.InputStream in, long len) throws SQLException { setBytes(i, Lobs.read(in, len)); }
    @Override public void setClob(int i, Clob x) throws SQLException {
        setString(i, x == null ? null : x.getSubString(1, (int) Math.min(Integer.MAX_VALUE, x.length())));
    }
    @Override public void setClob(int i, java.io.Reader r) throws SQLException { setString(i, Lobs.read(r, -1)); }
    @Override public void setClob(int i, java.io.Reader r, long len) throws SQLException { setString(i, Lobs.read(r, len)); }
    @Override public void setBlob(int i, Blob x) throws SQLException {
        setBytes(i, x == null ? null : x.getBytes(1, (int) Math.min(Integer.MAX_VALUE, x.length())));
    }
    @Override public void setBlob(int i, java.io.InputStream in) throws SQLException { setBytes(i, Lobs.read(in, -1)); }
    @Override public void setBlob(int i, java.io.InputStream in, long len) throws SQLException { setBytes(i, Lobs.read(in, len)); }

    /** #354: the largest VARBINARY of NPS (measured: 64000 bytes go in on NPS 7.2 and 11.2, 64001 fail). */
    static final int MAX_BINARY = 64000;
    @Override public void setDate(int i, Date x) throws SQLException { set(i, x); }
    @Override public void setTime(int i, Time x) throws SQLException { set(i, x); }
    @Override public void setTimestamp(int i, Timestamp x) throws SQLException { set(i, x); }
    /** #359: x is sent with its fields in the zone of cal (JDBC). literal()
     *  prints the fields in the JVM default zone, so the value moves by the
     *  difference of the two zones first. A null cal is the default zone. */
    @Override public void setDate(int i, Date x, java.util.Calendar cal) throws SQLException {
        set(i, x == null ? null : new Date(Temporal.rezone(x.getTime(), cal)));
    }
    @Override public void setTime(int i, Time x, java.util.Calendar cal) throws SQLException {
        set(i, x == null ? null : new Time(Temporal.rezone(x.getTime(), cal)));
    }
    @Override public void setTimestamp(int i, Timestamp x, java.util.Calendar cal) throws SQLException {
        if (x == null) { set(i, null); return; }
        Timestamp t = new Timestamp(Temporal.rezone(x.getTime(), cal));
        t.setNanos(x.getNanos());
        set(i, t);
    }
    /** #358: a java.time value binds as its SQL type (JDBC 4.2), not as its
     *  toString text ("2024-06-01T12:00" was sent as VARCHAR). */
    @Override public void setObject(int i, Object x) throws SQLException {
        if (x instanceof java.time.LocalDateTime) x = Temporal.timestamp((java.time.LocalDateTime) x);
        else if (x instanceof java.time.LocalDate) x = Temporal.date((java.time.LocalDate) x);
        // #685: a LocalTime stays a LocalTime, so literal() sends its
        // microseconds. java.sql.Time holds only milliseconds.
        // An OffsetTime goes as time + numeric offset; its toString ("10:00Z")
        // was refused by the server.
        // #359: a value with a zone is an instant. NPS TIMESTAMP has no zone,
        // so the instant goes as the JVM default-zone fields, the same as
        // setTimestamp(Timestamp.from(instant)); getTimestamp reads it back as
        // the same instant. Its toString ("2024-06-01T12:00Z") was refused.
        else if (x instanceof java.time.Instant || x instanceof java.time.OffsetDateTime || x instanceof java.time.ZonedDateTime)
            x = toTimestamp(x);
        set(i, x);
    }
    /** #358: JDBC says the driver converts x to targetSqlType. Before, the
     *  type was dropped, so setObject("42", INTEGER) sent the text '42'. */
    @Override public void setObject(int i, Object x, int targetSqlType) throws SQLException {
        set(i, convert(x, targetSqlType, -1));
    }
    @Override public void setObject(int i, Object x, int targetSqlType, int scaleOrLength) throws SQLException {
        set(i, convert(x, targetSqlType, scaleOrLength));
    }

    /**
     * #358: x as a Java value of targetSqlType, which literal() then renders.
     * Only typed values come out (Number, Boolean, java.sql date types,
     * byte[], String), so the #268 and #46 literal rules still apply. A value
     * that does not convert fails with 22018 (22007 for a date or time); it
     * is never sent as text in place of the asked type.
     */
    static Object convert(Object x, int type, int scale) throws SQLException {
        if (x == null) return null;
        try {
            switch (type) {
                case Types.TIME_WITH_TIMEZONE:
                    return toOffsetTime(x);
                case Types.TIMESTAMP_WITH_TIMEZONE:
                    // #685: NPS TIMESTAMP has no zone; the instant goes as the
                    // JVM default-zone fields, as setObject(i, OffsetDateTime).
                    return toTimestamp(x);
                case Types.TINYINT: case Types.SMALLINT: case Types.INTEGER: case Types.BIGINT: {
                    if (x instanceof Boolean) return ((Boolean) x) ? 1L : 0L;
                    BigDecimal b = x instanceof BigDecimal ? (BigDecimal) x : new BigDecimal(x.toString().trim());
                    return b.toBigIntegerExact();   // a fraction throws ArithmeticException
                }
                case Types.DECIMAL: case Types.NUMERIC: {
                    BigDecimal b = x instanceof Boolean ? (((Boolean) x) ? BigDecimal.ONE : BigDecimal.ZERO)
                        : x instanceof BigDecimal ? (BigDecimal) x : new BigDecimal(x.toString().trim());
                    return scale >= 0 ? b.setScale(scale, java.math.RoundingMode.HALF_UP) : b;
                }
                case Types.FLOAT: case Types.DOUBLE:
                    return x instanceof Number ? ((Number) x).doubleValue() : Double.parseDouble(x.toString().trim());
                case Types.REAL:
                    return x instanceof Number ? ((Number) x).floatValue() : Float.parseFloat(x.toString().trim());
                case Types.BIT: case Types.BOOLEAN: {
                    if (x instanceof Boolean) return x;
                    if (x instanceof Number) return ((Number) x).doubleValue() != 0;
                    String t = x.toString().trim().toLowerCase(java.util.Locale.ROOT);
                    if (t.equals("true") || t.equals("1") || t.equals("t") || t.equals("yes")) return Boolean.TRUE;
                    if (t.equals("false") || t.equals("0") || t.equals("f") || t.equals("no")) return Boolean.FALSE;
                    throw new IllegalArgumentException("not a boolean");
                }
                case Types.CHAR: case Types.VARCHAR: case Types.LONGVARCHAR:
                case Types.NCHAR: case Types.NVARCHAR: case Types.LONGNVARCHAR:
                    return x instanceof byte[] ? new String((byte[]) x, java.nio.charset.StandardCharsets.UTF_8) : x.toString();
                case Types.DATE:
                    return toDate(x);
                case Types.TIME:
                    return toTimeValue(x);
                case Types.TIMESTAMP:
                    return toTimestamp(x);
                case Types.BINARY: case Types.VARBINARY: case Types.LONGVARBINARY:
                    if (x instanceof byte[]) return ((byte[]) x).clone();
                    throw new IllegalArgumentException("not a byte array");
                case Types.NULL:
                    return null;
                case Types.OTHER: case Types.JAVA_OBJECT:
                    return x;   // no conversion asked: bind as setObject(i, x)
                default:
                    throw new SQLFeatureNotSupportedException("setObject: target SQL type " + type + " is not supported", "0A000");
            }
        } catch (SQLException e) {
            throw e;
        } catch (RuntimeException e) {
            boolean dt = type == Types.DATE || type == Types.TIME || type == Types.TIMESTAMP
                || type == Types.TIME_WITH_TIMEZONE || type == Types.TIMESTAMP_WITH_TIMEZONE;
            throw new SQLException("setObject: a " + x.getClass().getSimpleName() + " does not convert to "
                + jdbcTypeName(type), dt ? "22007" : "22018", e);
        }
    }

    private static String jdbcTypeName(int type) {
        for (java.lang.reflect.Field f : Types.class.getFields())
            try { if (f.getInt(null) == type) return f.getName(); } catch (IllegalAccessException ignore) { }
        return "SQL type " + type;
    }

    private static Date toDate(Object x) {
        if (x instanceof Date) return (Date) x;
        if (x instanceof java.time.LocalDate) return Temporal.date((java.time.LocalDate) x);
        if (x instanceof java.time.LocalDateTime) return Temporal.date(((java.time.LocalDateTime) x).toLocalDate());
        if (x instanceof Timestamp) return Date.valueOf(((Timestamp) x).toLocalDateTime().toLocalDate());
        return Date.valueOf(x.toString().trim());
    }

    /** #685: a TIME value as Time or LocalTime; a LocalTime keeps its microseconds. */
    private static Object toTimeValue(Object x) {
        if (x instanceof Time) return x;
        if (x instanceof java.time.LocalTime) return x;
        if (x instanceof java.time.LocalDateTime) return ((java.time.LocalDateTime) x).toLocalTime();
        if (x instanceof Timestamp) return ((Timestamp) x).toLocalDateTime().toLocalTime();
        if (x instanceof java.time.OffsetTime) return ((java.time.OffsetTime) x).toLocalTime();
        return java.time.LocalTime.parse(x.toString().trim());
    }

    /** #685: a TIME WITH TIME ZONE value. */
    private static java.time.OffsetTime toOffsetTime(Object x) {
        if (x instanceof java.time.OffsetTime) return (java.time.OffsetTime) x;
        if (x instanceof java.time.OffsetDateTime) return ((java.time.OffsetDateTime) x).toOffsetTime();
        if (x instanceof java.time.ZonedDateTime) return ((java.time.ZonedDateTime) x).toOffsetDateTime().toOffsetTime();
        return java.time.OffsetTime.parse(x.toString().trim());
    }

    /**
     * #685: HH:mm:ss with the fraction in microseconds, rounded half to even
     * as NPS does for TIMESTAMP (#405); trailing zeros dropped. Locale.ROOT
     * digits (#474).
     */
    static String timeText(java.time.LocalTime t) {
        long micros = t.getNano() / 1000, rest = t.getNano() % 1000;
        if (rest > 500 || (rest == 500 && (micros & 1) == 1)) micros++;
        if (micros == 1_000_000) { t = t.withNano(0).plusSeconds(1); micros = 0; }
        String s = String.format(java.util.Locale.ROOT, "%02d:%02d:%02d", t.getHour(), t.getMinute(), t.getSecond());
        if (micros == 0) return s;
        String f = String.format(java.util.Locale.ROOT, "%06d", micros);
        int end = f.length();
        while (f.charAt(end - 1) == '0') end--;
        return s + "." + f.substring(0, end);
    }

    /** #685: the offset as +HH:MM (or +HH:MM:SS), never "Z", which NPS refuses. */
    static String offsetText(java.time.ZoneOffset o) {
        int sec = o.getTotalSeconds(), a = Math.abs(sec);
        String s = String.format(java.util.Locale.ROOT, "%s%02d:%02d", sec < 0 ? "-" : "+", a / 3600, a / 60 % 60);
        return a % 60 == 0 ? s : s + String.format(java.util.Locale.ROOT, ":%02d", a % 60);
    }

    /**
     * #405: NPS TIMESTAMP keeps microseconds and rounds a longer fraction half to
     * even (measured: .1234565 gives .123456, .1234575 gives .123458, on NPS 7.2
     * and 11.2). The driver applies that same rule here, so the stored value does
     * not depend on how the server parses a 9-digit fraction. A carry (.9999995)
     * moves into the next second, as it does on the server.
     */
    static String timestampText(Timestamp t) {
        int nanos = t.getNanos();
        if (nanos % 1000 == 0) return t.toString();
        long micros = nanos / 1000, rest = nanos % 1000;
        if (rest > 500 || (rest == 500 && (micros & 1) == 1)) micros++;
        java.time.LocalDateTime base = t.toLocalDateTime().withNano(0);
        if (micros == 1_000_000) { base = base.plusSeconds(1); micros = 0; }
        return Timestamp.valueOf(base.withNano((int) (micros * 1000))).toString();
    }

    private static Timestamp toTimestamp(Object x) {
        if (x instanceof Timestamp) return (Timestamp) x;
        if (x instanceof java.time.LocalDateTime) return Temporal.timestamp((java.time.LocalDateTime) x);
        if (x instanceof java.time.LocalDate) return Temporal.timestamp(((java.time.LocalDate) x).atStartOfDay());
        if (x instanceof java.time.Instant) return Timestamp.from((java.time.Instant) x);
        if (x instanceof java.time.OffsetDateTime) return Timestamp.from(((java.time.OffsetDateTime) x).toInstant());
        if (x instanceof java.time.ZonedDateTime) return Timestamp.from(((java.time.ZonedDateTime) x).toInstant());
        if (x instanceof Date) return Timestamp.valueOf(((Date) x).toLocalDate().atStartOfDay());
        String t = x.toString().trim();
        return t.length() == 10 ? Timestamp.valueOf(t + " 00:00:00") : Timestamp.valueOf(t.replace('T', ' '));
    }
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
        if (v instanceof Double) return doubleLiteral(Double.toString((Double) v));
        if (v instanceof Float) {
            float f = (Float) v;
            // The shortest float text can read back wrong as float4 at the
            // edges (3.4028235E38 is above FLT_MAX), so a float that cannot
            // stay bare goes as the exact double of the float; its
            // conversion to REAL is exact. A REAL denormal goes the same way:
            // NPS refuses every SQL text form of it for REAL (measured
            // "underflow"), and a DOUBLE PRECISION column keeps it exactly.
            String s = Float.toString(f);
            return floatIsBare(f) ? " " + s : " CAST('" + Double.toString((double) f) + "' AS DOUBLE PRECISION)";
        }
        // #268: BigDecimal keeps toString. Measured on NPS 11.2: the E form
        // (1E+3, 1.2345678901234567890123E-7) reads back exactly as NUMERIC.
        if (v instanceof Number) return " " + v;
        if (v instanceof Boolean) return v.toString();
        // #359: Date.toString and Timestamp.toString have no era, so a BC
        // value printed a wrong AD year. Temporal prints "... BC" for it.
        if (v instanceof Date) return "DATE '" + Temporal.dateText((Date) v) + "'";
        // #358: Time.toString() has no fraction, so 10:11:12.345 was sent as
        // 10:11:12. java.sql.Time holds milliseconds; send them.
        // #474: every String.format of a value uses Locale.ROOT. The default
        // locale wrote Arabic-Indic or Thai digits (ar-SA, th-TH), and NPS
        // refused the literal ("Bad time external representation").
        if (v instanceof Time) {
            int ms = (int) Math.floorMod(((Time) v).getTime(), 1000L);
            return "TIME '" + v + (ms != 0 ? String.format(java.util.Locale.ROOT, ".%03d", ms) : "") + "'";
        }
        if (v instanceof java.time.LocalTime) return "TIME '" + timeText((java.time.LocalTime) v) + "'";
        if (v instanceof java.time.OffsetTime) {
            java.time.OffsetTime ot = (java.time.OffsetTime) v;
            return "'" + timeText(ot.toLocalTime()) + offsetText(ot.getOffset()) + "'";
        }
        if (v instanceof Timestamp) return "TIMESTAMP '" + escape(Temporal.isBc((Timestamp) v)
            ? Temporal.timestampText((Timestamp) v) : timestampText((Timestamp) v)) + "'";
        // #331: a byte[] is binary, not text. Before, it fell through to
        // toString() ("[B@1a2b3c"), which stored the array's identity text, not
        // its bytes. NPS reads x'..' as binary (measured on NPS 7.2 and 11.2).
        // The text holds only [0-9a-f], so no quote can break out of it.
        if (v instanceof byte[]) {
            byte[] b = (byte[]) v;
            StringBuilder sb = new StringBuilder(b.length * 2 + 3).append("x'");
            for (byte x : b) sb.append(Character.forDigit((x >> 4) & 15, 16)).append(Character.forDigit(x & 15, 16));
            return sb.append('\'').toString();
        }
        // Everything else is treated as text: single-quote and double any quote.
        return "'" + escape(v.toString()) + "'";
    }

    /**
     * #268: NPS reads a bare number as a NUMERIC constant first, and refuses
     * one with more than 38 digits in its plain form ("make_const: numeric
     * value out of range", measured on NPS 11.2 for Double.MAX_VALUE and for
     * 1.2345678901234567E-30). Such a double goes as a cast of its exact
     * text, which NPS reads as float8 and stores bit for bit. A value that
     * fits keeps the bare form, so its meaning in NUMERIC context and the
     * #184 fast path stay the same. The text is digits, '.', 'E' and a sign
     * only (Double.toString), so the quotes need no escape.
     */
    private static String doubleLiteral(String s) {
        // N8: the cast form gets the leading blank of the bare form too.
        // #358: every double now goes as the cast. NPS types a bare 1.0 as
        // NUMERIC, so "SELECT ? / 3" with setDouble(1.0) gave NUMERIC
        // 0.333333, not DOUBLE PRECISION. The cast keeps the #268 exact text.
        return " CAST('" + s + "' AS DOUBLE PRECISION)";
    }

    /** #268: a float that the loop sends as its bare shortest text (else as its exact double). */
    static boolean floatIsBare(float f) {
        boolean denormal = f != 0f && Math.abs(f) < Float.MIN_NORMAL;
        return !denormal && fitsNumericConstant(Float.toString(f));
    }

    /**
     * S3 (review of #278): the number text that the loop sends for a float,
     * so the #184 fast path stores the same value in a DOUBLE PRECISION column.
     */
    static String floatNumberText(float f) {
        return floatIsBare(f) ? Float.toString(f) : Double.toString((double) f);
    }

    /** #268: the plain form of the number text has at most 38 digits (integer digits plus scale). */
    static boolean fitsNumericConstant(String s) {
        BigDecimal b = new BigDecimal(s);
        int scale = Math.max(b.scale(), 0);
        int intDigits = Math.max(b.precision() - b.scale(), 0);
        return scale + intDigits <= 38;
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
            throw new SQLException("parameter value contains a NUL byte, which would truncate the query on the wire", "22021");
        }
        return s.replace("'", "''");
    }

    /** Substitute bound parameters for real '?' placeholders (see {@link #scanPlaceholders}). */
    private void checkBound() throws SQLException {
        for (int k = 0; k < bound.length; k++)
            if (!bound[k]) throw new SQLException("parameter " + callerIndex(k + 1) + " is not set; set it"
                + " (setNull for NULL) before the statement runs; nothing was sent to the server", "07001");
    }

    String render() throws SQLException {
        // #183: JDBC requires an error for a parameter that is not set; it was sent as NULL.
        checkBound();
        StringBuilder out = new StringBuilder(sql.length() + 32);
        final int[] st = {0, 0};   // [0] = next parameter, [1] = start of pending verbatim text
        scanPlaceholders(sql, i -> {
            if (st[0] >= params.length) throw new SQLException("Too few parameters bound", "07001");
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
    /**
     * #404: the column data of the current result, or null before an execute. The
     * driver cannot know the columns of a statement it has not run, and JDBC
     * allows null for that. It threw before, and tools (Spring, DBeaver) handle null.
     */
    @Override public ResultSetMetaData getMetaData() throws SQLException {
        checkOpen();
        ResultSet rs = getResultSet();
        return rs == null ? null : rs.getMetaData();
    }
    @Override public ResultSet executeQuery() throws SQLException { return executeQueryText(rendered()); }
    @Override public int executeUpdate() throws SQLException { return executeUpdateText(rendered()); }
    // #402: JDBC says these throw on a PreparedStatement. They ran the other SQL
    // text (the prepared text stayed unused), which is a silent wrong result.
    @Override public ResultSet executeQuery(String sql) throws SQLException { throw stringForm("executeQuery"); }
    @Override public int executeUpdate(String sql) throws SQLException { throw stringForm("executeUpdate"); }
    @Override public boolean execute(String sql) throws SQLException { throw stringForm("execute"); }
    private static SQLException stringForm(String name) {
        return new SQLException(name + "(String) is not allowed on a PreparedStatement; use " + name + "()", "55000");
    }
    @Override public long executeLargeUpdate() throws SQLException { return executeLargeUpdateText(rendered()); }   // #401, #598
    @Override public boolean execute() throws SQLException { return executeText(rendered()); }

    /** #138: add the current parameter set; it is rendered now, so a missing parameter fails here. */
    @Override public void addBatch() throws SQLException {
        checkOpen();
        if (fastShape == null) { addRenderedBatch(rendered()); return; }
        // A batch of N rows kept the SQL text of every row AND a copy of every row
        // AND later the load data: 3 copies. The SQL texts are only needed when the
        // batch ends below the threshold, or when the load cannot be used. So they
        // are kept for the first rows only, dropped at the threshold, and made again
        // from the row copies if the loop must run (see rerender).
        int n = fastRows.size() + 1, threshold = conn.batchLoadThreshold;
        if (n < threshold) addRenderedBatch(rendered());   // also checks the parameters, and gives the loop texts
        else {
            checkBound();
            validateValues();
            if (n == threshold) discardRenderedBatch();
        }
        // #184: copy now, as the loop renders now; a caller may reuse one Timestamp for every row.
        Object[] row = new Object[params.length];
        for (int k = 0; k < row.length; k++) row[k] = ExtBatch.snapshot(params[k]);
        // A value that cannot be copied (ExtBatch.NOT_FAST) cannot be rendered again later
        // either, so the loop text of that row is kept now.
        for (Object o : row)
            if (o == ExtBatch.NOT_FAST) { fastTexts.put(fastRows.size(), rendered()); break; }
        fastRows.add(row);
    }

    /**
     * The same value checks as render(), without keeping the text. A value that the
     * loop refuses (NaN, infinity, a NUL byte, ...) must fail in addBatch also for a
     * row past the threshold, else it would go into the load instead of failing.
     */
    private void validateValues() throws SQLException {
        try { for (Object o : params) literal(o); }
        catch (RuntimeException | LinkageError | OutOfMemoryError e) { throw internal(e); }
    }

    /** The loop texts of the rows again, for a batch whose texts addBatch dropped. */
    private void rerender(java.util.List<Object[]> rows) throws SQLException {
        Object[] keepParams = params; boolean[] keepBound = bound;
        discardRenderedBatch();
        try {
            int idx = 0;
            for (Object[] row : rows) {
                String kept = fastTexts.get(idx++);
                if (kept != null) { addRenderedBatch(kept); continue; }
                params = row.clone();
                bound = new boolean[row.length];
                java.util.Arrays.fill(bound, true);
                addRenderedBatch(rendered());
            }
        } catch (SQLException | RuntimeException e) {
            discardRenderedBatch();   // nothing ran: the batch ends empty, with the error
            throw e;
        } finally { params = keepParams; bound = keepBound; }
    }

    /** The #138 loop for the rows of a fast-path batch. */
    private int[] loop(java.util.List<Object[]> rows) throws SQLException {
        if (rows.size() >= conn.batchLoadThreshold) rerender(rows);
        return super.executeBatch();
    }

    @Override public void clearBatch() throws SQLException {
        super.clearBatch();
        fastRows.clear();
        fastTexts.clear();
    }

    @Override public int[] executeBatch() throws SQLException {
        if (fastShape == null) return super.executeBatch();   // #138 loop, unchanged
        try { return executeBatchFast(); }
        catch (RuntimeException | LinkageError | OutOfMemoryError e) { fastRows.clear(); discardRenderedBatch(); throw internal(e); }
        finally { clearStatusMessage(); }   // section 6: a batch has no one status
    }

    /**
     * #184: run the batch as one external-table load when every check
     * passes, else run the #138 loop. The loop runs when: the batch is
     * empty; the statement has no wire (a test connection); the transaction
     * already failed (the loop gives the same 25P02 as before); the catalog
     * read fails; the table, a column or a column type is not proven (see
     * ExtBatch.targets); or a value has no proven text (see ExtBatch.encode).
     */
    private int[] executeBatchFast() throws SQLException {
        checkOpen();
        java.util.List<Object[]> rows = new java.util.ArrayList<>(fastRows);
        fastRows.clear();
        try { return executeBatchRows(rows); } finally { fastTexts.clear(); }
    }

    private int[] executeBatchRows(java.util.List<Object[]> rows) throws SQLException {
        if (rows.isEmpty() || wireRef == null || conn.transactionFailed()) return loop(rows);
        // A small batch is not worth a catalog read and a load; the loop stays the
        // path there, so its behaviour does not change for ordinary callers.
        if (rows.size() < conn.batchLoadThreshold) return super.executeBatch();
        java.util.List<ExtBatch.Col> cols;
        try {
            cols = ExtBatch.targets(conn, fastShape);
        } catch (java.io.IOException | SQLException e) {
            SmartWireConnection.LOG.warning("batchExternalTable: the catalog read for " + fastShape.table
                + " failed, so the batch runs one INSERT per row: " + e.getMessage());
            return loop(rows);
        }
        if (cols == null) {
            SmartWireConnection.LOG.fine("batchExternalTable: " + fastShape.table + " is not a table with proven column types; one INSERT per row");
            return loop(rows);
        }
        ExtBatch.Encoded enc = ExtBatch.encode(cols, rows);
        if (enc.data == null) {
            SmartWireConnection.LOG.fine("batchExternalTable: one INSERT per row, because " + enc.reason);
            return loop(rows);
        }
        discardRenderedBatch();
        int n = rows.size();
        WireConnection.MemLoad load = new WireConnection.MemLoad(ExtBatch.token(), enc.data);
        int count;
        try {
            count = runLoad(ExtBatch.loadSql(fastShape, cols, load.token()), load);
        } catch (SQLException e) {
            String why = conn.isClosed()
                ? "the batch load of " + n + " rows failed and the connection is closed; whether the rows were loaded is not known"
                : "the batch load of " + n + " rows failed, none of the " + n + " rows was loaded (MAXERRORS 1)"
                  + (conn.inTransaction() ? "; the transaction is aborted, call rollback()" : "");
            String bad = ExtBatch.rejected(load.log());
            // #872: the server text of a failed load names no value; the reject log
            // does ("text field too long for column"). The loop path gives 22001 for
            // the same data, so a caller that branches on 22001 must see it here too.
            String state = e.getSQLState();
            if ((state == null || "HY000".equals(state)) && bad.contains("text field too long for column"))
                state = "22001";
            throw new BatchUpdateException(why + ": " + e.getMessage() + (bad.isEmpty() ? "" : "; rejected: " + bad),
                state, e.getErrorCode(), new int[0], e);
        }
        if (count != n || !load.served()) {
            // Never read as success. In a transaction, commit() must not keep it.
            conn.markTransactionFailed();
            throw new BatchUpdateException("the batch load of " + n + " rows reported " + count + " row(s)"
                + (load.served() ? "" : " and the server never asked for the rows")
                + (conn.getAutoCommit() ? "; in auto-commit mode the server committed what it loaded"
                    : "; the driver marked the transaction failed, call rollback()"), "HY000", 0, new int[0]);
        }
        ExtBatch.LOADS.incrementAndGet();
        int[] ones = new int[n];
        java.util.Arrays.fill(ones, 1);
        return ones;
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
