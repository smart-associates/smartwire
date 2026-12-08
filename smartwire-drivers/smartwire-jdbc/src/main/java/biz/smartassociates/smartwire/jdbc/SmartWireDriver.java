package biz.smartassociates.smartwire.jdbc;

import java.sql.Connection;
import java.sql.Driver;
import java.sql.DriverManager;
import java.sql.DriverPropertyInfo;
import java.sql.SQLException;
import java.sql.SQLFeatureNotSupportedException;
import java.util.Properties;
import java.util.logging.Logger;

/**
 * JDBC {@link Driver} for IBM Netezza (NPS), pure Java, no ODBC.
 *
 * URL form: {@code jdbc:smartwire://host[:port]/database[?user=..&password=..&securityLevel=0]}
 *
 * <p>TLS verification (GH #3) is opt-in via {@code sslVerify=none|ca|full}.
 * Use {@code sslVerify=ca} with {@code sslRootCert=<pem>} pinning the
 * appliance certificate -- that is the mode that works against stock
 * appliances, whose certificates use CN=dashDB with no subjectAltName and so
 * can never satisfy {@code full}'s hostname check. Left unset, TLS still
 * encrypts but does NOT authenticate the server, and the driver warns once
 * per JVM.
 *
 * Registers itself with {@link DriverManager} on class load, so
 * {@code DriverManager.getConnection("jdbc:smartwire://...")} works once the jar
 * is on the classpath — the whole point versus manually wrangling nzjdbc.jar.
 *
 * Increment status: this is the driver front-end (registration, URL parsing,
 * property handling) plus the verified wire constants ({@link
 * biz.smartassociates.smartwire.jdbc.proto.Wire}) and the LATIN9 decoder
 * ({@link biz.smartassociates.smartwire.jdbc.proto.Latin9}, unit-tested). The
 * binary wire connection (handshake → auth → query → dbos-tuple decode) is the
 * next increment, implemented from the program's PROTOCOL.md with wire
 * behaviour verified against IBM's published nzgo driver, announcing as ODBC (the universal client type). Until then {@link #connect} throws a
 * clear {@link SQLFeatureNotSupportedException} rather than pretend.
 */
public class SmartWireDriver implements Driver {

    public static final String URL_PREFIX = "jdbc:smartwire:";

    static {
        try {
            DriverManager.registerDriver(new SmartWireDriver());
        } catch (SQLException e) {
            throw new ExceptionInInitializerError(e);
        }
    }

    @Override
    public boolean acceptsURL(String url) {
        return url != null && url.startsWith(URL_PREFIX);
    }

    /** Parsed connection parameters from the JDBC URL + Properties. */
    public static final class Params {
        public String host = "localhost";
        public int port = biz.smartassociates.smartwire.jdbc.proto.Wire.DEFAULT_PORT;
        public String database;
        public String user;
        public String password;
        public int securityLevel = biz.smartassociates.smartwire.jdbc.proto.Wire.SEC_PREFER_UNSECURED;
        // Kerberos is triggered automatically when the server asks for
        // AUTH_REQ_KRB5 (code 2) — no authMethod property needed. These two
        // are optional overrides for unattended (keytab) use; the default
        // (both null) uses the ambient ticket cache with no prompt, which is
        // what makes this "just work" for a DBeaver user who already kinit'd.
        public String krb5Keytab;
        /** GH #3: "none" (default), "ca" (chain) or "full" (chain + hostname). */
        public String sslVerify = "none";
        /** GH #3: PEM holding the appliance certificate or its issuing CA. */
        public String sslRootCert;
        /** GH #5: confine external-table local file I/O to this directory. */
        public String localDataDir;
        public String krb5Principal;
        /** #42: kerberos=true requires Kerberos. The driver then refuses a
         *  bare AUTH_OK that has no completed mutual-auth exchange. */
        public boolean kerberos;
        /** #134: refuse a TLS session without forward secrecy, and cleartext. */
        public boolean requireForwardSecrecy;
        // Controls the optional Windows SSPI helper (proto.SspiHelperClient),
        // tried only after existing Java credentials (ticket cache/keytab)
        // come up empty, and only on Windows. Three states, not a boolean:
        // null (default) = try it opportunistically if present; "false" =
        // never try it (operator opt-out, e.g. a security policy against
        // spawning a helper process); "true" = require it to succeed,
        // surfacing a clear error rather than silently falling through if
        // it's missing/fails (useful for diagnosing "why didn't SSO work").
        public String winSsoHelper;
        // Explicit path to the helper executable, for an install layout the
        // driver's own next-to-the-jar/SMARTWIRE_HOME search doesn't cover.
        // A configured-but-wrong path must fail loudly, never silently fall
        // back, per the "fail loud on bad config" rule.
        public String winSsoHelperPath;
        /** #107: rewrite REMOTESOURCE 'jdbc'/'dotnet' to 'odbc' (default true),
         *  because the driver announces ODBC. false sends the SQL as written. */
        public boolean remoteSourceRewrite = true;
        /** #184: run a PreparedStatement batch of a plain INSERT ... VALUES (?, ...)
         *  as one external-table load from memory (default false: the #138 loop). */
        public boolean batchExternalTable;
        /** #257: TCP keepalive on the session socket (default on), and its
         *  idle time and probe interval in seconds, and its probe count. */
        public boolean tcpKeepAlive = true;
        public int tcpKeepAliveIdle = 60, tcpKeepAliveInterval = 15, tcpKeepAliveCount = 4;
        /** #102: the session.&lt;name&gt; keys of the URL and Properties, without
         *  the prefix, in arrival order (Properties after the URL, so a
         *  Properties key replaces a URL key). Checked at connect time. */
        public final java.util.Map<String, String> session = new java.util.LinkedHashMap<>();
    }

    /** Parse {@code jdbc:smartwire://host:port/db?k=v&...} merged with props. */
    public static Params parse(String url, Properties info) throws SQLException {
        if (url == null || !url.startsWith(URL_PREFIX + "//")) {
            throw new SQLException("Invalid Netezza JDBC URL: " + url);
        }
        Params p = new Params();
        String rest = url.substring((URL_PREFIX + "//").length());
        String query = null;
        int q = rest.indexOf('?');
        if (q >= 0) { query = rest.substring(q + 1); rest = rest.substring(0, q); }
        int slash = rest.indexOf('/');
        String hostPort = slash >= 0 ? rest.substring(0, slash) : rest;
        if (slash >= 0 && slash + 1 < rest.length()) p.database = rest.substring(slash + 1);
        int colon = hostPort.indexOf(':');
        if (colon >= 0) {
            p.host = hostPort.substring(0, colon);
            p.port = Integer.parseInt(hostPort.substring(colon + 1));
        } else if (!hostPort.isEmpty()) {
            p.host = hostPort;
        }
        if (query != null) {
            for (String kv : query.split("&")) {
                int eq = kv.indexOf('=');
                if (eq < 0) continue;
                apply(p, kv.substring(0, eq), kv.substring(eq + 1));
            }
        }
        if (info != null) {
            for (String k : info.stringPropertyNames()) apply(p, k, info.getProperty(k));
        }
        return p;
    }

    /** Accepts none/ca/full, plus true/false for the obvious intent. */
    private static String normaliseSslVerify(String v) {
        String s = v == null ? "" : v.trim().toLowerCase();
        if (s.equals("none") || s.equals("false") || s.isEmpty()) return "none";
        if (s.equals("ca") || s.equals("verify-ca")) return "ca";
        if (s.equals("full") || s.equals("verify-full") || s.equals("true")) return "full";
        throw new IllegalArgumentException("sslVerify must be none, ca or full "
            + "(got '" + v + "'). ca validates the chain -- use it with "
            + "sslRootCert for a self-signed appliance certificate; full also "
            + "checks the hostname and needs a certificate with a correct SAN.");
    }

    private static void apply(Params p, String k, String v) {
        if (k.startsWith(SessionSettings.PROPERTY_PREFIX)) {
            // #102: like every other URL key, the value is taken as written (no
            // percent-decoding); use Properties for a value with & or =.
            p.session.put(k.substring(SessionSettings.PROPERTY_PREFIX.length()), v);
            return;
        }
        switch (k) {
            case "user": p.user = v; break;
            case "password": p.password = v; break;
            case "database": case "dbname": p.database = v; break;
            case "securityLevel": p.securityLevel = Integer.parseInt(v); break;
            case "krb5Keytab": p.krb5Keytab = v; break;
            // GH #3. sslRootCert implies sslVerify: naming a certificate to
            // trust and then not verifying against it would be nonsense.
            case "sslVerify": p.sslVerify = normaliseSslVerify(v); break;
            // Pinning a certificate implies chain validation against it. It
            // implies "ca" and NOT "full": stock appliance certificates carry
            // CN=dashDB with no subjectAltName, so silently choosing "full"
            // here would make every pinned connection fail on the name check.
            case "localDataDir": p.localDataDir = v; break;
            case "sslRootCert":
                p.sslRootCert = v;
                if ("none".equals(p.sslVerify)) p.sslVerify = "ca";
                break;
            case "krb5Principal": p.krb5Principal = v; break;
            case "remoteSourceRewrite":
                if ("true".equalsIgnoreCase(v)) p.remoteSourceRewrite = true;
                else if ("false".equalsIgnoreCase(v)) p.remoteSourceRewrite = false;
                else throw new IllegalArgumentException("remoteSourceRewrite must be true or false (got \"" + v + "\")");
                break;
            case "batchExternalTable":
                if ("true".equalsIgnoreCase(v)) p.batchExternalTable = true;
                else if ("false".equalsIgnoreCase(v)) p.batchExternalTable = false;
                else throw new IllegalArgumentException("batchExternalTable must be true or false (got \"" + v + "\")");
                break;
            // #257: keepalive values, checked here so a bad value costs no socket.
            case "tcpKeepAlive":
                if ("true".equalsIgnoreCase(v)) p.tcpKeepAlive = true;
                else if ("false".equalsIgnoreCase(v)) p.tcpKeepAlive = false;
                else throw new IllegalArgumentException("tcpKeepAlive must be true or false (got \"" + v + "\")");
                break;
            case "tcpKeepAliveIdle": p.tcpKeepAliveIdle = intIn(k, v, 1, 32767); break;
            case "tcpKeepAliveInterval": p.tcpKeepAliveInterval = intIn(k, v, 1, 32767); break;
            case "tcpKeepAliveCount": p.tcpKeepAliveCount = intIn(k, v, 1, 127); break;
            case "kerberos":
                if ("true".equalsIgnoreCase(v)) p.kerberos = true;
                else if ("false".equalsIgnoreCase(v)) p.kerberos = false;
                else throw new IllegalArgumentException("kerberos must be true or false (got \"" + v + "\")");
                break;
            case "requireForwardSecrecy":
                if ("true".equalsIgnoreCase(v)) p.requireForwardSecrecy = true;
                else if ("false".equalsIgnoreCase(v)) p.requireForwardSecrecy = false;
                else throw new IllegalArgumentException("requireForwardSecrecy must be true or false (got \"" + v + "\")");
                break;
            case "winSsoHelper": p.winSsoHelper = v; break;
            case "winSsoHelperPath": p.winSsoHelperPath = v; break;
            default: /* ignore unknown */
        }
    }

    /** #257: an integer property in lo..hi (the Linux limits of the
     *  keepalive socket options), or an error that names the key. */
    private static int intIn(String k, String v, int lo, int hi) {
        int n;
        try { n = Integer.parseInt(v.trim()); }
        catch (NumberFormatException e) { throw new IllegalArgumentException(k + " must be a whole number of " + lo + ".." + hi + " (got \"" + v + "\")"); }
        if (n < lo || n > hi) throw new IllegalArgumentException(k + " must be in " + lo + ".." + hi + " (got " + n + ")");
        return n;
    }

    @Override
    public Connection connect(String url, Properties info) throws SQLException {
        if (!acceptsURL(url)) return null; // per JDBC contract: not our URL
        Params p;
        // #160: a bad property value is a SQLException for the caller, with the real message.
        try { p = parse(url, info); }
        catch (IllegalArgumentException e) { throw new SQLException("invalid connection property: " + e.getMessage(), "HY024", e); }
        // Open the socket, run the HSV2 handshake announcing CLIENT_TYPE_ODBC (#107)
        // (the universal client type), authenticate (MD5 on NPS 7.2 / SHA256 on NPS 11.2),
        // bootstrap the session to UTF-8, and return a live connection.
        // Validated against devnz (NPS 7.2, CP_VERSION 3) and devcp4d
        // (NPS 11.2, CP_VERSION 5). See ../smartwire-drivers-program/PROTOCOL.md.
        try { return new SmartWireConnection(p); }
        catch (RuntimeException | LinkageError e) {
            throw new java.sql.SQLNonTransientConnectionException("netezza-jdbc internal error while connecting: " + e, "08001", e);
        }
    }

    // #228: the pom version, not a fixed 0.1.
    @Override public int getMajorVersion() { return DriverVersion.part(0); }
    @Override public int getMinorVersion() { return DriverVersion.part(1); }
    @Override public boolean jdbcCompliant() { return false; }
    @Override public Logger getParentLogger() throws SQLFeatureNotSupportedException {
        throw new SQLFeatureNotSupportedException();
    }
    @Override
    public DriverPropertyInfo[] getPropertyInfo(String url, Properties info) {
        return new DriverPropertyInfo[0];
    }
}
