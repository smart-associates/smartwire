package biz.smartassociates.smartwire.jdbc;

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
    SmartWireResultSetMetaData(WireConnection.Result result) { this.result = result.shape(); }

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
            case 2522: return Types.NCHAR;                 // nchar
            case 2530: return Types.NVARCHAR;              // nvarchar
            case 25: return Types.LONGVARCHAR;             // text
            case 2568: return Types.VARBINARY;             // varbinary (measured: NPS 7.2 and 11.2)
            default: return Types.OTHER;
        }
    }

    /** Human-readable NPS type name for the column. */
    @Override
    public String getColumnTypeName(int c) {
        switch (oid(c)) {
            case 16: return "BOOL";
            case 21: return "INT2";
            case 23: return "INT4";
            case 20: return "INT8";
            case 700: return "FLOAT4";
            case 701: return "FLOAT8";
            case 1700: return "NUMERIC";
            case 1082: return "DATE";
            case 1083: return "TIME";
            case 1114: case 1184: return "TIMESTAMP";
            case 2500: return "BYTEINT";
            case 1266: return "TIMETZ";
            case 1186: return "INTERVAL";
            case 18: return "CHAR";
            case 1042: return "BPCHAR";
            case 1043: return "VARCHAR";
            case 2522: return "NCHAR";
            case 2530: return "NVARCHAR";
            case 25: return "TEXT";
            case 2568: return "VARBINARY";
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
    @Override public int isNullable(int c) { return columnNullableUnknown; }
    @Override public boolean isSigned(int c) { int t = getColumnType(c); return t == Types.TINYINT || t == Types.INTEGER || t == Types.SMALLINT || t == Types.BIGINT || t == Types.REAL || t == Types.DOUBLE || t == Types.NUMERIC; }
    @Override public String getSchemaName(int c) { return ""; }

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
            case 700: return 8;
            case 701: return 17;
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
    @Override public String getTableName(int c) { return ""; }
    @Override public String getCatalogName(int c) { return ""; }
    @Override public boolean isReadOnly(int c) { return true; }
    @Override public boolean isWritable(int c) { return false; }
    @Override public boolean isDefinitelyWritable(int c) { return false; }

    @Override public <T> T unwrap(Class<T> iface) throws SQLException {
        if (iface.isInstance(this)) return iface.cast(this);
        throw new SQLException("Not a wrapper for " + iface);
    }
    @Override public boolean isWrapperFor(Class<?> iface) { return iface.isInstance(this); }
}
