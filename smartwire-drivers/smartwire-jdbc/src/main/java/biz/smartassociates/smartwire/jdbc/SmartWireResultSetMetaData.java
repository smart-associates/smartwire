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
    SmartWireResultSetMetaData(WireConnection.Result result) { this.result = new WireConnection.Result(result.colNames, result.oids); }

    int oid(int column) { return result.oids[column - 1]; }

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
            default: return "java.lang.String";
        }
    }

    // Best-effort defaults — the wire row descriptor does not carry these.
    @Override public boolean isAutoIncrement(int c) { return false; }
    @Override public boolean isCaseSensitive(int c) { return true; }
    @Override public boolean isSearchable(int c) { return true; }
    @Override public boolean isCurrency(int c) { return false; }
    @Override public int isNullable(int c) { return columnNullableUnknown; }
    @Override public boolean isSigned(int c) { int t = getColumnType(c); return t == Types.TINYINT || t == Types.INTEGER || t == Types.SMALLINT || t == Types.BIGINT || t == Types.REAL || t == Types.DOUBLE || t == Types.NUMERIC; }
    @Override public int getColumnDisplaySize(int c) { return 0; }
    @Override public String getSchemaName(int c) { return ""; }
    @Override public int getPrecision(int c) { return 0; }
    @Override public int getScale(int c) { return 0; }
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
