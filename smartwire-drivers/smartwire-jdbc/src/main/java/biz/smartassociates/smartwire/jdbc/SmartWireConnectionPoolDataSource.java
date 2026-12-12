package biz.smartassociates.smartwire.jdbc;

import java.sql.SQLException;

/**
 * A {@link javax.sql.ConnectionPoolDataSource} for NPS (#989). A connection
 * pool of an application server calls {@link #getPooledConnection()} for each
 * physical connection, and hands the application the logical handles of
 * {@link SmartWirePooledConnection}. The bean properties are those of
 * {@link SmartWireDataSource}.
 */
public class SmartWireConnectionPoolDataSource extends SmartWireDataSource implements javax.sql.ConnectionPoolDataSource {

    @Override public javax.sql.PooledConnection getPooledConnection() throws SQLException {
        return new SmartWirePooledConnection((SmartWireConnection) connect(null, null));
    }

    @Override public javax.sql.PooledConnection getPooledConnection(String user, String password) throws SQLException {
        return new SmartWirePooledConnection((SmartWireConnection) getConnection(user, password));
    }
}
