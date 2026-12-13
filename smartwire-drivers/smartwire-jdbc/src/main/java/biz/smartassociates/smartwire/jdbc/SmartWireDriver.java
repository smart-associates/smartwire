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
        public boolean unloadOverwrite;   // #656
        public boolean unloadTimestamp;   // #656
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
        public boolean batchExternalTable = true;
        /** The batch needs at least this many rows for the fast path (default 1000);
         *  set by batchLoadThreshold, or 1 by the old batchExternalTable=true. */
        public int batchLoadThreshold = 1000;
        boolean batchThresholdGiven, batchOffGiven;
        /** #257: TCP keepalive on the session socket (default on), and its
         *  idle time and probe interval in seconds, and its probe count. */
        public boolean tcpKeepAlive = true;
        public int tcpKeepAliveIdle = 60, tcpKeepAliveInterval = 15, tcpKeepAliveCount = 4;
        /** #102: the session.&lt;name&gt; keys of the URL and Properties, without
         *  the prefix, in arrival order (Properties after the URL, so a
         *  Properties key replaces a URL key). Checked at connect time. */
        public final java.util.Map<String, String> session = new java.util.LinkedHashMap<>();
        /** #381: session rows that socketTimeout or ApplicationName set. */
        final java.util.Set<String> aliasedRows = new java.util.HashSet<>();
        /** #381: loginTimeout / connectTimeout in seconds (0 = no limit). */
        public int loginTimeoutSeconds;
        /** #828: drainTimeout in seconds, the no-data limit of a close drain. */
        public int drainTimeoutSeconds = 60;
        /** #956: char_varchar_encoding, canonical: latin9 (default), latin1 or utf8. */
        public String charVarcharEncoding = "latin9";
        /** #1063: json_encoding, canonical: auto (default), utf8 or latin9. */
        public String jsonEncoding = "auto";
    }

    /** Parse {@code jdbc:smartwire://host:port/db?k=v&...} merged with props. */
    public static Params parse(String url, Properties info) throws SQLException {
        if (url == null || !url.startsWith(URL_PREFIX + "//")) {
            // #509: never echo the URL. Its query string and user-info can hold
            // a password, and pools and tools log this message.
            throw new SQLException("Invalid Netezza JDBC URL: it must start with "
                + URL_PREFIX + "//host[:port]/database (the URL is not shown)", "08001");
        }
        Params p = new Params();
        String rest = url.substring((URL_PREFIX + "//").length());
        String query = null;
        int q = rest.indexOf('?');
        if (q >= 0) { query = rest.substring(q + 1); rest = rest.substring(0, q); }
        int slash = rest.indexOf('/');
        String hostPort = slash >= 0 ? rest.substring(0, slash) : rest;
        // #597: the database path is %xx-decoded, as the query values.
        if (slash >= 0 && slash + 1 < rest.length()) p.database = decode(rest.substring(slash + 1), "database");
        // #509: the user:password@host form is not supported. Refuse it with a
        // fixed text, because the part before '@' can be a password.
        if (hostPort.indexOf('@') >= 0) {
            throw new SQLException("Invalid Netezza JDBC URL: the user:password@host form is not"
                + " supported; give user and password as properties (the URL is not shown)", "08001");
        }
        if (hostPort.indexOf(',') >= 0)
            throw new SQLException("Invalid Netezza JDBC URL: multi-host URLs are not supported; give one host", "08001");
        String portText = null;
        if (hostPort.startsWith("[")) {
            // #597: an IPv6 literal in brackets (RFC 3986), e.g. [::1]:5480.
            int close = hostPort.indexOf(']');
            if (close < 0) throw new SQLException("Invalid Netezza JDBC URL: the IPv6 address has no closing bracket ']'", "08001");
            p.host = decode(hostPort.substring(1, close), "host");
            String after = hostPort.substring(close + 1);
            if (!after.isEmpty()) {
                if (!after.startsWith(":")) throw new SQLException("Invalid Netezza JDBC URL: text after the IPv6 address must be :port", "08001");
                portText = after.substring(1);
            }
        } else {
            int colon = hostPort.indexOf(':');
            // #597: a bare IPv6 address was split at its first ':' and read as host and port.
            if (colon >= 0 && hostPort.indexOf(':', colon + 1) >= 0)
                throw new SQLException("Invalid Netezza JDBC URL: write an IPv6 address in brackets, e.g. jdbc:smartwire://[::1]:5480/DB", "08001");
            if (colon >= 0) { p.host = hostPort.substring(0, colon); portText = hostPort.substring(colon + 1); }
            else if (!hostPort.isEmpty()) p.host = hostPort;
        }
        if (portText != null) {
            // #509: NumberFormatException text holds the input; keep no cause.
            int port;
            try { port = Integer.parseInt(portText); }
            catch (NumberFormatException e) {
                throw new SQLException("Invalid Netezza JDBC URL: the port is " + (portText.isEmpty() ? "empty" : "not a number")
                    + " (the URL is not shown)", "08001");
            }
            if (port < 1 || port > 65535) throw new SQLException("Invalid Netezza JDBC URL: the port must be in 1..65535", "08001");
            p.port = port;
        }
        java.util.Map<String, String> seen = new java.util.HashMap<>();
        if (query != null) {
            for (String kv : query.split("&")) {
                int eq = kv.indexOf('=');
                if (eq < 0) continue;
                // #597: %xx escapes are decoded, so a value can hold &, =, ? or #.
                String k = decode(kv.substring(0, eq), "property name"), v = decode(kv.substring(eq + 1), "property value");
                once(seen, k, v);
                apply(p, k, v);
            }
        }
        if (info != null) {
            for (String k : info.stringPropertyNames()) {
                once(seen, k, info.getProperty(k));
                apply(p, k, info.getProperty(k));
            }
        }
        return p;
    }

    /**
     * #597: decode the %xx escapes (UTF-8) of one URL part. A '+' stays a '+'
     * (it is not a form-encoded text), so a password with '+' keeps working.
     * A '%' that does not start an escape is an error, and the error never
     * shows the text, because the text can be a password.
     */
    static String decode(String t, String part) throws SQLException {
        if (t.indexOf('%') < 0) return t;
        java.io.ByteArrayOutputStream b = new java.io.ByteArrayOutputStream();
        for (int i = 0; i < t.length(); ) {
            char c = t.charAt(i);
            if (c == '%') {
                int h = i + 2 < t.length() ? Character.digit(t.charAt(i + 1), 16) : -1;
                int l = i + 2 < t.length() ? Character.digit(t.charAt(i + 2), 16) : -1;
                if (h < 0 || l < 0)
                    throw new SQLException("Invalid Netezza JDBC URL: a '%' in the " + part
                        + " must start a %xx escape (write %25 for '%'; the text is not shown)", "08001");
                b.write(h * 16 + l);
                i += 3;
            } else {
                int cp = t.codePointAt(i);
                byte[] u = new String(Character.toChars(cp)).getBytes(java.nio.charset.StandardCharsets.UTF_8);
                b.write(u, 0, u.length);
                i += Character.charCount(cp);
            }
        }
        return new String(b.toByteArray(), java.nio.charset.StandardCharsets.UTF_8);
    }

    /** Accepts none/ca/full, plus true/false for the obvious intent. */
    private static String normaliseSslVerify(String v) {
        String s = v == null ? "" : v.trim().toLowerCase(java.util.Locale.ROOT);   // #633: "I" is a dotless i under tr-TR
        if (s.equals("none") || s.equals("false") || s.isEmpty()) return "none";
        if (s.equals("ca") || s.equals("verify-ca")) return "ca";
        if (s.equals("full") || s.equals("verify-full") || s.equals("true")) return "full";
        // #381: never echo the value: a password in the wrong key must not reach a log.
        throw new IllegalArgumentException("sslVerify must be none, ca or full "
            + "(the given value is not shown). ca validates the chain -- use it with "
            + "sslRootCert for a self-signed appliance certificate; full also "
            + "checks the hostname and needs a certificate with a correct SAN.");
    }

    /**
     * #956: the spellings of char_varchar_encoding. They are the Python codec
     * names and aliases that smartwire-python accepts for these three
     * encodings (encodings.aliases), so one value works in both drivers. A
     * key is the spelling after {@link #pythonCodecKey}; the value is the
     * canonical name.
     */
    static final java.util.Map<String, String> CHAR_ENCODING_SPELLINGS;
    static {
        java.util.Map<String, String> m = new java.util.HashMap<>();
        for (String s : new String[] {"latin9", "l9", "iso8859_15", "iso_8859_15"}) m.put(s, "latin9");
        for (String s : new String[] {"latin1", "latin_1", "latin", "l1", "iso8859_1", "iso_8859_1", "iso8859", "8859",
                "cp819", "ibm819", "csisolatin1", "iso_8859_1_1987", "iso_ir_100"}) m.put(s, "latin1");
        for (String s : new String[] {"utf8", "utf_8", "u8", "utf", "cp65001", "utf8_ucs2", "utf8_ucs4"}) m.put(s, "utf8");
        CHAR_ENCODING_SPELLINGS = java.util.Collections.unmodifiableMap(m);
    }

    /** #956: the codec name as Python normalises it: lower case, and each run
     *  of characters other than letters, digits and '.' becomes one '_'
     *  (none at the start or the end). So "ISO-8859-15" is "iso_8859_15". */
    static String pythonCodecKey(String v) {
        StringBuilder b = new StringBuilder();
        boolean punct = false;
        for (char c : v.toLowerCase(java.util.Locale.ROOT).toCharArray()) {
            if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '.') {
                if (punct && b.length() > 0) b.append('_');
                b.append(c);
                punct = false;
            } else punct = true;
        }
        return b.toString();
    }

    /** #1063: the canonical json_encoding, or an error before any network I/O. */
    static String normaliseJsonEncoding(String v) {
        if (v == null || v.trim().isEmpty()) return "auto";   // #463 rule: an empty value is "not set"
        String k = pythonCodecKey(v);
        if (k.equals("auto")) return "auto";
        String c = CHAR_ENCODING_SPELLINGS.get(k);
        if ("utf8".equals(c) || "latin9".equals(c)) return c;
        // #381: never echo the value.
        throw new IllegalArgumentException("json_encoding must be auto (the default), utf8 or latin9"
            + " (the given value is not shown)");
    }

    /** #956: the canonical char_varchar_encoding, or an error before any network I/O. */
    static String normaliseCharEncoding(String v) {
        // #463 rule: an empty value (a tool template) is "not set".
        if (v == null || v.trim().isEmpty()) return "latin9";
        String c = CHAR_ENCODING_SPELLINGS.get(pythonCodecKey(v));
        if (c != null) return c;
        // #381: never echo the value: a password in the wrong key must not reach a log.
        throw new IllegalArgumentException("char_varchar_encoding must be latin9 (the default), latin1 or utf8,"
            + " or a smartwire-python spelling of one of them such as ISO-8859-15, latin or UTF-8"
            + " (the given value is not shown)");
    }

    /** #348: one documented connection property. The table below is the
     *  single list of keys: apply() accepts only these names (and aliases),
     *  and getPropertyInfo() reports them to tools such as DBeaver. */
    static final class Prop {
        final String name, description, dflt;
        final String[] choices, aliases;
        Prop(String name, String dflt, String[] choices, String description, String... aliases) {
            this.name = name; this.dflt = dflt; this.choices = choices;
            this.description = description; this.aliases = aliases;
        }
    }

    private static final String[] BOOL = {"true", "false"};

    static final java.util.List<Prop> PROPS = java.util.List.of(
        new Prop("user", null, null, "Database user name. Leave empty with Kerberos to use the ticket principal."),
        new Prop("password", null, null, "Password for MD5 or SHA-256 login. Not used with Kerberos."),
        new Prop("database", null, null, "Database name. Replaces the database of the URL path.", "dbname"),
        new Prop("securityLevel", "0", new String[] {"0", "1", "2", "3"},
            "0 prefer cleartext, 1 only cleartext, 2 prefer TLS, 3 only TLS."),
        new Prop("sslVerify", "none", new String[] {"none", "ca", "full"},
            "TLS server check: none, ca (chain, use with sslRootCert) or full (chain and host name)."),
        new Prop("sslRootCert", null, null, "PEM file with the appliance certificate or its CA. Implies sslVerify=ca."),
        new Prop("kerberos", "false", BOOL, "true requires a completed Kerberos mutual authentication."),
        new Prop("krb5Keytab", null, null, "Keytab file for an unattended Kerberos login."),
        new Prop("krb5Principal", null, null, "Kerberos principal to use with the keytab or the ticket cache."),
        new Prop("localDataDir", null, null, "Confine external-table local file access to this directory."),
        new Prop("unloadTimestamp", "false", BOOL, "true writes an unload with a taken file name to NAME.YYYYMMDD-HHMMSS."),
        new Prop("unloadOverwrite", "false", BOOL, "true lets an external-table unload replace an existing local file."),
        new Prop("requireForwardSecrecy", "false", BOOL, "true refuses cleartext and TLS sessions without forward secrecy."),
        new Prop("remoteSourceRewrite", "true", BOOL, "true rewrites REMOTESOURCE 'jdbc' or 'dotnet' to 'odbc'."),
        new Prop("batchLoad", "true", BOOL, "false turns off the automatic external-table load of a large INSERT ... VALUES batch."),
        new Prop("batchLoadThreshold", "1000", null, "A batch of at least this many rows loads through one external table (1..2147483647)."),
        new Prop("batchExternalTable", "false", BOOL, "Deprecated: use batchLoad and batchLoadThreshold. true loads every batch of 1 row or more (unless batchLoadThreshold is given); false turns the fast path off."),
        new Prop("tcpKeepAlive", "true", BOOL, "TCP keepalive on the session socket."),
        new Prop("tcpKeepAliveIdle", "60", null, "Seconds of silence before the first keepalive probe (1..32767)."),
        new Prop("tcpKeepAliveInterval", "15", null, "Seconds between keepalive probes (1..32767)."),
        new Prop("tcpKeepAliveCount", "4", null, "Probes with no answer before the OS drops the connection (1..127)."),
        new Prop("winSsoHelper", null, BOOL, "Windows SSPI helper: unset tries it, false never, true requires it."),
        new Prop("winSsoHelperPath", null, null, "Path of the Windows SSPI helper executable."),
        // #381 (owner decision): keys that JDBC tools send by default.
        new Prop("loginTimeout", "0", null,
            "Seconds for the TCP connect and each read of the login (0 = no limit). Never applies to a query.",
            "connectTimeout"),
        new Prop("socketTimeout", "0", null,
            "Alias of session.query_timeout: seconds before the driver cancels a statement (cancel and drain, the socket stays open)."),
        // #828 (owner decision 2026-12-09): the no-data limit of a drain.
        new Prop("drainTimeout", "60", null,
            "Seconds with no data from the server while a close reads the rest of an open result set (1..2147483)."
            + " The limit restarts at each read. After it the driver closes the socket and the close throws 08006."),
        new Prop("ApplicationName", null, null, "Alias of session.client_application_name."),
        // #956: the same key and spellings as smartwire-python.
        new Prop("char_varchar_encoding", "latin9", new String[] {"latin9", "latin1", "utf8"},
            "Decode of the stored bytes of a CHAR or VARCHAR table value: latin9 (NPS storage), latin1, or utf8 (bytes"
            + " that a loader stored as UTF-8; other bytes fail with 22021). Rows with no table are always UTF-8."),
        // #1063 (session-settings 9.11): the same key in every SmartWire driver.
        new Prop("json_encoding", "auto", new String[] {"auto", "utf8", "latin9"},
            "Decode of a JSON, JSONB or JSONPATH value: auto (UTF-8, and LATIN9 when the bytes are not valid UTF-8;"
            + " never an error), utf8 (other bytes fail with 22021) or latin9."));

    /** Lower-case name or alias to the canonical name. */
    private static final java.util.Map<String, String> CANON = new java.util.HashMap<>();
    static {
        for (Prop pr : PROPS) {
            CANON.put(pr.name.toLowerCase(java.util.Locale.ROOT), pr.name);
            for (String a : pr.aliases) CANON.put(a.toLowerCase(java.util.Locale.ROOT), pr.name);
        }
    }

    /** #348: the canonical name of a key, matched without case, or null. */
    static String canonicalKey(String k) {
        return CANON.get(k.trim().toLowerCase(java.util.Locale.ROOT));
    }

    /** #348: the error for a key that no row of PROPS names. It names the
     *  key (cut and made printable) and a near match, never the value: a
     *  misspelt "pasword" key must not put the password in a log. */
    static IllegalArgumentException unknownKey(String k) {
        String shown = k.length() > 64 ? k.substring(0, 64) + "..." : k;
        shown = shown.replaceAll("[^\\x20-\\x7e]", "?");
        String best = null; int bestD = 3;
        for (String c : CANON.values()) {
            int d = distance(k.trim().toLowerCase(java.util.Locale.ROOT), c.toLowerCase(java.util.Locale.ROOT));
            if (d < bestD) { bestD = d; best = c; }
        }
        return new IllegalArgumentException("unknown connection property '" + shown + "'"
            + (best != null ? " (did you mean " + best + "?)" : "")
            + ". The driver refuses unknown keys so that a misspelt security setting cannot be dropped in silence."
            + " Driver.getPropertyInfo and the README list the keys.");
    }

    private static int distance(String a, String b) {
        int[] prev = new int[b.length() + 1], cur = new int[b.length() + 1];
        for (int j = 0; j <= b.length(); j++) prev[j] = j;
        for (int i = 1; i <= a.length(); i++) {
            cur[0] = i;
            for (int j = 1; j <= b.length(); j++)
                cur[j] = Math.min(Math.min(cur[j - 1] + 1, prev[j] + 1), prev[j - 1] + (a.charAt(i - 1) == b.charAt(j - 1) ? 0 : 1));
            int[] t = prev; prev = cur; cur = t;
        }
        return prev[b.length()];
    }

    /** Keys whose second copy is always refused, even with an equal value. */
    static final java.util.Set<String> SECURITY_KEYS = java.util.Set.of(
        "securityLevel", "sslVerify", "sslRootCert", "kerberos", "requireForwardSecrecy");

    /** #348 review: with keys matched without case, "sslverify=none" and
     *  "sslVerify=full" name one property, and the last one in iteration
     *  order would win in silence and could weaken TLS. So a second copy of
     *  a key (in the URL, in the Properties, or in both) is refused: always
     *  for a security key, and for any other key when the values differ.
     *  An equal value of a non-security key is allowed (DBeaver can send
     *  user in the URL and in the Properties). The error never shows a value. */
    private static void once(java.util.Map<String, String> seen, String rawKey, String v) {
        if (isSessionKey(rawKey)) return;   // SessionSettings refuses its own duplicates
        String k = canonicalKey(rawKey);
        if (k == null) return;              // apply() refuses the unknown key
        if (seen.containsKey(k)) {
            if (SECURITY_KEYS.contains(k))
                throw new IllegalArgumentException("connection property " + k + " is given more than once"
                    + " (keys match without case, in the URL and the Properties); a security property must be given once");
            if (!java.util.Objects.equals(seen.get(k), v))
                throw new IllegalArgumentException("connection property " + k + " is given more than once with different values"
                    + " (keys match without case, in the URL and the Properties); give it once");
        }
        seen.put(k, v);
    }

    private static boolean isSessionKey(String k) {
        return k.trim().toLowerCase(java.util.Locale.ROOT).startsWith(SessionSettings.PROPERTY_PREFIX);
    }

    /** #381: the session rows that the aliases above write, and every
     *  spelling of them, so that an alias and a session. key cannot both set
     *  one row (the second would replace the first in silence). */
    private static final java.util.Map<String, java.util.Set<String>> ALIAS_ROWS = java.util.Map.of(
        "query_timeout", java.util.Set.of("query_timeout", "statement_timeout"),
        "client_application_name", java.util.Set.of("client_application_name", "application_name", "client_name"));

    private static void aliasSession(Params p, String k, String row, String v) {
        // The same alias in the URL and the Properties: once() allows it only
        // with an equal value (DBeaver copies getPropertyInfo values back).
        if (p.aliasedRows.contains(row)) return;
        for (String have : p.session.keySet())
            if (ALIAS_ROWS.get(row).contains(have.trim().toLowerCase(java.util.Locale.ROOT)))
                throw new IllegalArgumentException("connection property " + k + " and session." + have
                    + " set one setting; it is given more than once, give it once");
        p.session.put(row, v);
        p.aliasedRows.add(row);
    }

    private static void apply(Params p, String rawKey, String v) {
        if (isSessionKey(rawKey)) {
            String name = rawKey.trim().substring(SessionSettings.PROPERTY_PREFIX.length()).trim().toLowerCase(java.util.Locale.ROOT);
            for (String row : p.aliasedRows)
                if (ALIAS_ROWS.get(row).contains(name))
                    throw new IllegalArgumentException("connection property " + rawKey.trim()
                        + " sets a setting that an alias (socketTimeout or ApplicationName) set already; it is given more than once, give it once");
            // #102: like every other URL key, the value is taken as written (no
            // percent-decoding); use Properties for a value with & or =.
            // #348: the prefix matches without case; SessionSettings matches
            // the setting name without case already.
            p.session.put(rawKey.trim().substring(SessionSettings.PROPERTY_PREFIX.length()), v);
            return;
        }
        // #348: keys were case-sensitive and an unknown key was ignored, so
        // "sslverify=full" or "securitylevel=3" gave a cleartext login with no
        // message. Now a key matches without case, and an unknown key fails
        // the connect before any network I/O.
        String k = canonicalKey(rawKey);
        if (k == null) {
            // #381 (owner decision): ssl stays refused. A tool that sends
            // ssl=true expects TLS; a silent drop gives a cleartext login.
            String low = rawKey.trim().toLowerCase(java.util.Locale.ROOT);
            if (low.equals("ssl") || low.equals("sslmode"))
                throw new IllegalArgumentException("connection property " + low + " is not supported: this driver has no ssl or sslMode key."
                    + " Use securityLevel=3 (only TLS) and sslVerify=ca or full (with sslRootCert) instead.");
            throw unknownKey(rawKey);
        }
        switch (k) {
            case "user": p.user = v; break;
            case "password": p.password = v; break;
            case "database": p.database = v; break;
            case "securityLevel": p.securityLevel = intIn(k, v, 0, 3); break;   // #381: no NumberFormatException text (it holds the value)
            case "krb5Keytab": p.krb5Keytab = v; break;
            // GH #3. sslRootCert implies sslVerify: naming a certificate to
            // trust and then not verifying against it would be nonsense.
            case "sslVerify": p.sslVerify = normaliseSslVerify(v); break;
            // Pinning a certificate implies chain validation against it. It
            // implies "ca" and NOT "full": stock appliance certificates carry
            // CN=dashDB with no subjectAltName, so silently choosing "full"
            // here would make every pinned connection fail on the name check.
            case "localDataDir": p.localDataDir = v; break;
            // #656: default false; an unload refuses an existing file.
            case "unloadTimestamp":
                if ("true".equalsIgnoreCase(v)) p.unloadTimestamp = true;
                else if ("false".equalsIgnoreCase(v)) p.unloadTimestamp = false;
                else throw new IllegalArgumentException("unloadTimestamp must be true or false");
                break;
            case "unloadOverwrite":
                if ("true".equalsIgnoreCase(v)) p.unloadOverwrite = true;
                else if ("false".equalsIgnoreCase(v)) p.unloadOverwrite = false;
                else throw new IllegalArgumentException("unloadOverwrite must be true or false");
                break;
            case "sslRootCert":
                // #463: an empty value (a tool template) is "not set".
                if (v == null || v.isEmpty()) { p.sslRootCert = null; break; }
                p.sslRootCert = v;
                if ("none".equals(p.sslVerify)) p.sslVerify = "ca";
                break;
            case "krb5Principal": p.krb5Principal = v; break;
            case "remoteSourceRewrite":
                if ("true".equalsIgnoreCase(v)) p.remoteSourceRewrite = true;
                else if ("false".equalsIgnoreCase(v)) p.remoteSourceRewrite = false;
                else throw new IllegalArgumentException("remoteSourceRewrite must be true or false (the given value is not shown)");
                break;
            case "batchLoad":
                if ("true".equalsIgnoreCase(v)) p.batchExternalTable = !p.batchOffGiven;
                else if ("false".equalsIgnoreCase(v)) { p.batchExternalTable = false; p.batchOffGiven = true; }
                else throw new IllegalArgumentException("batchLoad must be true or false (the given value is not shown)");
                break;
            case "batchLoadThreshold":
                p.batchLoadThreshold = intIn(k, v, 1, 2147483647);
                p.batchThresholdGiven = true;
                break;
            // Old name of #184: true meant "every batch", so it keeps a threshold of 1
            // unless the caller also gave batchLoadThreshold.
            case "batchExternalTable":
                if ("true".equalsIgnoreCase(v)) {
                    p.batchExternalTable = !p.batchOffGiven;   // false wins, in any key order
                    if (!p.batchThresholdGiven) p.batchLoadThreshold = 1;
                } else if ("false".equalsIgnoreCase(v)) { p.batchExternalTable = false; p.batchOffGiven = true; }
                else throw new IllegalArgumentException("batchExternalTable must be true or false (the given value is not shown)");
                break;
            // #257: keepalive values, checked here so a bad value costs no socket.
            case "tcpKeepAlive":
                if ("true".equalsIgnoreCase(v)) p.tcpKeepAlive = true;
                else if ("false".equalsIgnoreCase(v)) p.tcpKeepAlive = false;
                else throw new IllegalArgumentException("tcpKeepAlive must be true or false (the given value is not shown)");
                break;
            case "tcpKeepAliveIdle": p.tcpKeepAliveIdle = intIn(k, v, 1, 32767); break;
            case "tcpKeepAliveInterval": p.tcpKeepAliveInterval = intIn(k, v, 1, 32767); break;
            case "tcpKeepAliveCount": p.tcpKeepAliveCount = intIn(k, v, 1, 127); break;
            case "kerberos":
                if ("true".equalsIgnoreCase(v)) p.kerberos = true;
                else if ("false".equalsIgnoreCase(v)) p.kerberos = false;
                else throw new IllegalArgumentException("kerberos must be true or false (the given value is not shown)");
                break;
            case "requireForwardSecrecy":
                if ("true".equalsIgnoreCase(v)) p.requireForwardSecrecy = true;
                else if ("false".equalsIgnoreCase(v)) p.requireForwardSecrecy = false;
                else throw new IllegalArgumentException("requireForwardSecrecy must be true or false (the given value is not shown)");
                break;
            case "winSsoHelper": p.winSsoHelper = v; break;
            case "winSsoHelperPath": p.winSsoHelperPath = v; break;
            case "loginTimeout": p.loginTimeoutSeconds = intIn(k, v, 0, 2147483); break;
            case "drainTimeout": p.drainTimeoutSeconds = intIn(k, v, 1, 2147483); break;
            case "char_varchar_encoding": p.charVarcharEncoding = normaliseCharEncoding(v); break;   // #956
            case "json_encoding": p.jsonEncoding = normaliseJsonEncoding(v); break;   // #1063
            // #381: socketTimeout maps to query_timeout, NOT to a socket read
            // timeout. A read timeout closes the socket mid-query, and that can
            // restart NPS 7.2 (#188). query_timeout cancels and drains instead.
            case "socketTimeout": intIn(k, v, 0, 2147483); aliasSession(p, k, "query_timeout", v); break;
            case "ApplicationName": aliasSession(p, k, "client_application_name", v); break;
            default: throw unknownKey(rawKey);   // a PROPS row with no case here
        }
    }

    /** #257: an integer property in lo..hi (the Linux limits of the
     *  keepalive socket options), or an error that names the key. */
    private static int intIn(String k, String v, int lo, int hi) {
        int n;
        try { n = Integer.parseInt(v.trim()); }
        catch (NumberFormatException e) { throw new IllegalArgumentException(k + " must be a whole number of " + lo + ".." + hi + " (the given value is not shown)"); }
        // #381: no value in the error, also for a number: the key can be the wrong one.
        if (n < lo || n > hi) throw new IllegalArgumentException(k + " must be in " + lo + ".." + hi + " (the given value is not shown)");
        return n;
    }

    @Override
    public Connection connect(String url, Properties info) throws SQLException {
        if (!acceptsURL(url)) return null; // per JDBC contract: not our URL
        Params p;
        // #160: a bad property value is a SQLException for the caller, with the real message.
        try { p = parse(url, info); }
        catch (IllegalArgumentException e) { throw new SQLException("invalid connection property: " + e.getMessage(), "HY024", e); }
        // #597: NPS needs a database. With none, the login failed after the
        // socket opened, with a NullPointerException.
        if (p.database == null || p.database.isEmpty())
            throw new SQLException("no database: give it in the URL path (jdbc:smartwire://host:port/DATABASE)"
                + " or as the database property", "08001");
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
    /** #599: the parent of every driver logger, so a tool can set the driver log level. */
    @Override public Logger getParentLogger() {
        return Logger.getLogger("biz.smartassociates.smartwire.jdbc");
    }
    @Override
    public DriverPropertyInfo[] getPropertyInfo(String url, Properties info) {
        // #348: DBeaver builds its driver property dialog from this list. The
        // value is the one the URL or the Properties set (matched without
        // case), else the default. The password value is never returned.
        java.util.Map<String, String> given = new java.util.HashMap<>();
        if (url != null) {
            int q = url.indexOf('?');
            if (q >= 0) for (String kv : url.substring(q + 1).split("&")) {
                int eq = kv.indexOf('=');
                if (eq <= 0) continue;
                // #597: the decoded value, as connect() uses it; a bad escape shows the raw text.
                String k = kv.substring(0, eq), v = kv.substring(eq + 1);
                try { k = decode(k, "property name"); v = decode(v, "property value"); } catch (SQLException e) { /* connect() reports it */ }
                given.put(k.trim().toLowerCase(java.util.Locale.ROOT), v);
            }
        }
        if (info != null) for (String k : info.stringPropertyNames())
            given.put(k.trim().toLowerCase(java.util.Locale.ROOT), info.getProperty(k));
        java.util.List<DriverPropertyInfo> out = new java.util.ArrayList<>();
        for (Prop pr : PROPS) {
            String v = null;
            for (java.util.Map.Entry<String, String> e : given.entrySet())
                if (pr.name.equals(canonicalKey(e.getKey()))) v = e.getValue();
            if (v == null) v = pr.dflt;
            DriverPropertyInfo d = new DriverPropertyInfo(pr.name, "password".equals(pr.name) ? null : v);
            d.description = pr.description;
            d.choices = pr.choices == null ? null : pr.choices.clone();
            d.required = false;
            out.add(d);
        }
        // The session.<name> keys come from the session settings catalog, so
        // a new catalog row shows in the dialog with no driver change.
        try {
            for (SessionSettings.Row r : SessionSettings.shippedCatalog().rows) {
                if (!r.isActive) continue;
                String key = SessionSettings.PROPERTY_PREFIX + r.name;
                DriverPropertyInfo d = new DriverPropertyInfo(key, given.get(key.toLowerCase(java.util.Locale.ROOT)));
                d.description = "Session setting " + r.name + " (" + r.type + "), applied at connect.";
                d.choices = r.allowed == null ? null : r.allowed.toArray(new String[0]);
                out.add(d);
            }
        } catch (SQLException e) {
            // The catalog is missing from the jar: the connect fails with
            // the same error. List the other keys and say why session keys
            // are missing.
            java.util.logging.Logger.getLogger(SmartWireDriver.class.getName())
                .warning("getPropertyInfo: no session.* keys: " + e.getMessage());
        }
        return out.toArray(new DriverPropertyInfo[0]);
    }
}
