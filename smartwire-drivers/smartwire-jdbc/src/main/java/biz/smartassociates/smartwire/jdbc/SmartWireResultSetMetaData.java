package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.Wire;
import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.sql.ResultSetMetaData;
import java.sql.SQLException;
import java.sql.Types;

/**
 * Column metadata for a {@link SmartWireResultSet}, derived from the row
 * descriptor ('T' message) the server returned: one column name and one NPS
 * type OID per column. OIDs are mapped to {@link java.sql.Types} constants and
 * human-readable NPS type names.
 */
final class SmartWireResultSetMetaData implements ResultSetMetaData {

    private final WireConnection.Result result;

    /** Review M4: keeps only the column names and types, never the rows. */
    SmartWireResultSetMetaData(WireConnection.Result result) { this(result, null, null); }

    /** #506: the connection and SQL text find the source table, once, on first use. */
    private final SmartWireConnection conn;
    private final String sql;
    private ResultSource.Col[] source;
    private boolean sourceDone;

    /**
     * #544: OID 705 ("unknown") is a string literal or a NULL in a SELECT
     * with FROM. The row descriptor has no length, so the length is the
     * longest value of the rows (0 = not known, e.g. no rows).
     */
    static final int OID_UNKNOWN = 705;
    private final int[] unknownLength;

    SmartWireResultSetMetaData(WireConnection.Result result, SmartWireConnection conn, String sql) {
        int[] len = null;
        for (int i = 0; i < result.oids.length; i++) {
            if (result.oids[i] != OID_UNKNOWN) continue;
            if (len == null) len = new int[result.oids.length];
            for (String[] row : result.rows)
                if (row[i] != null) len[i] = Math.max(len[i], row[i].codePointCount(0, row[i].length()));
        }
        this.unknownLength = len;
        this.result = result.shape();
        this.conn = conn;
        this.sql = sql;
    }

    /** #506: the source column of c, or null when not known. */
    private synchronized ResultSource.Col src(int c) {
        if (!sourceDone) {
            sourceDone = true;
            source = ResultSource.lookup(conn, sql, result.colNames);
        }
        return source == null ? null : source[c - 1];
    }

    /**
     * #506: precision and display size of INTERVAL, the same number as the
     * PostgreSQL JDBC driver. 0 made a grid show an empty column.
     */
    static final int INTERVAL_SIZE = 49;

    int oid(int column) { return result.oids[column - 1]; }

    /**
     * #281: the declared modifier of column c without the server header
     * (see WireConnection.typmodHeaderOf), or -1 when the column has none or
     * the header of the session is not known.
     */
    private int mod(int c) {
        if (result.typmods == null || result.typmodHeader < 0) return -1;
        int m = result.typmods[c - 1];
        return m < 0 ? -1 : m - result.typmodHeader;
    }

    @Override public int getColumnCount() { return result.colNames.length; }
    @Override public String getColumnName(int c) { return result.colNames[c - 1]; }
    @Override public String getColumnLabel(int c) { return result.colNames[c - 1]; }

    /** Map an NPS type OID to the closest {@link java.sql.Types} constant. */
    @Override
    public int getColumnType(int c) {
        switch (oid(c)) {
            case 16: return Types.BOOLEAN;                 // bool
            case 21: return Types.SMALLINT;                // int2
            case 23: return Types.INTEGER;                 // int4
            case 20: return Types.BIGINT;                  // int8
            case 700: return Types.REAL;                   // float4
            case 701: return Types.DOUBLE;                 // float8
            case 1700: return Types.NUMERIC;               // numeric
            case 1082: return Types.DATE;                  // date
            case 1083: return Types.TIME;                  // time
            case 1114: return Types.TIMESTAMP;             // timestamp
            // #229: the OIDs NPS 7.2 and 11.2 really send (measured): a
            // TIMESTAMP column or cast comes as 1184, BYTEINT as 2500,
            // TIME WITH TIME ZONE as 1266, INTERVAL as 1186. They read as
            // OTHER/String before, so tools had no date editor or date sort.
            case 1184: return Types.TIMESTAMP;             // timestamp (NPS)
            case 2500: return Types.TINYINT;               // byteint
            case 1266: return Types.TIME_WITH_TIMEZONE;    // timetz
            case 1186: return Types.OTHER;                 // interval: JDBC has no interval type
            case 18: case 1042: return Types.CHAR;         // char/bpchar
            case 1043: return Types.VARCHAR;               // varchar
            // #544: the value is text (getObject gives a String); OTHER made Spark refuse the query.
            case OID_UNKNOWN: return Types.VARCHAR;
            case 2522: return Types.NCHAR;                 // nchar
            case 2530: return Types.NVARCHAR;              // nvarchar
            case 25: return Types.LONGVARCHAR;             // text
            case 2568: return Types.VARBINARY;             // varbinary (measured: NPS 7.2 and 11.2)
            // #792: ST_GEOMETRY is raw bytes: getObject gives byte[], and
            // getColumns already reports VARBINARY for it, so the two agree.
            case WireConnection.OID_GEOMETRY: return Types.VARBINARY;
            // #1044: JSON, JSONB and JSONPATH values are Unicode text, and
            // getObject gives a String. JDBC has no JSON type; OTHER made tools
            // (Spark, #544) refuse the column, so they report LONGNVARCHAR.
            case Wire.OID_JSON: case Wire.OID_JSONB: case Wire.OID_JSONPATH: return Types.LONGNVARCHAR;
            default: return Types.OTHER;
        }
    }

    /**
     * #506: the type name as DDL and getColumns TYPE_NAME write it (the base
     * name of the catalog FORMAT_TYPE, with no size). It was the internal
     * name (INT4, BPCHAR, FLOAT8), so a tool matched no getColumns or
     * getTypeInfo row and wrote DDL that NPS refuses.
     */
    @Override
    public String getColumnTypeName(int c) {
        switch (oid(c)) {
            case 16: return "BOOLEAN";
            case 21: return "SMALLINT";
            case 23: return "INTEGER";
            case 20: return "BIGINT";
            case 700: return "REAL";
            case 701: return "DOUBLE PRECISION";
            case 1700: return "NUMERIC";
            case 1082: return "DATE";
            case 1083: return "TIME";
            case 1114: case 1184: return "TIMESTAMP";
            case 2500: return "BYTEINT";
            case 1266: return "TIME WITH TIME ZONE";
            case 1186: return "INTERVAL";
            case 18: case 1042: return "CHARACTER";
            case 1043: case OID_UNKNOWN: return "CHARACTER VARYING";
            case 2522: return "NATIONAL CHARACTER";
            case 2530: return "NATIONAL CHARACTER VARYING";
            case 25: return "TEXT";
            case 2568: return "BINARY VARYING";
            case WireConnection.OID_GEOMETRY: return "ST_GEOMETRY";     // #792: the DDL name
            case Wire.OID_JSON: return "JSON";                          // #1044: the DDL names
            case Wire.OID_JSONB: return "JSONB";
            case Wire.OID_JSONPATH: return "JSONPATH";
            default: return "OTHER";
        }
    }

    @Override public String getColumnClassName(int c) {
        switch (getColumnType(c)) {
            case Types.BOOLEAN: return "java.lang.Boolean";
            case Types.TINYINT: case Types.SMALLINT: case Types.INTEGER: return "java.lang.Integer";
            case Types.BIGINT: return "java.lang.Long";
            case Types.REAL: return "java.lang.Float";
            case Types.DOUBLE: return "java.lang.Double";
            case Types.NUMERIC: return "java.math.BigDecimal";
            case Types.DATE: return "java.sql.Date";
            case Types.TIME: return "java.sql.Time";
            case Types.TIMESTAMP: return "java.sql.Timestamp";
            case Types.TIME_WITH_TIMEZONE: return "java.time.OffsetTime";   // JDBC 4.2
            case Types.VARBINARY: return "[B";                               // #331: byte[] (Class.getName form)
            default: return "java.lang.String";
        }
    }

    // Best-effort defaults: the row descriptor does not carry these.
    @Override public boolean isAutoIncrement(int c) { return false; }
    @Override public boolean isCaseSensitive(int c) { return true; }
    @Override public boolean isSearchable(int c) { return true; }
    @Override public boolean isCurrency(int c) { return false; }
    // #506: from the catalog when the source column is known (as getColumns NULLABLE).
    @Override public int isNullable(int c) {
        ResultSource.Col s = src(c);
        return s == null ? columnNullableUnknown : s.notNull ? columnNoNulls : columnNullable;
    }
    @Override public boolean isSigned(int c) { int t = getColumnType(c); return t == Types.TINYINT || t == Types.INTEGER || t == Types.SMALLINT || t == Types.BIGINT || t == Types.REAL || t == Types.DOUBLE || t == Types.NUMERIC; }
    @Override public String getSchemaName(int c) { ResultSource.Col s = src(c); return s == null ? "" : s.schema; }

    /**
     * #281: precision from the row descriptor. NUMERIC: the declared digits;
     * the character and binary types: the declared length; date and time
     * types: the length of the text form; the other numbers: their digits
     * (the same values as PostgreSQL JDBC). 0 means "not known": a NUMERIC
     * computed with no declared size, INTERVAL, TEXT, or a session without
     * a measured header. The row descriptor carries no NOT NULL flag, so
     * isNullable stays columnNullableUnknown.
     */
    @Override public int getPrecision(int c) {
        int m = mod(c);
        switch (oid(c)) {
            case 1700: return m < 0 ? 0 : (m >>> 16) & 0xFFFF;
            // #320: OID 18 is the single-byte "char" of the catalogs. It has no
            // length modifier (typmod -1) and always holds one byte, so the
            // precision is 1, not 0 ("not known"). The other character types
            // with no modifier stay 0: their length is really not known.
            case 18: return m < 0 ? 1 : m;
            case 1042: case 1043: case 2522: case 2530: case 2568: return Math.max(m, 0);
            case 2500: return 3;
            case 21: return 5;
            case 23: return 10;
            case 20: return 19;
            // #506: the same digits as getColumns COLUMN_SIZE and getTypeInfo PRECISION.
            case 700: return 7;
            case 701: return 15;
            case 1186: return INTERVAL_SIZE;
            case OID_UNKNOWN: return unknownLength == null ? 0 : unknownLength[c - 1];
            case 16: return 1;
            case 1082: return 10;                            // yyyy-mm-dd
            case 1083: return 15;                            // hh:mm:ss.ffffff
            case 1266: return 21;                            // hh:mm:ss.ffffff+hh:mm
            case 1114: case 1184: return 26;                 // yyyy-mm-dd hh:mm:ss.ffffff
            default: return 0;
        }
    }

    /** #281: NUMERIC: the declared scale; time types: 6 (microseconds); else 0. */
    @Override public int getScale(int c) {
        switch (oid(c)) {
            case 1700: { int m = mod(c); return m < 0 ? 0 : m & 0xFFFF; }
            case 1083: case 1266: case 1114: case 1184: return 6;
            default: return 0;
        }
    }

    // #320: VARBINARY needs no special display size. Measured live on NPS 7.2
    // and 11.2 (2026-12-08): the server sends the raw bytes, one text byte for
    // each data byte (2 bytes came back as 2 characters, not as 4 hex digits).
    // So the display size of VARBINARY(n) is n, the same as its precision.
    /** #281: the most characters of the text form; 0 when not known. */
    @Override public int getColumnDisplaySize(int c) {
        switch (oid(c)) {
            case 1700: {
                int p = getPrecision(c), s = getScale(c);
                return p == 0 ? 0 : p + 1 + (s > 0 ? 1 : 0);   // sign, digits, decimal point
            }
            case 2500: case 21: case 23: case 20: return getPrecision(c) + 1;   // sign
            case 700: return 15;
            case 701: return 25;
            default: return getPrecision(c);
        }
    }
    // #506: a column of a plain table named by the SQL text is writable; any
    // other column (an expression, a view, an unknown source) stays read-only.
    @Override public String getTableName(int c) { ResultSource.Col s = src(c); return s == null ? "" : s.table; }
    @Override public String getCatalogName(int c) { ResultSource.Col s = src(c); return s == null ? "" : s.catalog; }
    @Override public boolean isReadOnly(int c) { return !isWritable(c); }
    @Override public boolean isWritable(int c) { ResultSource.Col s = src(c); return s != null && s.writable; }
    @Override public boolean isDefinitelyWritable(int c) { return false; }

    @Override public <T> T unwrap(Class<T> iface) throws SQLException {
        if (iface.isInstance(this)) return iface.cast(this);
        throw new SQLException("Not a wrapper for " + iface);
    }
    @Override public boolean isWrapperFor(Class<?> iface) { return iface.isInstance(this); }
}
