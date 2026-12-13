package biz.smartassociates.smartwire.jdbc;

import java.io.PrintWriter;
import java.sql.Connection;
import java.sql.SQLException;
import java.util.Properties;
import java.util.logging.Logger;

/**
 * A {@link javax.sql.DataSource} for NPS (#989). Application servers and
 * connection pools create a data source by class name and set its bean
 * properties. Each {@link #getConnection()} opens a new physical connection
 * through {@link SmartWireDriver#connect}, with the same property checks as
 * a URL: an unknown or duplicate key fails with SQLSTATE HY024.
 *
 * <p>Give the appliance in one of two forms, never both:
 * <ul>
 *   <li>{@code serverName}, {@code portNumber} (default 5480) and
 *       {@code databaseName} (the JDBC standard bean properties);</li>
 *   <li>{@code url}: a full {@code jdbc:smartwire://host:port/DB?key=value}
 *       URL. {@code databaseName} can then replace the database of the URL.</li>
 * </ul>
 * Any other connection property (for example {@code sslVerify} or
 * {@code char_varchar_encoding}) goes in the URL query or through
 * {@link #setProperty(String, String)}.
 *
 * <p>The class is not {@link java.io.Serializable}: a serialized data source
 * would carry the password. Use JNDI with a bean factory (for example
 * Tomcat's {@code org.apache.naming.factory.BeanFactory}) instead.
 */
public class SmartWireDataSource implements javax.sql.DataSource {

    /** The NPS port when the data source gives none. */
    public static final int DEFAULT_PORT = 5480;

    private String serverName;
    private int portNumber;
    private String url;
    private String description;
    private int loginTimeout;
    private PrintWriter logWriter;
    /** The driver properties (user, password, database and every other key). */
    private final Properties props = new Properties();
    /** Section 6 (on_connect): runs on each new physical connection; null for none. */
    private volatile OnConnect onConnect;

    /**
     * CATALOG-AND-LOAD.md section 6 ({@code on_connect}): the set-up of a new
     * physical connection. It runs after the login and before
     * {@code getConnection} (or {@code getPooledConnection}) returns, for
     * example to run SET statements of the session.
     */
    @FunctionalInterface
    public interface OnConnect {
        void onConnect(Connection connection) throws SQLException;
    }

    public OnConnect getOnConnect() { return onConnect; }

    /**
     * Sets the set-up of each new physical connection; null for none. If it
     * throws, the driver closes the connection and throws the error to the
     * caller of getConnection. It must not leave a transaction open (with
     * auto-commit off, call commit() in it): the driver then closes the
     * connection and throws SQLSTATE 25000, because the first statement of
     * the caller would join that transaction. A pool of the application
     * server calls it once for each physical connection, not for each
     * handle.
     */
    public void setOnConnect(OnConnect onConnect) { this.onConnect = onConnect; }

    // ---- JDBC standard bean properties (JDBC 4.3 section 9.6.1) -------------

    public String getServerName() { return serverName; }
    public void setServerName(String serverName) { this.serverName = blank(serverName) ? null : serverName.trim(); }
    /** 0 means the default port 5480. */
    public int getPortNumber() { return portNumber; }
    public void setPortNumber(int portNumber) { this.portNumber = portNumber; }
    public String getDatabaseName() { return props.getProperty("database"); }
    public void setDatabaseName(String databaseName) { put("database", databaseName); }
    public String getUser() { return props.getProperty("user"); }
    public void setUser(String user) { put("user", user); }
    /** The password is never returned (a pool or a tool can log bean values). */
    public void setPassword(String password) { put("password", password); }
    public String getDescription() { return description; }
    public void setDescription(String description) { this.description = description; }

    /** A full driver URL; the alternative to serverName and portNumber. */
    public String getUrl() { return url; }
    public void setUrl(String url) { this.url = blank(url) ? null : url.trim(); }
    /** The spelling of some pools and tools (for example HikariCP {@code dataSource.URL}). */
    public String getURL() { return getUrl(); }
    public void setURL(String url) { setUrl(url); }

    /**
     * Set any connection property of the driver by its name, as in the URL
     * query. A null value removes it. The driver checks the key and the
     * value at {@link #getConnection()}.
     */
    public void setProperty(String key, String value) {
        if (key == null || key.trim().isEmpty()) throw new IllegalArgumentException("the property name is empty");
        put(key.trim(), value);
    }
    /** The value of a property set on this data source, or null. The password is never returned. */
    public String getProperty(String key) {
        if (key == null || "password".equalsIgnoreCase(key.trim())) return null;
        return props.getProperty(key.trim());
    }

    private void put(String k, String v) {
        if (v == null) props.remove(k); else props.setProperty(k, v);
    }
    private static boolean blank(String s) { return s == null || s.trim().isEmpty(); }

    // ---- javax.sql.DataSource -----------------------------------------------

    @Override public Connection getConnection() throws SQLException { return connect(null, null); }

    /** JDBC: the user and password given here replace those of the data source for this call. */
    @Override public Connection getConnection(String username, String password) throws SQLException {
        return connect(username, password, true);
    }

    Connection connect(String user, String password) throws SQLException { return connect(user, password, false); }

    private Connection connect(String user, String password, boolean explicit) throws SQLException {
        Properties p = new Properties();
        p.putAll(props);
        if (explicit) {
            // JDBC: getConnection(user, password) uses these credentials, not the bean values.
            if (user == null) p.remove("user"); else p.setProperty("user", user);
            if (password == null) p.remove("password"); else p.setProperty("password", password);
        }
        if (loginTimeout > 0) {
            // #1031: setProperty("loginTimeout", ...) uses the same key as the bean.
            // An overwrite would drop one of the two values in silence, so a
            // different value fails as the other spellings do at the driver.
            String own = p.getProperty("loginTimeout");
            if (own != null && !own.trim().equals(Integer.toString(loginTimeout)))
                throw new SQLException("loginTimeout is set twice with different values: setLoginTimeout(" + loginTimeout
                    + ") and setProperty(\"loginTimeout\", \"" + own + "\"); give one of them", "HY024");
            p.setProperty("loginTimeout", Integer.toString(loginTimeout));
        }
        OnConnect hook = onConnect;   // one value for the whole call
        Connection c = new SmartWireDriver().connect(target(), p);
        // connect() returns null for a URL that is not ours: that is a wrong url bean value here.
        if (c == null) throw new SQLException("the url of the data source is not a jdbc:smartwire: URL (the URL is not shown)", "08001");
        if (hook != null) runOnConnect(hook, c);
        return c;
    }

    /** Section 6 (item 11 of the port rules): a half set-up session must never reach the caller. */
    static void runOnConnect(OnConnect hook, Connection c) throws SQLException {
        try {
            hook.onConnect(c);
            if (c.isClosed()) throw new SQLException("onConnect closed the connection", "08003");
            if (c instanceof SmartWireConnection
                    && (((SmartWireConnection) c).inTransaction() || ((SmartWireConnection) c).transactionFailed()))
                // The first statement of the caller would join this transaction,
                // and a pool would roll the set-up back at the first handle close.
                throw new SQLException("onConnect left a transaction open: call commit() or rollback() in onConnect;"
                    + " the connection is closed", "25000");
        } catch (Throwable t) {
            // No query runs now (the hook returned or threw), so the close is
            // safe for the server, also for NPS 7.2 (#188).
            try {
                c.close();
            } catch (SQLException | RuntimeException ce) {
                SmartWireConnection.LOG.warning("onConnect failed, and the close of the connection failed too: " + ce);
                t.addSuppressed(ce);
            }
            throw t;
        }
    }

    /** The driver URL: the url bean, or one built from serverName and portNumber. */
    String target() throws SQLException {
        if (url != null) {
            // Two sources for one host would make one of them win in silence.
            if (serverName != null || portNumber != 0)
                throw new SQLException("the data source has both url and serverName/portNumber; give one of them", "08001");
            return url;
        }
        if (serverName == null)
            throw new SQLException("the data source has no serverName and no url", "08001");
        if (portNumber < 0 || portNumber > 65535)
            throw new SQLException("portNumber must be 1 to 65535 (0 = 5480), got " + portNumber, "HY024");
        String host = serverName.indexOf(':') >= 0 && !serverName.startsWith("[") ? "[" + serverName + "]" : serverName;
        // The database goes in the "database" property, so a name needs no URL encoding.
        return SmartWireDriver.URL_PREFIX + "//" + host + ":" + (portNumber == 0 ? DEFAULT_PORT : portNumber) + "/";
    }

    /** JDBC: seconds; 0 uses the driver default (no limit). Passed as the loginTimeout property.
     *  A login timeout from setProperty (any spelling) or from the URL with another value fails with HY024
     *  at getConnection (#1031: the exact key loginTimeout too). */
    @Override public int getLoginTimeout() { return loginTimeout; }
    @Override public void setLoginTimeout(int seconds) throws SQLException {
        if (seconds < 0) throw new SQLException("the login timeout must be 0 or more seconds, got " + seconds, "HY024");
        loginTimeout = seconds;
    }

    /** The driver logs through java.util.logging (see getParentLogger); the writer is kept for JDBC only. */
    @Override public PrintWriter getLogWriter() { return logWriter; }
    @Override public void setLogWriter(PrintWriter out) { logWriter = out; }
    @Override public Logger getParentLogger() { return new SmartWireDriver().getParentLogger(); }

    @Override public <T> T unwrap(Class<T> iface) throws SQLException {
        if (iface != null && iface.isInstance(this)) return iface.cast(this);
        throw new SQLException("Not a wrapper for " + iface);
    }
    @Override public boolean isWrapperFor(Class<?> iface) { return iface != null && iface.isInstance(this); }
}
