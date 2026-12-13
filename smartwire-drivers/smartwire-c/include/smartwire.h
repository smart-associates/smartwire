/*
 * smartwire.h — Smart Associates open-source C client library for IBM Netezza
 * (NPS). The "libpq of Netezza": a single .c/.h pair implementing the NPS
 * wire protocol natively, with no ODBC, no IBM binaries, and no
 * dependencies beyond the system OpenSSL (TLS only; build with
 * -DSMARTWIRE_NO_TLS to drop even that).
 *
 * Intended both for direct C/C++ use and as the FFI foundation for
 * languages that should not reimplement the wire protocol (PHP, Lua, Nim,
 * legacy Python...). Every function is blocking and every handle is used
 * from one thread at a time — the protocol itself is strictly
 * request/response.
 *
 * Verified live against NPS 7.2 (CP_VERSION 3, MD5 auth) and NPS 11.2
 * (CP_VERSION 5, SHA-256 auth). See the program's PROTOCOL.md for the
 * byte-level wire specification.
 *
 * Result values are UTF-8 C strings rendered exactly as the appliance's
 * text format; a NULL pointer represents SQL NULL. CHAR/VARCHAR table
 * columns arrive in the bytes the database stores, LATIN9 by default, and
 * are transcoded; smartwire_opts.char_varchar_encoding selects LATIN1 or
 * UTF-8 instead (#948).
 *
 *   char err[512];
 *   smartwire_conn *c = smartwire_connect("nps-host", 5480, "DEVELOPMENT", "admin",
 *                           "secret", 0, err, sizeof err);
 *   if (!c) { fprintf(stderr, "%s\n", err); return 1; }
 *
 *   smartwire_result *r = smartwire_query(c, "SELECT id, name FROM customers");
 *   if (!r) { fprintf(stderr, "%s\n", smartwire_error(c)); }
 *   for (int i = 0; i < smartwire_nrows(r); i++)
 *       printf("%s | %s\n", smartwire_value(r, i, 0),
 *              smartwire_value(r, i, 1) ? smartwire_value(r, i, 1) : "NULL");
 *   smartwire_result_free(r);
 *   smartwire_close(c);
 */

#ifndef SMARTWIRE_H
#define SMARTWIRE_H

#ifdef __cplusplus
extern "C" {
#endif

#include <stddef.h>

#define SMARTWIRE_VERSION "0.2.15"

/*
 * The version compiled INTO the shared library. Package verification needs a
 * runtime symbol: SMARTWIRE_VERSION above is a header macro, so it reports
 * what the caller was compiled against, not which libsmartwire.so/dylib/dll
 * the installer actually placed on disk.
 */
const char *smartwire_libversion(void);

/* An open connection. Opaque; one in-flight statement at a time. */
typedef struct smartwire_conn smartwire_conn;

/* A fully-fetched result set. Opaque; free with smartwire_result_free(). */
typedef struct smartwire_result smartwire_result;

/*
 * Open a connection.
 *   security_level: 0 prefer unsecured (default), 1 only unsecured,
 *                   2 prefer TLS, 3 only TLS. TLS accepts the appliance's
 *                   self-signed certificate (including the weak ones old
 *                   NPS 7 racks present) — the deployment goal is wire
 *                   encryption, matching every reference Netezza client.
 * Returns NULL on failure and writes a human-readable reason into errbuf.
 */
smartwire_conn *smartwire_connect(const char *host, int port, const char *database,
                    const char *user, const char *password,
                    int security_level, char *errbuf, size_t errlen);

/*
 * Open a connection authenticating with Kerberos instead of a password, using
 * the ambient credential cache (whatever kinit populated, honouring
 * KRB5CCNAME) — exactly what nzsql does after a kinit.
 *
 * `host` MUST be the appliance's fully-qualified name as it appears in the
 * appliance's own keytab: it is also the host component of the service
 * principal netezza/<host>@<REALM> this call requests a ticket for. An IP or a
 * short name gets "Server not found in Kerberos database" from the KDC.
 *
 * Kerberos is a RUNTIME capability: the system GSSAPI library is dlopen()ed on
 * the first such call, so libsmartwire builds and runs on hosts with no
 * Kerberos runtime at all (the package declares no Kerberos dependency). If it
 * is missing, this call fails with the name of the package to install.
 *
 * Both auth codes an appliance may offer are handled: legacy KRB5 (2, the MIT
 * krb5_sendauth exchange — what smartwire is offered in practice, since it
 * announces client type ODBC) and GSSAPI (7).
 *
 * Returns NULL on failure and writes a human-readable reason into errbuf —
 * including an explicit "run kinit" when there is no ticket.
 */
smartwire_conn *smartwire_connect_kerberos(const char *host, int port, const char *database,
                    const char *user, int security_level, char *errbuf, size_t errlen);

/*
 * Connection options — the extensible form of the two calls above.
 *
 * The positional calls cannot grow without breaking every caller and the
 * shared-library ABI, so anything added after 0.1.0 lands here instead. Zero
 * the struct and set only what you need: every field's 0/NULL default is the
 * behaviour of the positional calls, so smartwire_connect_opts() with
 * host/port/database/user/password set is exactly smartwire_connect().
 *
 *   memset(&o, 0, sizeof o);          -- ALWAYS: new fields must default to
 *   o.host = "..."; ...                  the old behaviour for old callers.
 *   o.ssl_verify = "ca";
 *   o.ssl_root_cert = "/etc/smartwire/appliance.pem";
 */
typedef struct {
    const char *host;          /* appliance host; FQDN required when kerberos=1 */
    int         port;          /* 1..65535; 0 or more than 65535 is refused (#747) */
    const char *database;
    const char *user;
    const char *password;      /* ignored when kerberos = 1 */
    int         security_level; /* 0 prefer unsecured .. 3 only TLS (see above) */
    int         kerberos;      /* 1 = Kerberos instead of a password */

    /*
     * TLS certificate verification (GH #3). Default (NULL) is "none":
     * unchanged behaviour, because appliances ship SELF-SIGNED certificates and
     * verifying by default would break every existing security_level 2/3
     * connection on upgrade. Without verification TLS gives confidentiality
     * against a passive observer but NO protection against an active
     * man-in-the-middle, so the library warns once per process when TLS is
     * negotiated unverified.
     *
     *   "none" -- encrypt, do not verify (default)
     *   "ca"   -- validate the chain against ssl_root_cert (or the system
     *             trust store if unset). THIS is the mode that works on a
     *             stock appliance.
     *   "full" -- "ca" plus hostname checking. A stock appliance certificate is
     *             CN=dashDB with NO subjectAltName, so "full" CANNOT pass
     *             against an unmodified appliance; it is for sites that have
     *             replaced the certificate with one carrying a correct SAN.
     *             This is why the option is a three-way and not a boolean: a
     *             boolean "verify" would offer a secure mode that is
     *             impossible to use, pushing people back to no verification.
     *
     * "ca", "full" or an ssl_root_cert also REQUIRE TLS (#39): a cleartext 'N'
     * answer to the TLS request fails the connect at every security_level,
     * because that answer is unauthenticated and an on-path attacker can send it.
     */
    const char *ssl_verify;
    /* PEM file holding the appliance certificate or its issuing CA. Setting it
     * implies ssl_verify = "ca" (never "full"). Copy the appliance's own
     * certificate from <data-dir>/security/server-cert.pem: pinning the leaf
     * defeats an active man-in-the-middle and makes the hostname check largely
     * redundant. */
    const char *ssl_root_cert;

    /*
     * External-table local file containment (GH #5). NULL = unchanged: the
     * driver reads and writes whatever local path the appliance names. Set it
     * and the driver refuses any external-table path that resolves outside
     * this directory.
     *
     * Honest threat model: the path arrives in the appliance's external-table
     * handshake, echoed from the caller's OWN DATAOBJECT clause, so under the
     * normal trust model it is not attacker-controlled and this is NOT a live
     * vulnerability. It is defence-in-depth against a COMPROMISED OR SPOOFED
     * appliance -- a real scenario precisely because TLS verification is off by
     * default, which lets a man-in-the-middle choose these paths.
     */
    const char *local_data_dir;

    /*
     * TCP keepalive (#257). NPS sends no signal when a connection dies, so an
     * idle connection (a pool, a gap between statements, a firewall or NAT
     * that drops idle flows) learns of the loss only at the next statement,
     * and a blocking read can wait for a long time. Keepalive finds a dead
     * peer at almost no cost. It is ON by default, with the same names and
     * defaults as the Python driver. memset(&o, 0, sizeof o) gives the
     * defaults, so a caller that never sets these fields gets keepalive. These
 * fields are read ONLY by smartwire_connect_opts2() (see below), which takes
 * the size of the struct. The older entry points never read them, so a
 * program built against the 0.2.8 header stays safe.
     *
     *   tcp_keepalive           0 or 1: on (default); -1: off
     *   tcp_keepalive_idle      seconds of idle time before the first probe;
     *                           0 = 60; allowed 1..32767
     *   tcp_keepalive_interval  seconds between probes; 0 = 15; 1..32767
     *   tcp_keepalive_count     probes without an answer before the OS drops
     *                           the link; 0 = 4; 1..127
     *
     * A dead peer is then found in about 2 minutes (60 + 4 x 15 s). A statement
     * in flight reports a lost connection; a COMMIT in flight reports that
     * its outcome is unknown. A value out of range fails the connect.
     *
     * Platform limits: Linux sets all three with TCP_KEEPIDLE, TCP_KEEPINTVL
     * and TCP_KEEPCNT. macOS sets the idle time with TCP_KEEPALIVE and the
     * other two with TCP_KEEPINTVL and TCP_KEEPCNT. A platform that lacks one
     * of these options cannot honour a non-default value for it: the connect
     * fails with a clear error, and the default is applied without it (the OS
     * value stays). This library has no Windows port.
     */
    int tcp_keepalive;
    int tcp_keepalive_idle;
    int tcp_keepalive_interval;
    int tcp_keepalive_count;

    /*
     * (#948, after 0.2.10) The decode of CHAR, VARCHAR and VARFIXEDCHAR table
     * columns (also an untyped literal in a query with FROM, OID 705,
     * which NPS sends as VARCHAR in the database encoding, and since
     * 0.2.12 the field type UNKNOWN). An NPS database keeps these types in one byte per character,
     * normally LATIN9. Some sites store LATIN1 text, or the raw UTF-8 bytes
     * of an application, in them; the LATIN9 decode then gives wrong
     * characters with no error. NCHAR and NVARCHAR are always UTF-8.
     * (#1063) JSON, JSONB and JSONPATH follow json_encoding (below).
     * (#1005) The library checks them under every setting: an NCHAR or
     * NVARCHAR value, or a value of a
     * text-format row (a query with no FROM), whose bytes are not valid
     * UTF-8 fails the statement in the same way as below, with
     * "(SQLSTATE 22021)" and the column. The error alone does not fail an
     * open transaction; a server error that follows does.
     *
     *   NULL                                  LATIN9 (ISO 8859-15), the default
     *   "latin9", "latin-9", "iso-8859-15"    LATIN9
     *   "latin1", "latin", "iso-8859-1"       LATIN1 (ISO 8859-1)
     *   "utf8", "utf-8"                       UTF-8
     *
     * The match ignores case. Any other value (also "") fails the connect
     * before any network I/O. Under UTF-8, a value whose bytes are not valid
     * UTF-8 fails the statement with an error that names the column and
     * "(SQLSTATE 22021)". The value never becomes NULL, an empty string or a
     * replacement character. The library reads the server answer to its end
     * first, so the connection stays usable. A server error that follows
     * comes first, with its SQLSTATE, and the decode error follows after
     * "; also: ". In a stream, smartwire_stream_next() returns -1 only after
     * it has read the rest of the statement (no cancel), so a bad byte early
     * in a big stream blocks for the whole transfer.
     *
     * Only smartwire_connect_opts2() reads this field, and only when
     * opts_size covers it. The older entry points use LATIN9.
     */
    const char *char_varchar_encoding;

    /*
     * (#981, after 0.2.11) Session settings of this connection: a list of
     * name, value pairs that ends with a NULL name, for example
     *
     *     const char *const sess[] = { "time_zone", "Europe/Warsaw",
     *                                  "priority", "low", NULL };
     *     opts.session = sess;
     *
     * The names and the rules are the catalog session-settings.json (the
     * library carries a copy); docs/session-settings.md is the contract.
     * Four sources give settings, lowest first: the machine file
     * /etc/smartwire/session.conf, the user file ~/.smartwire/session.conf,
     * the environment variables SMARTWIRE_SESSION_<NAME>, and this field.
     * A higher source replaces the value of a lower one, setting by
     * setting. The files and the environment apply to EVERY connect entry
     * point; only smartwire_connect_opts2() reads this field, and only when
     * opts_size covers it. SMARTWIRE_SESSION_MACHINE_FILE and
     * SMARTWIRE_SESSION_USER_FILE replace the file paths (an empty value
     * switches the file off). SMARTWIRE_SESSION_CATALOG names a site
     * catalog that replaces or adds rows.
     *
     * The library checks every name, value and file before any network
     * I/O. An unknown name, an inactive row, a bad value, a name given
     * twice in one source, or a file that is not safe (a symbolic link,
     * group-writable or world-writable, or the wrong owner) fails the
     * connect, and no socket opens. After the login the library runs one
     * SET statement for each setting, in the rule_order of the catalog. A
     * failed SET closes the connection and fails the connect with the
     * setting name, the server text and the source. No setting given means
     * no extra statement. query_timeout (seconds) is the default of
     * smartwire_set_query_timeout(), which replaces it.
     *
     * An older library ignores this field and connects with no setting.
     * Before you rely on it, check that smartwire_libversion() (the
     * library that is loaded, not this header) is 0.2.12 or later.
     */
    const char *const *session;

    /*
     * (#1063, after 0.2.11) The decode of JSON, JSONB and JSONPATH values.
     * NPS 11.2 has no fixed wire encoding for these types (measured): when
     * every character of a value exists in LATIN9, the server sends the
     * value in LATIN9; when one character does not, it sends the UTF-8
     * bytes of the whole value. The wire has no marker.
     *
     *   NULL, "auto"                          UTF-8 when the bytes are valid
     *                                         UTF-8, else LATIN9. Never an
     *                                         error. The default.
     *   "utf8", "utf-8"                       UTF-8 only: other bytes fail the
     *                                         statement with "(SQLSTATE
     *                                         22021)" and the column, as for
     *                                         NVARCHAR
     *   "latin9", "latin-9", "iso-8859-15"    LATIN9 only (never an error)
     *
     * The match ignores case. Any other value (also "") fails the connect
     * before any network I/O. Limit of the server under auto: a LATIN9
     * value whose bytes are also valid UTF-8 (for example the two
     * characters of the bytes c3 a9) reads as the UTF-8 character. The
     * bytes cannot show this case. NCHAR and NVARCHAR stay strict UTF-8;
     * CHAR and VARCHAR follow char_varchar_encoding. NPS 7.2 has no JSON
     * types.
     *
     * Only smartwire_connect_opts2() reads this field, and only when
     * opts_size covers it. The older entry points use auto.
     */
    const char *json_encoding;
} smartwire_opts;

/*
 * (#656) Unload overwrite policy. An unload (an external table that writes a
 * client file) creates a NEW file by default and fails when the file exists
 * already: the existing file keeps its content, and no partial file appears.
 * A FIFO that exists is still allowed. A load log file is not data and is
 * still replaced. on = 1 lets an unload replace an existing file; on = 0
 * restores the default. Returns 0, or -1 for a NULL connection. This is a
 * function and not a smartwire_opts field, so the size of that struct does
 * not change.
 */
int smartwire_set_unload_overwrite(smartwire_conn *c, int on);

/*
 * (#656) Unload timestamp option, off by default. With on = 1, an unload to
 * a name that is taken writes NAME.YYYYMMDD-HHMMSS (local time) instead,
 * then NAME.YYYYMMDD-HHMMSS.2, .3 and so on. Each name is created
 * exclusively and no symlink is followed. A notice and a WARNING on stderr
 * name the new file. When unload_overwrite is also on, overwrite wins.
 * Returns 0, or -1 for a NULL connection.
 */
int smartwire_set_unload_timestamp(smartwire_conn *c, int on);

/*
 * Open a connection from an options struct. Returns NULL on failure and writes
 * a human-readable reason into errbuf.
 */
smartwire_conn *smartwire_connect_opts(const smartwire_opts *opts,
                    char *errbuf, size_t errlen);

/*
 * (#134) Connect flags for smartwire_connect_opts_flags().
 *
 * SMARTWIRE_REQUIRE_FORWARD_SECRECY: refuse a TLS session without forward
 * secrecy. NPS 7.2 picks TLS 1.2 with a static RSA key exchange (for example
 * AES256-SHA256): anyone who records the session and later gets the server's
 * RSA private key can decrypt it. With this flag the library closes such a
 * session right after the TLS handshake, BEFORE it sends the user name, the
 * password or a Kerberos token, and the connect fails with an error that
 * names the protocol and the cipher. TLS 1.3 and TLS 1.2 ECDHE/DHE sessions
 * are forward secret. The flag also demands TLS, because cleartext is worse:
 * at security_level 0 ("prefer unsecured") it ASKS for TLS like level 2;
 * when the server declines TLS, the connect fails before the USER message;
 * security_level 1 (never TLS) fails before any network I/O.
 *
 * Without the flag, a non-forward-secret session connects and the library
 * writes ONE warning per connection to stderr (the same channel as the
 * unverified-TLS warning). smartwire_tls_forward_secret() gives the same
 * fact to the program.
 */
#define SMARTWIRE_REQUIRE_FORWARD_SECRECY 0x1u

/*
 * smartwire_connect_opts() plus flags (SMARTWIRE_REQUIRE_FORWARD_SECRECY).
 * flags = 0 is exactly smartwire_connect_opts(). An unknown flag bit fails
 * the connect, so a program built for a newer library cannot lose a
 * protection without notice. This is a new function and not a new field of
 * smartwire_opts: the caller allocates that struct, so a bigger struct would
 * make the library read past the struct of a program built against an older
 * header.
 */
smartwire_conn *smartwire_connect_opts_flags(const smartwire_opts *opts,
                    unsigned int flags, char *errbuf, size_t errlen);

/*
 * (0.2.9, #257) Connect from an options struct of a stated size. 0.2.8 is
 * released and its header has a shorter smartwire_opts, so the library must
 * never assume the size of the caller's struct. opts_size is sizeof(*opts) in
 * the caller's header. The library reads the keepalive fields only when
 * opts_size covers all four of them; otherwise they take the defaults.
 * smartwire_connect_opts() and smartwire_connect_opts_flags() read only the
 * 0.2.8 fields and always use the keepalive defaults. Pass sizeof(smartwire_opts)
 * here to set keepalive. (#948) The library reads char_varchar_encoding only
 * when opts_size covers it; a smaller struct gets LATIN9. (#981) The same
 * holds for session: a smaller struct gives no connection settings. (#1063)
 * And for json_encoding: a smaller struct gets auto.
 */
smartwire_conn *smartwire_connect_opts2(const smartwire_opts *opts, size_t opts_size,
                    unsigned int flags, char *errbuf, size_t errlen);

/*
 * The PEM text of the certificate the appliance presented on THIS connection,
 * or NULL when the session is not TLS (or the library was built
 * -DSMARTWIRE_NO_TLS). Caller frees with smartwire_free_string().
 *
 * This exists to make ssl_verify="ca" actually adoptable. Pinning needs the
 * appliance's certificate in a local file, and the documented way to get it is
 * to copy <data-dir>/security/server-cert.pem off the appliance — which needs
 * shell access to the appliance that most people running the driver do not
 * have. This returns the same certificate over the connection they already
 * have:
 *
 *   1. connect once with the default ssl_verify="none" and security_level 2
 *   2. write this PEM to a file
 *   3. reconnect with ssl_verify="ca" + ssl_root_cert=<that file>
 *
 * Step 1 is UNVERIFIED, so treat the result as trust-on-first-use: it is only
 * as trustworthy as the network at that moment. Verify the fingerprint out of
 * band before pinning it in production.
 */
char *smartwire_tls_peer_cert_pem(smartwire_conn *c);

/*
 * (#134) The TLS session of this connection. The strings are static and stay
 * valid for the life of the process; do not free them.
 *   smartwire_tls_protocol(): "TLSv1.2", "TLSv1.3", ... or NULL without TLS.
 *   smartwire_tls_cipher():   the OpenSSL cipher name, for example
 *                             "AES256-SHA256", or NULL without TLS.
 *   smartwire_tls_forward_secret(): 1 when the key exchange is forward secret
 *       (TLS 1.3, or TLS 1.2 ECDHE/DHE), 0 when it is not (static RSA, PSK),
 *       -1 when the session is not TLS (or c is NULL, or the library was
 *       built -DSMARTWIRE_NO_TLS).
 */
const char *smartwire_tls_protocol(const smartwire_conn *c);
const char *smartwire_tls_cipher(const smartwire_conn *c);
int smartwire_tls_forward_secret(const smartwire_conn *c);

/*
 * (#188) Statement timeout, in milliseconds; 0 (the default) = none. When a
 * statement runs longer, the library does NOT close the socket (NPS 7.2
 * aborts and restarts the whole system when a client closes its socket while
 * a query runs). It:
 *   1. sends the NPS CancelRequest on a new socket and waits (at most 5 s)
 *      until the server closes that socket;
 *   2. reads the rest of the answer to ReadyForQuery within ONE deadline of
 *      10 s, and drops it; at 5 s without the end it sends the cancel once
 *      more (a cancel can be lost);
 *   3. closes the connection only if 1 or 2 fails.
 * The call then fails with "query timed out after N ms and was cancelled:
 * <server error>" and the connection stays usable. A statement that ends
 * before the cancel takes effect returns its result. If the cancelled call
 * itself opened a transaction ("BEGIN; ..."), the library rolls it back; a
 * transaction the caller opened earlier stays failed until the caller's
 * ROLLBACK. The cancel key goes in plaintext also on a TLS session (NPS has
 * no TLS cancel).
 */
void smartwire_set_query_timeout(smartwire_conn *c, int timeout_ms);

/*
 * (B2) Load guard. A bulk load runs "INSERT ... FROM EXTERNAL '<file>' ...
 * USING (REMOTESOURCE ...)": the server asks the client for the file. Call
 * smartwire_load_guard_begin() before that statement, with the load file
 * (it must exist, a regular file) and the load's own private work
 * directory. Until smartwire_load_guard_end() the library:
 *   - serves only that file (same device and inode; a link or another file
 *     is refused, nothing is read, and the statement fails),
 *   - refuses every unload (the bytes go to a null sink; the statement fails),
 *   - writes the server's log files (.nzlog, .nzbad) only into the work
 *     directory, with mode 0600, never overwriting; local_data_dir is not
 *     used for them. A log that cannot be written is skipped with a warning.
 * The guard replaces the local_data_dir check for the guarded statement.
 * The guard stays set until smartwire_load_guard_end() (it fails closed): a
 * statement that fails, or a caller that forgets the end call, leaves it on, and
 * every later file request or unload on the connection is refused.
 * Returns 0, or -1 with smartwire_error() set.
 */
int smartwire_load_guard_begin(smartwire_conn *c, const char *file, const char *workdir);

/*
 * (B2) End the guard. Returns 1 when the server read the load file to its
 * end, 0 when it never did (the caller must treat a load whose count comes
 * from a file that the server never read as an error), -1 when no guard was
 * set.
 */
int smartwire_load_guard_end(smartwire_conn *c);

/*
 * (#188) Cancel the statement that runs on c. Thread-safe: call it from
 * ANOTHER thread while the query thread waits. It does not touch the
 * connection's socket and never waits for the query thread: it takes only a
 * small internal cancel lock, sends the CancelRequest on a new socket to the
 * address of the connection, and waits (at most 5 s) until the server closed
 * that socket. The query call then fails with "statement cancelled by
 * smartwire_cancel(): <server error>" after the drain of step 2 above, and
 * the connection stays usable. If the server loses the cancel, the query
 * thread sends it once more at half the drain deadline. Returns 0 when the
 * request was sent, 1 when no statement runs (nothing is sent), -1 on an
 * error (errbuf, may be NULL).
 * smartwire_close() waits for a smartwire_cancel() in flight. Do not call
 * smartwire_close() while another thread is inside a call on c: cancel, let
 * that call return, then close.
 */
int smartwire_cancel(smartwire_conn *c, char *errbuf, size_t errlen);

/*
 * (0.2.12, #1065) No cancel after the complete answer. A CancelRequest that
 * reaches NPS after the end of a statement, while a transaction is open,
 * aborts that transaction (measured on NPS 11.2). So the query timeout and
 * smartwire_cancel() send the request at once only when the query thread
 * waits for the server (or an external-table load sends its file, or a
 * cancel of this statement went out before). When bytes of the answer are
 * already received, the library HOLDS the cancel and reads on. It sends the
 * held cancel at the first of these events: the reader finds no byte for
 * 5 ms; 8 MiB read; 1 s of reading; 30 s of wall-clock time (a timer
 * thread of the library, so the bound also holds when the caller does not
 * read, for example a paused stream). When the reader reads the end of the
 * answer first, the held cancel is void, nothing is sent, and the call
 * returns its result.
 *   - smartwire_cancel() returns 0 also when it holds the cancel. A later
 *     send failure of a held cancel is a WARNING on stderr, and the
 *     statement runs on. It returns 1 when the reader has read the end of
 *     the answer already.
 *   - A cancel can still cross a complete answer (for example at the 30 s
 *     bound). In a transaction the server then sends a late error. The
 *     library reads it (it waits at most 0.5 s at the end of the call, and
 *     looks again before the next statement), so no later statement reads
 *     it as its own answer. The call fails as a cancelled call (the server
 *     text gives SQLSTATE 57014), the transaction is FAILED, and the
 *     connection stays open. The next statement fails with 25P02, and a
 *     COMMIT is rolled back and fails with 40000. ROLLBACK works.
 *
 * smartwire_cancel_signal() is the form for a signal handler: it only sets
 * an atomic flag (async-signal-safe: no lock, no memory, no I/O). The query
 * thread takes the flag at its next read or within 200 ms and then cancels
 * as above. A flag that is set while no statement runs is dropped at the
 * start of the next statement. While no call runs on c (a paused stream),
 * the flag waits for the next call on c. Returns 0, or -1 for NULL.
 */
int smartwire_cancel_signal(smartwire_conn *c);

/* Free a string returned by this library (e.g. smartwire_tls_peer_cert_pem). */
void smartwire_free_string(char *s);

/* Close and free the connection. Safe on NULL. A second call on the same
 * handle is undefined (the handle is freed).
 * (#153) Called from a notice callback, it closes the socket and marks the
 * connection closed but does NOT free the handle: the running call returns
 * its value, smartwire_error() stays readable, and every later call fails
 * with "connection closed". The caller must still call smartwire_close()
 * once more, outside the callback, to free the handle. */
void smartwire_close(smartwire_conn *c);

/*
 * Run a SQL statement.
 * Row-returning statements give a result set (possibly with zero rows).
 * DDL/DML give an EMPTY result set (0 columns) — read smartwire_update_count().
 * Returns NULL on server or I/O error — read smartwire_error(c); the connection
 * remains usable after a server error (the driver drains to ready).
 * (#153) An I/O error, or a message that cannot be decoded, before the server
 * is ready again CLOSES the connection: the error ends with "; connection
 * closed", and every later call fails with "connection closed". Before, the
 * next calls read the rest of the broken answer as their own. The server
 * rolls back an open transaction when the session ends.
 * (#264) Before that close, the library sends a CancelRequest and waits until
 * the server has applied it: NPS 7.2 restarts when a client closes its socket
 * under a running query. When the failing message was read whole (an
 * external-table parser abort 'x', a whole frame of a type that has no place
 * in an answer), the library cancels the statement, reads the answer to its
 * end and KEEPS the connection: the call returns NULL, the error ends with
 * "the connection stays open", and an open transaction becomes FAILED.
 *
 * Changed in 0.2.8 (#153). Each of these returned success before and now
 * returns NULL with an error:
 *   - Empty or blank SQL ("" or only white space): refused, nothing is sent.
 *     Before, it succeeded and left the connection one answer out of step.
 *     Comment-only SQL ("-- c") is still sent and gives an empty result.
 *   - Any statement after a statement error inside a transaction (BEGIN ...):
 *     refused, not sent, error text with "SQLSTATE 25P02". NPS ignores such
 *     statements and answered them with a success tag. Only ROLLBACK is sent.
 *   - COMMIT of such a failed transaction: the library sends ROLLBACK in its
 *     place and returns NULL with "SQLSTATE 40000". NPS answers COMMIT with a
 *     success tag there, but commits nothing.
 *   - A statement that NPS answers with the tag "*ABORT STATE*".
 * Changed in 0.2.9:
 *   - (#251) SQL text that STARTS with COMMIT, COMMIT WORK or END, and
 *     whose first statement the server answers with the tag ROLLBACK,
 *     returns NULL with "rolled back, not committed ... (SQLSTATE 40000)".
 *     The library does not split SQL text into statements, so this rule
 *     looks only at the first statement: in "SELECT 1; COMMIT" a ROLLBACK
 *     tag of the COMMIT is not checked (NPS does not send that tag; the
 *     "COMMIT ignored" rule below covers the case that NPS does send).
 *     SQL text that starts with COMMIT or END and whose answer breaks off
 *     (a lost connection, a broken message) returns NULL with "commit
 *     outcome unknown ... (SQLSTATE 08007)": it may or may not have
 *     committed.
 *   - (#282) A COMMIT anywhere in the SQL text whose own answer carries a
 *     notice that contains "COMMIT ignored" (any case) returns NULL with
 *     "rolled back, not committed ... (SQLSTATE 40000): <notice text>".
 *     NPS sends that notice with the tag COMMIT when the server aborted the
 *     transaction and rolled it back.
 * A multi-statement string gives ONE result, by this rule:
 *   - the result of the LAST statement that returns rows (a SELECT, also
 *     with 0 rows); if no statement returns rows, the result of the last
 *     statement. "SELECT 7; COMMIT" gives the row 7.
 *   - smartwire_update_count() is the TOTAL of the row counts of the INSERT,
 *     UPDATE and DELETE statements (#635): "INSERT 3 rows; UPDATE 2 rows;
 *     SELECT 1" gives 5. A text with none of them gives the LAST non-negative
 *     row count of any statement. (Before #635 it was always the last one.)
 * This is what the library did before 0.2.8 whenever the call worked
 * (measured live). The change: two row-returning statements ("SELECT 1;
 * SELECT 2") failed before with "row descriptor 'T' after 1 row(s)" and left
 * the connection out of step; now the call gives the rows of the LAST
 * SELECT, and the rows of the earlier SELECTs are not returned. Use
 * smartwire_query_multi() to read the result of every statement.
 * If any statement fails, the call returns NULL with the first error.
 * sql = NULL is refused with an error; c = NULL returns NULL.
 */
smartwire_result *smartwire_query(smartwire_conn *c, const char *sql);

/*
 * (#153) Run a SQL string and read one result per statement, in order.
 * Returns the result of the FIRST statement; smartwire_next_result() returns
 * the next one each time, and NULL after the last. The caller frees each
 * result. The rules of smartwire_query() for empty SQL and failed
 * transactions also apply here.
 *
 * When statement k fails (k > 1), this call and smartwire_next_result() first
 * return the results of statements 1 .. k-1, then smartwire_next_result()
 * returns NULL and smartwire_error() gives the error. So always read to the
 * NULL and then check smartwire_error():
 *
 *   smartwire_result *r = smartwire_query_multi(c, "SELECT 1; SELECT 2");
 *   for (; r; r = smartwire_next_result(c)) {
 *       ... smartwire_nrows(r), smartwire_result_tag(r) ...
 *       smartwire_result_free(r);
 *   }
 *   if (*smartwire_error(c)) fprintf(stderr, "%s\n", smartwire_error(c));
 *
 * smartwire_update_count() follows the result most recently returned. The
 * next query call frees the results that were not read.
 */
smartwire_result *smartwire_query_multi(smartwire_conn *c, const char *sql);

/* (#153) The next result of the last smartwire_query_multi() call, or NULL
 * when there are no more (then smartwire_error() is empty, or holds the error
 * of the statement that failed). */
smartwire_result *smartwire_next_result(smartwire_conn *c);

/* (#153) The command tag of the statement that gave this result ("SELECT",
 * "INSERT 0 5", "CREATE TABLE", "EXPLAIN", ...), or NULL when the server sent
 * none (comment-only SQL). Owned by the result. */
const char *smartwire_result_tag(const smartwire_result *r);

/* (#153) The affected-row count of the statement that gave this result; -1
 * when its tag carries none. */
long long smartwire_result_update_count(const smartwire_result *r);

/*
 * (#153) Transaction state. NPS sends no transaction status, so the library
 * keeps it from the command tags (BEGIN opens; COMMIT or ROLLBACK closes) and
 * from errors.
 *   SMARTWIRE_TX_IDLE    no transaction open (every statement commits itself)
 *   SMARTWIRE_TX_ACTIVE  a BEGIN is open
 *   SMARTWIRE_TX_FAILED  a statement failed inside the open transaction; the
 *                        library refuses every statement but ROLLBACK
 */
#define SMARTWIRE_TX_IDLE   0
#define SMARTWIRE_TX_ACTIVE 1
#define SMARTWIRE_TX_FAILED 2
int smartwire_transaction_status(const smartwire_conn *c);

/*
 * (#153) Notices. NPS sends EXPLAIN plans, SHOW answers ("SHOW DATESTYLE"),
 * GROOM progress and warnings such as "already a transaction in progress" as
 * NoticeResponse messages, not as rows. The library keeps the newest 100
 * notices of the last query call, at most 1 MiB of text in total (a longer
 * notice keeps its first 1 MiB). Every query call clears them first, also a
 * call that the library refuses before it sends anything. Each text is
 * the server text verbatim, for example "NOTICE:  Output style is ISO, ...\n".
 */
int smartwire_notice_count(const smartwire_conn *c);
/* (#153) The number of notices of the last call that are NOT in the list:
 * dropped by the limits above or for lack of memory. 0 = the list is complete. */
int smartwire_notices_dropped(const smartwire_conn *c);
/* Notice i (0 = oldest kept), or NULL when i is out of range. Owned by the
 * connection, valid until the next query call or smartwire_close(). */
const char *smartwire_notice(const smartwire_conn *c, int i);

/* (#153) Optional: call fn(arg, text) once for each notice that the call
 * kept (the same newest 100, at most 1 MiB, as smartwire_notice()). The
 * callbacks run at the END of each query call, after the library has read the
 * whole answer and updated the transaction state. The text is valid only
 * during the callback.
 * fn must not call back into the library with this connection. The library
 * refuses such a call: smartwire_query(), smartwire_query_params(),
 * smartwire_query_multi() and smartwire_next_result() return NULL and do NOT
 * change smartwire_error(), which still belongs to the running call.
 * fn must not longjmp out: the connection then stays marked busy and refuses
 * every later call. fn = NULL removes the callback. */
typedef void (*smartwire_notice_fn)(void *arg, const char *message);
void smartwire_set_notice_callback(smartwire_conn *c, smartwire_notice_fn fn, void *arg);

/*
 * Run a query with '?' placeholders bound by injection-safe client-side
 * interpolation (NPS's simple-query channel has no server-side binds):
 * values are single-quoted with every embedded quote doubled — on NPS a
 * backslash is a literal character, so quote-doubling is the complete
 * defence. A NULL entry in params[] renders as SQL NULL. Placeholders
 * inside string literals in the template are left untouched.
 */
smartwire_result *smartwire_query_params(smartwire_conn *c, const char *sql,
                           int nparams, const char *const *params);

/* Affected-row count from the last statement's command tag
 * ("INSERT 0 5" / "UPDATE 3"); -1 when the tag carried none, and -1 for a
 * NULL handle (#275). */
long long smartwire_update_count(const smartwire_conn *c);

/* The last error message on this connection (server text verbatim, or a
 * clear client-side reason). Never NULL; empty string if no error yet.
 * (#275) For a NULL handle: a static text that says the handle is NULL. */
const char *smartwire_error(const smartwire_conn *c);

/* (0.2.9, #817) The SQLSTATE of the last error on this connection, as a
 * 5-character string, or "" when it has none. Never NULL; "" for a NULL
 * handle. smartwire_error() keeps the text unchanged.
 *   - A server error: NPS sends no SQLSTATE, so the library maps the server
 *     text with the rows of the sync Python driver's error-rules.json, for
 *     example "relation does not exist" gives "42P01". A text that matches
 *     no row gives "": the library never guesses.
 *   - A code the library makes itself, written in its error text as
 *     "(SQLSTATE 25P02)", "(SQLSTATE 40000)" or "(SQLSTATE 08007)".
 *   - A client error (I/O, protocol, refusal) gives "".
 * The pointer is valid until the next call on the connection. */
const char *smartwire_sqlstate(const smartwire_conn *c);

/* ---- result accessors ---- */

int smartwire_ncols(const smartwire_result *r);
int smartwire_nrows(const smartwire_result *r);

/* Column name / PG-style type OID (INT4=23, VARCHAR=1043, NVARCHAR=2530,
 * NUMERIC=1700, DATE=1082, TIME=1083, TIMESTAMP=1184 (NPS 7.2 and 11.2 send
 * TIMESTAMP as 1184, measured 2026-12-11, #985), BOOL=16, ...).
 * (#275) A NULL result or a column out of range gives NULL / -1. */
const char *smartwire_col_name(const smartwire_result *r, int col);
int smartwire_col_oid(const smartwire_result *r, int col);

/* Cell value as a UTF-8 string, or NULL for SQL NULL. The pointer is
 * owned by the result and valid until smartwire_result_free().
 * (#275) A NULL result or a row or column out of range also gives NULL:
 * check the indexes against smartwire_nrows() and smartwire_ncols(). */
const char *smartwire_value(const smartwire_result *r, int row, int col);

/* (#532, additive) Byte length of the value, or -1 for SQL NULL or an index
 * out of range. A BINARY or VARBINARY value can hold a NUL byte, and
 * smartwire_value() then looks short: read the bytes with this length. */
long long smartwire_value_len(const smartwire_result *r, int row, int col);

void smartwire_result_free(smartwire_result *r);

/* ---- streams (0.2.9, #816) -------------------------------------------------
 *
 * smartwire_query() reads the WHOLE answer into memory before it returns, so
 * its memory grows with the row count. A stream reads the rows from the
 * socket one at a time, as the caller asks for them, so the memory stays
 * flat for any row count:
 *
 *   smartwire_stream *s = smartwire_stream_open(c, "SELECT id, name FROM t");
 *   if (!s) { fprintf(stderr, "%s\n", smartwire_error(c)); return 1; }
 *   const smartwire_result *row = smartwire_stream_result(s);
 *   int rc;
 *   while ((rc = smartwire_stream_next(s)) == 1)
 *       printf("%s\n", smartwire_value(row, 0, 0));
 *   if (rc < 0) fprintf(stderr, "%s\n", smartwire_error(c));
 *   smartwire_stream_close(s);
 *
 * Rules:
 *   - smartwire_stream_open() sends the SQL text and reads up to the row
 *     descriptor. It returns NULL on an error (read smartwire_error()), with
 *     the same rules as smartwire_query(). A statement with no rows (DDL,
 *     INSERT) gives a stream whose first smartwire_stream_next() returns 0;
 *     smartwire_update_count() then gives its count.
 *   - smartwire_stream_next() returns 1 when a row is ready, 0 at the end and
 *     -1 on an error (read smartwire_error()). After 0 or -1 the server is
 *     ready again, or the connection is closed (as for smartwire_query()).
 *   - smartwire_stream_result() gives a result that holds the columns and
 *     the CURRENT row as row 0: use smartwire_ncols(), smartwire_col_name(),
 *     smartwire_col_oid(), smartwire_value(r, 0, col) and
 *     smartwire_value_len(r, 0, col). The stream owns it: never free it. A
 *     value is valid until the next smartwire_stream_next() or
 *     smartwire_stream_close(). It has columns also before the first row.
 *   - A stream gives the rows of ONE statement. When the SQL text has a
 *     second statement that returns rows, smartwire_stream_next() returns -1
 *     there, and the library reads and drops the rest of the answer.
 *   - While a stream is open, every other query call on the connection
 *     returns NULL with the error "a stream is open on this connection".
 *     smartwire_cancel() is allowed, from any thread.
 *   - smartwire_stream_close() before the end does NOT close the socket
 *     mid-answer (NPS 7.2 restarts when a client does, #188), and it sends
 *     NO cancel, in or out of a transaction. It reads the rest of the
 *     answer and drops it, so the time of the close grows with the rows
 *     that are left. To stop a long statement, call smartwire_cancel()
 *     (from another thread) or set a query timeout. When the server sends
 *     no data for the drain timeout (smartwire_set_drain_timeout(), default
 *     60 s, counted again from each read), the library closes the
 *     connection, with no cancel, and the close returns -1. The error says
 *     that the server may still run the statement and rolls back an open
 *     transaction.
 *     It returns 0 when the connection is ready again, 1 when the server
 *     reported an error in the rest of the answer (read smartwire_error()),
 *     and -1 when the read failed and the connection is closed.
 *   - The query timeout (smartwire_set_query_timeout()) counts only the time
 *     that the library waits for the server, from smartwire_stream_open() to
 *     the end of the stream. The time of the caller between two
 *     smartwire_stream_next() calls does not count, so a slow consumer does
 *     not lose rows to the timeout.
 *   - smartwire_close() with an open stream reads the rest of the stream as
 *     smartwire_stream_close() does. The rows that were not read are lost,
 *     so the stream FAILS: smartwire_stream_next() returns -1 and
 *     smartwire_stream_error() gives "the connection was closed before the
 *     end of the stream". The caller must still call
 *     smartwire_stream_close() to free the stream.
 *   - smartwire_stream_error() gives the error of the stream: the text of
 *     smartwire_error() while the connection exists, or the reason above
 *     after smartwire_close(). Never NULL.
 */
typedef struct smartwire_stream smartwire_stream;

/* (#816) The drain timeout of an early stream end: the longest wait for the
 * next data while smartwire_stream_close() (or smartwire_close()) reads the
 * rest of an answer. Default 60000 ms; 0 or less = no limit. */
void smartwire_set_drain_timeout(smartwire_conn *c, int timeout_ms);

smartwire_stream *smartwire_stream_open(smartwire_conn *c, const char *sql);
int smartwire_stream_next(smartwire_stream *s);
const smartwire_result *smartwire_stream_result(const smartwire_stream *s);
int smartwire_stream_close(smartwire_stream *s);
const char *smartwire_stream_error(const smartwire_stream *s);

/* (0.2.12, #981) smartwire_stream_open() with '?' placeholders, bound as
 * smartwire_query_params() binds them. A render error returns NULL with
 * smartwire_error(), and nothing is sent. */
smartwire_stream *smartwire_stream_open_params(smartwire_conn *c, const char *sql,
                           int nparams, const char *const *params);

/* ---- transactions (0.2.12, #981) --------------------------------------------
 *
 * Each call returns 0, or -1 with smartwire_error() and smartwire_sqlstate().
 * They follow the rules of smartwire_query() and the state of
 * smartwire_transaction_status():
 *   smartwire_begin()    sends BEGIN. With a transaction open (ACTIVE or
 *                        FAILED) it sends nothing and fails with
 *                        "(SQLSTATE 25001)": NPS answers a second BEGIN
 *                        with a notice only, so a nested BEGIN would read
 *                        as a new transaction.
 *   smartwire_commit()   sends COMMIT. With no transaction open it sends
 *                        nothing and fails with "(SQLSTATE 25P01)": NPS
 *                        answers such a COMMIT with a success tag.
 *                        In a FAILED transaction the library sends
 *                        ROLLBACK and fails with "(SQLSTATE 40000)". A
 *                        COMMIT that the server rolls back fails with
 *                        40000; a COMMIT whose answer breaks off fails
 *                        with 08007 (outcome unknown).
 *   smartwire_rollback() sends ROLLBACK, also with no transaction open (the
 *                        server then sends a notice), so it is safe in a
 *                        clean-up path. After it returns 0 no transaction
 *                        is open.
 * A client decode error (SQLSTATE 22021) does not fail a transaction: the
 * server ran the statement. A server error does.
 */
int smartwire_begin(smartwire_conn *c);
int smartwire_commit(smartwire_conn *c);
int smartwire_rollback(smartwire_conn *c);

/*
 * (CATALOG-AND-LOAD.md section 6) Transaction block and procedure call.
 *
 * smartwire_transaction() sends BEGIN, calls fn(c, arg), and then sends COMMIT
 * when fn returned 0 and no statement of the block failed. Else it sends
 * ROLLBACK and returns -1 with smartwire_error(). It returns 0 only after a
 * COMMIT that the server confirmed. Rules:
 *   - NPS has no savepoints. The block refuses to start when a transaction is
 *     open or failed, and a nested block fails (25001); nothing is sent.
 *   - Inside fn, smartwire_begin(), smartwire_commit(), smartwire_rollback()
 *     and SQL text that starts COMMIT, END, ROLLBACK or ABORT fail and send
 *     nothing. Only the block ends its own transaction.
 *   - A statement of the block that fails and that fn ignores fails the
 *     transaction on NPS. The block then rolls back and returns -1 with
 *     SQLSTATE 40000; it never reports a commit.
 *   - fn must not call smartwire_close() on c: the block still uses c after fn
 *     returns (use after free).
 *   - A stream that fn leaves open is closed by the block before COMMIT or
 *     ROLLBACK (the rest of its rows is read and dropped). The stream pointer
 *     is invalid after the block. A failed close rolls the transaction back.
 *   - A failed ROLLBACK after a failed block is a WARNING on stderr. The error
 *     text is the one of the block.
 * smartwire_callproc() runs CALL name(?, ...) with the params bound as for
 * smartwire_query_params(). name is NAME or SCHEMA.NAME; each part is a plain
 * name or a double-quoted name. Any other text fails and sends nothing. The
 * result set of the procedure is the result.
 */
typedef int (*smartwire_tx_fn)(smartwire_conn *c, void *arg);
int smartwire_transaction(smartwire_conn *c, smartwire_tx_fn fn, void *arg);
smartwire_result *smartwire_callproc(smartwire_conn *c, const char *name, int nparams,
                                     const char *const *params);

/* ---- typed accessors (0.2.12, #981) -------------------------------------------
 *
 * Read a value of a result (also the current row of a stream, row 0) as a
 * C type. The library converts the text form of the value, so the
 * accessors work on table rows and on text rows alike. Every accessor
 * returns:
 *   SMARTWIRE_OK        the value is in *out
 *   SMARTWIRE_NULL      the value is SQL NULL; *out is not changed
 *   SMARTWIRE_EINDEX    r is NULL, or row or col is out of range
 *   SMARTWIRE_ECONVERT  the value does not convert exactly (for example
 *                       "1.5" or a value outside the range of long long
 *                       for smartwire_get_int64()); *out is not changed
 * A failed conversion is never a zero.
 */
#define SMARTWIRE_OK        0
#define SMARTWIRE_NULL      1
#define SMARTWIRE_EINDEX   (-1)
#define SMARTWIRE_ECONVERT (-2)

/* BYTEINT, SMALLINT, INTEGER, BIGINT, and a NUMERIC whose fraction is zero
 * ("12.00" gives 12; "12.50" gives SMARTWIRE_ECONVERT). */
int smartwire_get_int64(const smartwire_result *r, int row, int col, long long *out);
/* DOUBLE PRECISION (exact: its text reads back as the same double), REAL
 * (the double of its shortest text: "0.1" gives 0.1), an integer type, and
 * NUMERIC (the nearest double). "nan", "inf" and "-inf" give NaN and the
 * infinities. A value beyond the double range gives SMARTWIRE_ECONVERT. */
int smartwire_get_double(const smartwire_result *r, int row, int col, double *out);
/* BOOLEAN: *out = 1 for true, 0 for false. */
int smartwire_get_bool(const smartwire_result *r, int row, int col, int *out);
/* NUMERIC and the integer types as exact decimal text ("-12.50"): *out
 * points into the result, valid until smartwire_result_free(). Any other
 * text gives SMARTWIRE_ECONVERT. */
int smartwire_get_numeric(const smartwire_result *r, int row, int col, const char **out);
/* The bytes of any value and their count (BINARY and VARBINARY can hold
 * NUL bytes). *out points into the result. */
int smartwire_get_bytes(const smartwire_result *r, int row, int col,
                        const unsigned char **out, size_t *len);

/* DATE, TIME, TIME WITH TIME ZONE and TIMESTAMP. The year is astronomical:
 * 1 BC is 0, 44 BC is -43. A DATE sets the hour, minute, second and
 * microsecond to 0; a TIME sets the year, month and day to 0. has_offset is
 * 1 only for TIME WITH TIME ZONE, with offset_seconds east of UTC. */
typedef struct {
    int year, month, day;
    int hour, minute, second, microsecond;
    int has_offset;
    int offset_seconds;
} smartwire_datetime;
/* out_size is sizeof(smartwire_datetime) in the caller's header: the
 * library never writes more than out_size bytes, so a later, bigger struct
 * cannot break an old caller. An INTERVAL has no typed form: read its text. */
int smartwire_get_datetime(const smartwire_result *r, int row, int col,
                           smartwire_datetime *out, size_t out_size);

/* ---- prepared statements and batches (0.2.12, #981) ----------------------------
 *
 * NPS has no server-side prepare on this protocol: every driver binds on the
 * client. smartwire_prepare() checks the SQL text and finds its '?'
 * placeholders ONCE (the same rules as smartwire_query_params()). Each
 * execute then only joins the parts and the quoted values. A statement holds
 * no server resource and no connection: use it with any connection, from one
 * thread at a time, and free it with smartwire_stmt_free().
 *
 *   smartwire_stmt *st = smartwire_prepare(c, "INSERT INTO t VALUES (?, ?)");
 *   const char *v[] = {"1", "a", "2", "b", "3", NULL};    -- 3 sets of 2
 *   long long counts[3];
 *   int bad;
 *   if (smartwire_execute_batch(c, st, 3, v, counts, &bad))
 *       fprintf(stderr, "%s\n", smartwire_error(c));
 *   smartwire_stmt_free(st);
 *
 * smartwire_prepare() returns NULL with smartwire_error(c) for NULL, empty
 * or unterminated SQL text, and sends nothing. It keeps the state of the
 * last call: unread results of smartwire_query_multi(), the notices and
 * smartwire_update_count() stay as they were.
 */
typedef struct smartwire_stmt smartwire_stmt;
smartwire_stmt *smartwire_prepare(smartwire_conn *c, const char *sql);
/* The number of '?' placeholders; -1 for a NULL statement. */
int smartwire_stmt_nparams(const smartwire_stmt *st);
/* smartwire_query_params() of the prepared text. nparams must equal
 * smartwire_stmt_nparams(). */
smartwire_result *smartwire_stmt_execute(smartwire_conn *c, const smartwire_stmt *st,
                           int nparams, const char *const *params);
/* smartwire_stream_open_params() of the prepared text. */
smartwire_stream *smartwire_stmt_stream(smartwire_conn *c, const smartwire_stmt *st,
                           int nparams, const char *const *params);
/*
 * Run the statement once for each of nsets parameter sets. params holds
 * nsets * smartwire_stmt_nparams(st) values, set after set. The statement
 * must be ONE INSERT, UPDATE or DELETE (a final ';' is allowed).
 * The library sends many sets in one message (at most 1000 sets or 64 KiB
 * of SQL text), so a batch takes one round trip per message, not per set.
 * NPS still runs each set as its own statement: 1200 one-row INSERT sets
 * took 15 s on NPS 11.2 and 57 s on NPS 7.2 (measured 2026-12-11). For a
 * bulk load, use an external table.
 *   - No transaction open: the library sends BEGIN first and COMMIT at the
 *     end. A failure rolls back every set (all or nothing).
 *   - A transaction open: the sets run in it. A failed set fails the
 *     transaction (a server error), and the caller must roll it back.
 *   - A FAILED transaction: nothing is sent (SQLSTATE 25P02).
 * Returns 0, with counts[i] the row count of set i (counts may be NULL), and
 * smartwire_update_count() the total of all sets. The query timeout
 * (smartwire_set_query_timeout()) applies to each message.
 * Returns -1 with smartwire_error(): the text starts with "batch: parameter
 * set K of N failed" and says what happened to the other sets; then every
 * counts[i] is -1 and *failed_set is K (0 when no set failed, for example a
 * failed COMMIT or a refusal). failed_set may be NULL. smartwire_sqlstate()
 * gives the SQLSTATE of the error. A message that the server answers with
 * fewer results than sets and no error is a protocol error (08P01): the
 * batch rolls back its own transaction and returns -1.
 */
int smartwire_execute_batch(smartwire_conn *c, const smartwire_stmt *st, int nsets,
                           const char *const *params, long long *counts, int *failed_set);
void smartwire_stmt_free(smartwire_stmt *st);

/*
 * (0.2.12, #948) Catalog API and DDL reconstruction.
 *
 * The catalog queries and the DDL rules are data: the library holds a copy
 * of the shared file catalog-queries.json and reads its rows. The library
 * picks, for each key, the first active row whose version range holds the
 * NPS version of the session (read once with version()).
 *
 * `params` is a NULL-ended list of name, value pairs, for example
 *   const char *p[] = { "schema", "ADMIN", "relation", "T1", NULL };
 * or NULL for no parameter. A value NULL means "not given": the parameter
 * takes the default of its row (a pattern takes '%'). The parameter names
 * and kinds of each key are in the file. The library quotes an identifier
 * parameter and binds every other value as a literal. A pattern is a LIKE
 * pattern; a backslash before '_' or '%' matches that character as such.
 *
 * Names. The named functions (the lists, columns, keys, external_table,
 * smartwire_catalog_ddl() and smartwire_catalog_export_ddl()) read a name the
 * way an SQL statement reads it. A plain name, and a plain LIKE pattern,
 * folds to the identifier_case of the server (upper case on NPS): "admin"
 * finds ADMIN. A name in double quotes keeps its exact case: the quotes go
 * away and "" is one quote, so "\"MixedCase\"" finds MixedCase. A name that
 * starts with a double quote must end with one and double every quote inside;
 * else the call returns NULL and sends nothing. The library reads the
 * identifier_case once for each connection (one query, and only for a plain
 * name). A number, an object type, the ARGUMENTS text of a procedure and a
 * kind of the DDL export are not names and stay as they are. The generic
 * smartwire_catalog_query() does NOT fold: it takes a name as NPS stores it.
 * To use a name that a list returned, put it in double quotes.
 *
 * `database` (or the parameter "database") names another database of the
 * same appliance; NULL is the current database.
 *
 * Each call returns a result (free it with smartwire_result_free()), or
 * NULL with smartwire_error(). A failure is never an empty result:
 *   - an unknown key, an unknown parameter name, a required parameter with
 *     no value, an empty identifier: NULL, and nothing was sent;
 *   - a query that fails on the server: NULL with the server error;
 *   - a lookup of ONE object (keys "table", "view", "columns", "synonym",
 *     "procedure_definition", "sequence_attributes") that finds no row:
 *     NULL, "found no row: no such object".
 * A list query with no row (no table matches, no key on the table) returns
 * a result with 0 rows.
 */
smartwire_result *smartwire_catalog_query(smartwire_conn *c, const char *key,
                                          const char *const *params);
/* The lists. A pattern NULL matches every name. */
smartwire_result *smartwire_catalog_databases(smartwire_conn *c, const char *database_pattern);
smartwire_result *smartwire_catalog_schemas(smartwire_conn *c, const char *database,
                                            const char *schema_pattern);
smartwire_result *smartwire_catalog_tables(smartwire_conn *c, const char *database,
                                           const char *schema_pattern, const char *table_pattern);
smartwire_result *smartwire_catalog_views(smartwire_conn *c, const char *database,
                                          const char *schema_pattern, const char *view_pattern);
smartwire_result *smartwire_catalog_procedures(smartwire_conn *c, const char *database,
                                               const char *schema_pattern,
                                               const char *procedure_pattern);
smartwire_result *smartwire_catalog_synonyms(smartwire_conn *c, const char *database,
                                             const char *schema_pattern,
                                             const char *synonym_pattern);
smartwire_result *smartwire_catalog_sequences(smartwire_conn *c, const char *database,
                                              const char *schema_pattern,
                                              const char *sequence_pattern);
/* The columns of ONE table or view (schema and relation are exact names).
 * No such relation is an error. */
smartwire_result *smartwire_catalog_columns(smartwire_conn *c, const char *database,
                                            const char *schema, const char *relation);
/* The keys of ONE table. kind is "primary", "unique", "foreign" or
 * "referencing" (the foreign keys of other tables that refer to this
 * table). One row for each key column. A table with no such key gives a
 * result with 0 rows. */
smartwire_result *smartwire_catalog_keys(smartwire_conn *c, const char *kind,
                                         const char *database, const char *schema,
                                         const char *relation);

/*
 * (CATALOG-AND-LOAD.md sections 3 and 4) More lists. Each returns the rows of
 * its catalog query, or NULL with smartwire_error(). A pattern NULL matches
 * every name. A list with no row is a result with 0 rows. The user-defined
 * objects only (system objects are hidden: use smartwire_catalog_query() with
 * "min_objid" "0" to list them too). A user without the ADMIN privilege sees
 * only some rows of sessions, users and query history: a short list is a
 * valid answer, not an error.
 */
/* The plain views only (OBJTYPE 'VIEW'), never a materialized, system or management view. */
smartwire_result *smartwire_catalog_plain_views(smartwire_conn *c, const char *database,
                                                const char *schema_pattern, const char *view_pattern);
/* The storage of each table: ALLOCATED_BYTES, USED_BYTES and SKEW are NULL for a table with no data. */
smartwire_result *smartwire_catalog_table_sizes(smartwire_conn *c, const char *database,
                                                const char *schema_pattern, const char *table_pattern);
smartwire_result *smartwire_catalog_sessions(smartwire_conn *c, const char *user_pattern,
                                             const char *database_pattern);
/* The queries that run now. 0 rows is a valid answer. */
smartwire_result *smartwire_catalog_running_queries(smartwire_conn *c);
/* The recent queries, newest first. */
smartwire_result *smartwire_catalog_query_history(smartwire_conn *c, const char *user_pattern,
                                                  const char *database_pattern);
smartwire_result *smartwire_catalog_users(smartwire_conn *c, const char *user_pattern);
smartwire_result *smartwire_catalog_groups(smartwire_conn *c, const char *group_pattern);
/* The (GROUPNAME, USERNAME) pairs. */
smartwire_result *smartwire_catalog_group_members(smartwire_conn *c, const char *group_pattern,
                                                  const char *user_pattern);
/* The user-defined functions and aggregates, one row for each signature. */
smartwire_result *smartwire_catalog_functions(smartwire_conn *c, const char *database,
                                              const char *schema_pattern, const char *function_pattern);
smartwire_result *smartwire_catalog_aggregates(smartwire_conn *c, const char *database,
                                               const char *schema_pattern, const char *aggregate_pattern);
/* A search across the object types (OBJTYPE): tables, external tables, views,
 * sequences, synonyms, procedures and more. objtype_pattern is a LIKE
 * pattern of the object type, for example "EXTERNAL TABLE"; it does not fold. */
smartwire_result *smartwire_catalog_objects(smartwire_conn *c, const char *database,
                                            const char *schema_pattern, const char *object_pattern,
                                            const char *objtype_pattern);
/* The options of ONE external table: one row with DATAOBJECT and each option
 * of the USING clause. No such external table is an error. */
smartwire_result *smartwire_catalog_external_table(smartwire_conn *c, const char *database,
                                                   const char *schema, const char *relation);
/*
 * The DDL of one object, built from the catalog rows. object is "table",
 * "view", "external_table", "procedure", "synonym" or "sequence" (the case
 * does not matter). The names fold as the "Names" paragraph above says. The
 * parameters:
 *   table      schema, relation            (database optional)
 *   view       schema, view                (database optional)
 *   external_table  schema, relation       (database optional; a fixed-length or
 *              compressed external table, and one with an option that the
 *              rule does not render, is refused with the reason)
 *   procedure  schema, procedure, arguments (the text of the ARGUMENTS
 *              column of smartwire_catalog_procedures(); database optional)
 *   synonym    schema, synonym             (database optional)
 *   sequence   database, schema, sequence  (all three required)
 * Returns a result with one column "DDL" and one row for each statement,
 * in the order in which they must run (CREATE first, then each COMMENT
 * ON). Each statement ends with ';'. Returns NULL with smartwire_error()
 * when the object does not exist, when a rule refuses it (for example an
 * EXTERNAL TABLE), or when a catalog query fails: never part of the DDL.
 * The DDL names the schema but not the database. The DDL of a table with a
 * foreign key needs the referred table first.
 *
 * WARNING: a column default, a view definition and a procedure source are
 * text that the owner of the object wrote. When you run the DDL of an
 * object that another user owns, that text runs with YOUR rights. Review
 * such DDL before you run it. The library refuses catalog text that would
 * end its statement and start another one: a ';' outside a literal or a
 * comment (one ';' at the end of a view definition is allowed), a literal,
 * a quoted name or a comment with no end, and END_PROC in a procedure
 * source. The library cannot judge what the text itself does.
 */
smartwire_result *smartwire_catalog_ddl(smartwire_conn *c, const char *object,
                                        const char *const *params);

/*
 * (CATALOG-AND-LOAD.md section 5) The DDL of the objects of ONE schema, as
 * one result with the column "DDL" and one row for each statement, in the
 * order in which they must run. The order is data: the section ddl.export of
 * the catalog file (sequences, tables, external tables, views, procedures,
 * synonyms). Each statement ends with ';'. Functions, aggregates, libraries
 * and materialized views are not exported, and a schema that holds them is
 * not an error. database NULL is the current database. schema and database
 * are names as the "Names" paragraph above says.
 *
 * objects is NULL for every kind, or a NULL-ended list of kinds, for example
 *   const char *k[] = { "table", "view", NULL };
 * The case of a kind does not matter. An empty list ({ NULL }) and a kind
 * that the export does not hold are errors.
 *
 * Returns NULL with smartwire_error() when:
 *   - schema is NULL or empty; objects is an empty list; a kind has no row;
 *   - the schema does not exist (NPS keeps a name in upper case unless it
 *     was quoted: "admin" finds ADMIN, "\"admin\"" finds no schema);
 *   - a rule refuses a listed object, or a listed object is gone: the error
 *     names the object ("DDL export of table (...)"). The call never skips
 *     an object and never returns a partial export.
 * An existing schema with no object of the six kinds gives 0 rows.
 *
 * WARNING: see smartwire_catalog_ddl(). The DDL holds text that the owner of
 * an object wrote.
 */
smartwire_result *smartwire_catalog_export_ddl(smartwire_conn *c, const char *database,
                                               const char *schema, const char *const *objects);

#ifdef __cplusplus
}
#endif

#endif /* SMARTWIRE_H */
