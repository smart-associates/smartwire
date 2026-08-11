package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;
import java.sql.PreparedStatement;
import java.sql.SQLException;
import java.sql.SQLFeatureNotSupportedException;

/**
 * Base for {@link SmartWirePreparedStatement}: inherits the full {@link
 * SmartWireStatement} behaviour and implements every {@link PreparedStatement}-
 * specific method as an honest "not supported" throw. The concrete subclass
 * overrides only the parameter setters and execute methods it supports.
 * Generated mechanically from the JDBC interface so it stays complete.
 */
abstract class UnsupportedPreparedStatement extends SmartWireStatement implements PreparedStatement {
    UnsupportedPreparedStatement(SmartWireConnection c, WireConnection wire) { super(c, wire); }

    @Override public java.sql.ResultSet executeQuery() throws java.sql.SQLException { throw unsupported("executeQuery"); }
    @Override public int executeUpdate() throws java.sql.SQLException { throw unsupported("executeUpdate"); }
    @Override public void setNull(int p1, int p2) throws java.sql.SQLException { throw unsupported("setNull"); }
    @Override public void setBoolean(int p1, boolean p2) throws java.sql.SQLException { throw unsupported("setBoolean"); }
    @Override public void setByte(int p1, byte p2) throws java.sql.SQLException { throw unsupported("setByte"); }
    @Override public void setShort(int p1, short p2) throws java.sql.SQLException { throw unsupported("setShort"); }
    @Override public void setInt(int p1, int p2) throws java.sql.SQLException { throw unsupported("setInt"); }
    @Override public void setLong(int p1, long p2) throws java.sql.SQLException { throw unsupported("setLong"); }
    @Override public void setFloat(int p1, float p2) throws java.sql.SQLException { throw unsupported("setFloat"); }
    @Override public void setDouble(int p1, double p2) throws java.sql.SQLException { throw unsupported("setDouble"); }
    @Override public void setBigDecimal(int p1, java.math.BigDecimal p2) throws java.sql.SQLException { throw unsupported("setBigDecimal"); }
    @Override public void setString(int p1, java.lang.String p2) throws java.sql.SQLException { throw unsupported("setString"); }
    @Override public void setBytes(int p1, byte[] p2) throws java.sql.SQLException { throw unsupported("setBytes"); }
    @Override public void setDate(int p1, java.sql.Date p2) throws java.sql.SQLException { throw unsupported("setDate"); }
    @Override public void setTime(int p1, java.sql.Time p2) throws java.sql.SQLException { throw unsupported("setTime"); }
    @Override public void setTimestamp(int p1, java.sql.Timestamp p2) throws java.sql.SQLException { throw unsupported("setTimestamp"); }
    @Override public void setAsciiStream(int p1, java.io.InputStream p2, int p3) throws java.sql.SQLException { throw unsupported("setAsciiStream"); }
    @Override public void setUnicodeStream(int p1, java.io.InputStream p2, int p3) throws java.sql.SQLException { throw unsupported("setUnicodeStream"); }
    @Override public void setBinaryStream(int p1, java.io.InputStream p2, int p3) throws java.sql.SQLException { throw unsupported("setBinaryStream"); }
    @Override public void clearParameters() throws java.sql.SQLException { throw unsupported("clearParameters"); }
    @Override public void setObject(int p1, java.lang.Object p2, int p3) throws java.sql.SQLException { throw unsupported("setObject"); }
    @Override public void setObject(int p1, java.lang.Object p2) throws java.sql.SQLException { throw unsupported("setObject"); }
    @Override public boolean execute() throws java.sql.SQLException { throw unsupported("execute"); }
    @Override public void addBatch() throws java.sql.SQLException { throw unsupported("addBatch"); }
    @Override public void setCharacterStream(int p1, java.io.Reader p2, int p3) throws java.sql.SQLException { throw unsupported("setCharacterStream"); }
    @Override public void setRef(int p1, java.sql.Ref p2) throws java.sql.SQLException { throw unsupported("setRef"); }
    @Override public void setBlob(int p1, java.sql.Blob p2) throws java.sql.SQLException { throw unsupported("setBlob"); }
    @Override public void setClob(int p1, java.sql.Clob p2) throws java.sql.SQLException { throw unsupported("setClob"); }
    @Override public void setArray(int p1, java.sql.Array p2) throws java.sql.SQLException { throw unsupported("setArray"); }
    @Override public java.sql.ResultSetMetaData getMetaData() throws java.sql.SQLException { throw unsupported("getMetaData"); }
    @Override public void setDate(int p1, java.sql.Date p2, java.util.Calendar p3) throws java.sql.SQLException { throw unsupported("setDate"); }
    @Override public void setTime(int p1, java.sql.Time p2, java.util.Calendar p3) throws java.sql.SQLException { throw unsupported("setTime"); }
    @Override public void setTimestamp(int p1, java.sql.Timestamp p2, java.util.Calendar p3) throws java.sql.SQLException { throw unsupported("setTimestamp"); }
    @Override public void setNull(int p1, int p2, java.lang.String p3) throws java.sql.SQLException { throw unsupported("setNull"); }
    @Override public void setURL(int p1, java.net.URL p2) throws java.sql.SQLException { throw unsupported("setURL"); }
    @Override public java.sql.ParameterMetaData getParameterMetaData() throws java.sql.SQLException { throw unsupported("getParameterMetaData"); }
    @Override public void setRowId(int p1, java.sql.RowId p2) throws java.sql.SQLException { throw unsupported("setRowId"); }
    @Override public void setNString(int p1, java.lang.String p2) throws java.sql.SQLException { throw unsupported("setNString"); }
    @Override public void setNCharacterStream(int p1, java.io.Reader p2, long p3) throws java.sql.SQLException { throw unsupported("setNCharacterStream"); }
    @Override public void setNClob(int p1, java.sql.NClob p2) throws java.sql.SQLException { throw unsupported("setNClob"); }
    @Override public void setClob(int p1, java.io.Reader p2, long p3) throws java.sql.SQLException { throw unsupported("setClob"); }
    @Override public void setBlob(int p1, java.io.InputStream p2, long p3) throws java.sql.SQLException { throw unsupported("setBlob"); }
    @Override public void setNClob(int p1, java.io.Reader p2, long p3) throws java.sql.SQLException { throw unsupported("setNClob"); }
    @Override public void setSQLXML(int p1, java.sql.SQLXML p2) throws java.sql.SQLException { throw unsupported("setSQLXML"); }
    @Override public void setObject(int p1, java.lang.Object p2, int p3, int p4) throws java.sql.SQLException { throw unsupported("setObject"); }
    @Override public void setAsciiStream(int p1, java.io.InputStream p2, long p3) throws java.sql.SQLException { throw unsupported("setAsciiStream"); }
    @Override public void setBinaryStream(int p1, java.io.InputStream p2, long p3) throws java.sql.SQLException { throw unsupported("setBinaryStream"); }
    @Override public void setCharacterStream(int p1, java.io.Reader p2, long p3) throws java.sql.SQLException { throw unsupported("setCharacterStream"); }
    @Override public void setAsciiStream(int p1, java.io.InputStream p2) throws java.sql.SQLException { throw unsupported("setAsciiStream"); }
    @Override public void setBinaryStream(int p1, java.io.InputStream p2) throws java.sql.SQLException { throw unsupported("setBinaryStream"); }
    @Override public void setCharacterStream(int p1, java.io.Reader p2) throws java.sql.SQLException { throw unsupported("setCharacterStream"); }
    @Override public void setNCharacterStream(int p1, java.io.Reader p2) throws java.sql.SQLException { throw unsupported("setNCharacterStream"); }
    @Override public void setClob(int p1, java.io.Reader p2) throws java.sql.SQLException { throw unsupported("setClob"); }
    @Override public void setBlob(int p1, java.io.InputStream p2) throws java.sql.SQLException { throw unsupported("setBlob"); }
    @Override public void setNClob(int p1, java.io.Reader p2) throws java.sql.SQLException { throw unsupported("setNClob"); }
}
