package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;
import java.sql.CallableStatement;
import java.sql.SQLException;
import java.sql.SQLFeatureNotSupportedException;

/**
 * Base for {@link SmartWireCallableStatement} (#137): inherits the full
 * {@link SmartWirePreparedStatement} behaviour and implements every
 * {@link CallableStatement}-specific method as an honest "not supported"
 * throw. Named-parameter methods throw a message that says why: NPS
 * procedures take positional arguments only. The concrete subclass
 * overrides the return-value methods it supports. Generated mechanically
 * from the JDBC interface by reflection, so it stays complete.
 */
abstract class UnsupportedCallableStatement extends SmartWirePreparedStatement implements CallableStatement {
    UnsupportedCallableStatement(SmartWireConnection c, WireConnection wire, String sql) throws SQLException {
        super(c, wire, sql);
    }

    static SQLFeatureNotSupportedException named(String what) {
        return new SQLFeatureNotSupportedException("netezza-jdbc: " + what
            + "(String parameterName, ...) not supported: NPS procedures take positional arguments only;"
            + " use the int parameterIndex form");
    }

    @Override public <T> T getObject(java.lang.String p1, java.lang.Class<T> p2) throws java.sql.SQLException { throw named("getObject"); }
    @Override public boolean getBoolean(java.lang.String p1) throws java.sql.SQLException { throw named("getBoolean"); }
    @Override public byte getByte(java.lang.String p1) throws java.sql.SQLException { throw named("getByte"); }
    @Override public byte[] getBytes(java.lang.String p1) throws java.sql.SQLException { throw named("getBytes"); }
    @Override public double getDouble(java.lang.String p1) throws java.sql.SQLException { throw named("getDouble"); }
    @Override public float getFloat(java.lang.String p1) throws java.sql.SQLException { throw named("getFloat"); }
    @Override public int getInt(java.lang.String p1) throws java.sql.SQLException { throw named("getInt"); }
    @Override public java.io.Reader getCharacterStream(java.lang.String p1) throws java.sql.SQLException { throw named("getCharacterStream"); }
    @Override public java.io.Reader getNCharacterStream(java.lang.String p1) throws java.sql.SQLException { throw named("getNCharacterStream"); }
    @Override public java.lang.Object getObject(java.lang.String p1) throws java.sql.SQLException { throw named("getObject"); }
    @Override public java.lang.Object getObject(java.lang.String p1, java.util.Map<java.lang.String, java.lang.Class<?>> p2) throws java.sql.SQLException { throw named("getObject"); }
    @Override public java.lang.String getNString(java.lang.String p1) throws java.sql.SQLException { throw named("getNString"); }
    @Override public java.lang.String getString(java.lang.String p1) throws java.sql.SQLException { throw named("getString"); }
    @Override public java.math.BigDecimal getBigDecimal(java.lang.String p1) throws java.sql.SQLException { throw named("getBigDecimal"); }
    @Override public java.net.URL getURL(java.lang.String p1) throws java.sql.SQLException { throw named("getURL"); }
    @Override public java.sql.Array getArray(java.lang.String p1) throws java.sql.SQLException { throw named("getArray"); }
    @Override public java.sql.Blob getBlob(java.lang.String p1) throws java.sql.SQLException { throw named("getBlob"); }
    @Override public java.sql.Clob getClob(java.lang.String p1) throws java.sql.SQLException { throw named("getClob"); }
    @Override public java.sql.Date getDate(java.lang.String p1) throws java.sql.SQLException { throw named("getDate"); }
    @Override public java.sql.Date getDate(java.lang.String p1, java.util.Calendar p2) throws java.sql.SQLException { throw named("getDate"); }
    @Override public java.sql.NClob getNClob(java.lang.String p1) throws java.sql.SQLException { throw named("getNClob"); }
    @Override public java.sql.Ref getRef(java.lang.String p1) throws java.sql.SQLException { throw named("getRef"); }
    @Override public java.sql.RowId getRowId(java.lang.String p1) throws java.sql.SQLException { throw named("getRowId"); }
    @Override public java.sql.SQLXML getSQLXML(java.lang.String p1) throws java.sql.SQLException { throw named("getSQLXML"); }
    @Override public java.sql.Time getTime(java.lang.String p1) throws java.sql.SQLException { throw named("getTime"); }
    @Override public java.sql.Time getTime(java.lang.String p1, java.util.Calendar p2) throws java.sql.SQLException { throw named("getTime"); }
    @Override public java.sql.Timestamp getTimestamp(java.lang.String p1) throws java.sql.SQLException { throw named("getTimestamp"); }
    @Override public java.sql.Timestamp getTimestamp(java.lang.String p1, java.util.Calendar p2) throws java.sql.SQLException { throw named("getTimestamp"); }
    @Override public long getLong(java.lang.String p1) throws java.sql.SQLException { throw named("getLong"); }
    @Override public short getShort(java.lang.String p1) throws java.sql.SQLException { throw named("getShort"); }
    @Override public void registerOutParameter(java.lang.String p1, int p2) throws java.sql.SQLException { throw named("registerOutParameter"); }
    @Override public void registerOutParameter(java.lang.String p1, int p2, int p3) throws java.sql.SQLException { throw named("registerOutParameter"); }
    @Override public void registerOutParameter(java.lang.String p1, int p2, java.lang.String p3) throws java.sql.SQLException { throw named("registerOutParameter"); }
    @Override public void setAsciiStream(java.lang.String p1, java.io.InputStream p2) throws java.sql.SQLException { throw named("setAsciiStream"); }
    @Override public void setAsciiStream(java.lang.String p1, java.io.InputStream p2, int p3) throws java.sql.SQLException { throw named("setAsciiStream"); }
    @Override public void setAsciiStream(java.lang.String p1, java.io.InputStream p2, long p3) throws java.sql.SQLException { throw named("setAsciiStream"); }
    @Override public void setBigDecimal(java.lang.String p1, java.math.BigDecimal p2) throws java.sql.SQLException { throw named("setBigDecimal"); }
    @Override public void setBinaryStream(java.lang.String p1, java.io.InputStream p2) throws java.sql.SQLException { throw named("setBinaryStream"); }
    @Override public void setBinaryStream(java.lang.String p1, java.io.InputStream p2, int p3) throws java.sql.SQLException { throw named("setBinaryStream"); }
    @Override public void setBinaryStream(java.lang.String p1, java.io.InputStream p2, long p3) throws java.sql.SQLException { throw named("setBinaryStream"); }
    @Override public void setBlob(java.lang.String p1, java.io.InputStream p2) throws java.sql.SQLException { throw named("setBlob"); }
    @Override public void setBlob(java.lang.String p1, java.io.InputStream p2, long p3) throws java.sql.SQLException { throw named("setBlob"); }
    @Override public void setBlob(java.lang.String p1, java.sql.Blob p2) throws java.sql.SQLException { throw named("setBlob"); }
    @Override public void setBoolean(java.lang.String p1, boolean p2) throws java.sql.SQLException { throw named("setBoolean"); }
    @Override public void setByte(java.lang.String p1, byte p2) throws java.sql.SQLException { throw named("setByte"); }
    @Override public void setBytes(java.lang.String p1, byte[] p2) throws java.sql.SQLException { throw named("setBytes"); }
    @Override public void setCharacterStream(java.lang.String p1, java.io.Reader p2) throws java.sql.SQLException { throw named("setCharacterStream"); }
    @Override public void setCharacterStream(java.lang.String p1, java.io.Reader p2, int p3) throws java.sql.SQLException { throw named("setCharacterStream"); }
    @Override public void setCharacterStream(java.lang.String p1, java.io.Reader p2, long p3) throws java.sql.SQLException { throw named("setCharacterStream"); }
    @Override public void setClob(java.lang.String p1, java.io.Reader p2) throws java.sql.SQLException { throw named("setClob"); }
    @Override public void setClob(java.lang.String p1, java.io.Reader p2, long p3) throws java.sql.SQLException { throw named("setClob"); }
    @Override public void setClob(java.lang.String p1, java.sql.Clob p2) throws java.sql.SQLException { throw named("setClob"); }
    @Override public void setDate(java.lang.String p1, java.sql.Date p2) throws java.sql.SQLException { throw named("setDate"); }
    @Override public void setDate(java.lang.String p1, java.sql.Date p2, java.util.Calendar p3) throws java.sql.SQLException { throw named("setDate"); }
    @Override public void setDouble(java.lang.String p1, double p2) throws java.sql.SQLException { throw named("setDouble"); }
    @Override public void setFloat(java.lang.String p1, float p2) throws java.sql.SQLException { throw named("setFloat"); }
    @Override public void setInt(java.lang.String p1, int p2) throws java.sql.SQLException { throw named("setInt"); }
    @Override public void setLong(java.lang.String p1, long p2) throws java.sql.SQLException { throw named("setLong"); }
    @Override public void setNCharacterStream(java.lang.String p1, java.io.Reader p2) throws java.sql.SQLException { throw named("setNCharacterStream"); }
    @Override public void setNCharacterStream(java.lang.String p1, java.io.Reader p2, long p3) throws java.sql.SQLException { throw named("setNCharacterStream"); }
    @Override public void setNClob(java.lang.String p1, java.io.Reader p2) throws java.sql.SQLException { throw named("setNClob"); }
    @Override public void setNClob(java.lang.String p1, java.io.Reader p2, long p3) throws java.sql.SQLException { throw named("setNClob"); }
    @Override public void setNClob(java.lang.String p1, java.sql.NClob p2) throws java.sql.SQLException { throw named("setNClob"); }
    @Override public void setNString(java.lang.String p1, java.lang.String p2) throws java.sql.SQLException { throw named("setNString"); }
    @Override public void setNull(java.lang.String p1, int p2) throws java.sql.SQLException { throw named("setNull"); }
    @Override public void setNull(java.lang.String p1, int p2, java.lang.String p3) throws java.sql.SQLException { throw named("setNull"); }
    @Override public void setObject(java.lang.String p1, java.lang.Object p2) throws java.sql.SQLException { throw named("setObject"); }
    @Override public void setObject(java.lang.String p1, java.lang.Object p2, int p3) throws java.sql.SQLException { throw named("setObject"); }
    @Override public void setObject(java.lang.String p1, java.lang.Object p2, int p3, int p4) throws java.sql.SQLException { throw named("setObject"); }
    @Override public void setRowId(java.lang.String p1, java.sql.RowId p2) throws java.sql.SQLException { throw named("setRowId"); }
    @Override public void setSQLXML(java.lang.String p1, java.sql.SQLXML p2) throws java.sql.SQLException { throw named("setSQLXML"); }
    @Override public void setShort(java.lang.String p1, short p2) throws java.sql.SQLException { throw named("setShort"); }
    @Override public void setString(java.lang.String p1, java.lang.String p2) throws java.sql.SQLException { throw named("setString"); }
    @Override public void setTime(java.lang.String p1, java.sql.Time p2) throws java.sql.SQLException { throw named("setTime"); }
    @Override public void setTime(java.lang.String p1, java.sql.Time p2, java.util.Calendar p3) throws java.sql.SQLException { throw named("setTime"); }
    @Override public void setTimestamp(java.lang.String p1, java.sql.Timestamp p2) throws java.sql.SQLException { throw named("setTimestamp"); }
    @Override public void setTimestamp(java.lang.String p1, java.sql.Timestamp p2, java.util.Calendar p3) throws java.sql.SQLException { throw named("setTimestamp"); }
    @Override public void setURL(java.lang.String p1, java.net.URL p2) throws java.sql.SQLException { throw named("setURL"); }

    @Override public <T> T getObject(int p1, java.lang.Class<T> p2) throws java.sql.SQLException { throw unsupported("getObject"); }
    @Override public boolean getBoolean(int p1) throws java.sql.SQLException { throw unsupported("getBoolean"); }
    @Override public boolean wasNull() throws java.sql.SQLException { throw unsupported("wasNull"); }
    @Override public byte getByte(int p1) throws java.sql.SQLException { throw unsupported("getByte"); }
    @Override public byte[] getBytes(int p1) throws java.sql.SQLException { throw unsupported("getBytes"); }
    @Override public double getDouble(int p1) throws java.sql.SQLException { throw unsupported("getDouble"); }
    @Override public float getFloat(int p1) throws java.sql.SQLException { throw unsupported("getFloat"); }
    @Override public int getInt(int p1) throws java.sql.SQLException { throw unsupported("getInt"); }
    @Override public java.io.Reader getCharacterStream(int p1) throws java.sql.SQLException { throw unsupported("getCharacterStream"); }
    @Override public java.io.Reader getNCharacterStream(int p1) throws java.sql.SQLException { throw unsupported("getNCharacterStream"); }
    @Override public java.lang.Object getObject(int p1) throws java.sql.SQLException { throw unsupported("getObject"); }
    @Override public java.lang.Object getObject(int p1, java.util.Map<java.lang.String, java.lang.Class<?>> p2) throws java.sql.SQLException { throw unsupported("getObject"); }
    @Override public java.lang.String getNString(int p1) throws java.sql.SQLException { throw unsupported("getNString"); }
    @Override public java.lang.String getString(int p1) throws java.sql.SQLException { throw unsupported("getString"); }
    @Override public java.math.BigDecimal getBigDecimal(int p1) throws java.sql.SQLException { throw unsupported("getBigDecimal"); }
    @Override public java.math.BigDecimal getBigDecimal(int p1, int p2) throws java.sql.SQLException { throw unsupported("getBigDecimal"); }
    @Override public java.net.URL getURL(int p1) throws java.sql.SQLException { throw unsupported("getURL"); }
    @Override public java.sql.Array getArray(int p1) throws java.sql.SQLException { throw unsupported("getArray"); }
    @Override public java.sql.Blob getBlob(int p1) throws java.sql.SQLException { throw unsupported("getBlob"); }
    @Override public java.sql.Clob getClob(int p1) throws java.sql.SQLException { throw unsupported("getClob"); }
    @Override public java.sql.Date getDate(int p1) throws java.sql.SQLException { throw unsupported("getDate"); }
    @Override public java.sql.Date getDate(int p1, java.util.Calendar p2) throws java.sql.SQLException { throw unsupported("getDate"); }
    @Override public java.sql.NClob getNClob(int p1) throws java.sql.SQLException { throw unsupported("getNClob"); }
    @Override public java.sql.Ref getRef(int p1) throws java.sql.SQLException { throw unsupported("getRef"); }
    @Override public java.sql.RowId getRowId(int p1) throws java.sql.SQLException { throw unsupported("getRowId"); }
    @Override public java.sql.SQLXML getSQLXML(int p1) throws java.sql.SQLException { throw unsupported("getSQLXML"); }
    @Override public java.sql.Time getTime(int p1) throws java.sql.SQLException { throw unsupported("getTime"); }
    @Override public java.sql.Time getTime(int p1, java.util.Calendar p2) throws java.sql.SQLException { throw unsupported("getTime"); }
    @Override public java.sql.Timestamp getTimestamp(int p1) throws java.sql.SQLException { throw unsupported("getTimestamp"); }
    @Override public java.sql.Timestamp getTimestamp(int p1, java.util.Calendar p2) throws java.sql.SQLException { throw unsupported("getTimestamp"); }
    @Override public long getLong(int p1) throws java.sql.SQLException { throw unsupported("getLong"); }
    @Override public short getShort(int p1) throws java.sql.SQLException { throw unsupported("getShort"); }
    @Override public void registerOutParameter(int p1, int p2) throws java.sql.SQLException { throw unsupported("registerOutParameter"); }
    @Override public void registerOutParameter(int p1, int p2, int p3) throws java.sql.SQLException { throw unsupported("registerOutParameter"); }
    @Override public void registerOutParameter(int p1, int p2, java.lang.String p3) throws java.sql.SQLException { throw unsupported("registerOutParameter"); }
}
