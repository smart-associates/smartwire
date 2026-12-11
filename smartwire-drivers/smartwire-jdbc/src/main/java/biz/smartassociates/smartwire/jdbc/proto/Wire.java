package biz.smartassociates.smartwire.jdbc.proto;

/**
 * Netezza (NPS) wire-protocol constants, as documented in the program's PROTOCOL.md
 * and verified live against both NPS generations (values cross-checked with
 * IBM's published nzpy/nzgo drivers). Language-agnostic values —
 * this class is the single source of truth the connection layer builds on.
 *
 * THE UNIVERSAL CLIENT TYPE (verified live NPS 7.2.1.11 + 11.2.1.10): announce as one of
 * the "blessed" client types and NPS treats us as a trusted client on EVERY
 * generation — external tables, the ANALYZE prepare, and result decoding all
 * work through one code path with no server-version detection, no literal
 * rewriting, no ANALYZE skip. Since #107 this driver announces
 * {@link #CLIENT_TYPE_ODBC} (type 2): type 3 gets the Kerberos GSS exchange,
 * which NPS ends without an AP-REP. An ODBC session refuses
 * {@code REMOTESOURCE 'jdbc'} (measured on NPS 7.2 and 11.2), so the driver
 * rewrites that option value to 'odbc' (see RemoteSource).
 *
 * IMPORTANT: the client type is ONE integer in the handshake — it is NOT the
 * ODBC/JDBC product stack. It changes nothing on the wire: transport, packet
 * framing and dbos-tuple decoding are byte-identical whether we announce 2
 * (odbc), 3 (jdbc) or 12 (golang). There is NO performance or packet-overhead
 * difference — that overhead belongs to the actual ODBC driver manager, which
 * a pure-Java socket driver never touches. Types 2 and 3 are equally blessed
 * for data; only type 2 gets a Kerberos exchange whose server is verified
 * (#107). Each type needs its own REMOTESOURCE literal.
 */
public final class Wire {
    private Wire() {}

    /** Default NPS SQL port. */
    public static final int DEFAULT_PORT = 5480;

    // ---- Handshake connection-protocol versions (negotiate 6 down to 2) ----
    public static final int CP_VERSION_2 = 2;
    public static final int CP_VERSION_3 = 3;
    public static final int CP_VERSION_4 = 4;
    public static final int CP_VERSION_5 = 5;
    public static final int CP_VERSION_6 = 6;

    // ---- HSV2 handshake opcodes (int16, sent as opcode + payload) ----
    public static final int HSV2_INVALID_OPCODE       = 0;
    public static final int HSV2_CLIENT_BEGIN         = 1;
    public static final int HSV2_DB                   = 2;
    public static final int HSV2_USER                 = 3;
    public static final int HSV2_OPTIONS              = 4;
    public static final int HSV2_TTY                  = 5;
    public static final int HSV2_REMOTE_PID           = 6;
    public static final int HSV2_PRIOR_PID            = 7;
    public static final int HSV2_CLIENT_TYPE          = 8;
    public static final int HSV2_PROTOCOL             = 9;
    public static final int HSV2_HOSTCASE             = 10;
    public static final int HSV2_SSL_NEGOTIATE        = 11;
    public static final int HSV2_SSL_CONNECT          = 12;
    public static final int HSV2_APPNAME              = 13;
    public static final int HSV2_CLIENT_OS            = 14;
    public static final int HSV2_CLIENT_HOST_NAME     = 15;
    public static final int HSV2_CLIENT_OS_USER       = 16;
    public static final int HSV2_64BIT_VARLENA_ENABLED = 17;
    public static final int HSV2_CLIENT_DONE          = 1000;
    public static final int HSV2_SERVER_BEGIN         = 1001;
    public static final int HSV2_PWD                  = 1002;
    public static final int HSV2_SERVER_DONE          = 2000;

    // ---- Client types (from NPS server error messages, verified) ----
    public static final int CLIENT_TYPE_NPS     = 0;
    public static final int CLIENT_TYPE_NZSQL   = 1;
    public static final int CLIENT_TYPE_ODBC    = 2;  // <-- this driver announces THIS (#107)
    public static final int CLIENT_TYPE_JDBC    = 3;  // gets Kerberos GSS (code 7), no AP-REP on NPS 7.2/11.2
    public static final int CLIENT_TYPE_GOLANG  = 12;
    public static final int CLIENT_TYPE_PYTHON  = 13;
    public static final int CLIENT_TYPE_CYCLOPS = 15;

    // ---- Authentication request types (int32 after handshake) ----
    public static final int AUTH_REQ_OK       = 0;
    public static final int AUTH_REQ_KRB4     = 1;
    public static final int AUTH_REQ_KRB5     = 2;
    public static final int AUTH_REQ_PASSWORD = 3; // plaintext
    public static final int AUTH_REQ_CRYPT    = 4;
    public static final int AUTH_REQ_MD5      = 5;
    public static final int AUTH_REQ_SHA256   = 6;

    // ---- Client version string: MUST begin with the word "Release" ----
    public static final String CLIENT_VERSION = "Release 12.0.5.0";

    // ---- securityLevel values ----
    public static final int SEC_PREFER_UNSECURED = 0;
    public static final int SEC_ONLY_UNSECURED   = 1;
    public static final int SEC_PREFER_SECURED   = 2;
    public static final int SEC_ONLY_SECURED     = 3;

    /**
     * Type OIDs (subset). CHAR/BPCHAR/VARCHAR are LATIN9 on the wire;
     * NCHAR/NVARCHAR/TEXT/JSON are UTF-8. See {@code Latin9}.
     */
    public static final int OID_CHAR = 18, OID_INT8 = 20, OID_INT2 = 21,
            OID_INT4 = 23, OID_TEXT = 25, OID_FLOAT4 = 700, OID_FLOAT8 = 701,
            OID_ABSTIME = 702, OID_BPCHAR = 1042, OID_VARCHAR = 1043,
            OID_DATE = 1082, OID_TIME = 1083, OID_TIMESTAMP = 1114,
            OID_NUMERIC = 1700, OID_NCHAR = 2522, OID_NVARCHAR = 2530,
            OID_BOOL = 16, OID_BYTEA = 17,
            // #1044: NPS 11.x sends these to a client of release 11.0.10 or
            // later (SET CLIENT_VERSION, #1024). The values are UTF-8 text.
            OID_JSON = 2652, OID_JSONB = 2653, OID_JSONPATH = 2654;
}
