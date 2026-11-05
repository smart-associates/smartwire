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
 * text format (CHAR/VARCHAR arrive as LATIN9 on the wire and are
 * transcoded); a NULL pointer represents SQL NULL.
 *
 *   char err[256];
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

#define SMARTWIRE_VERSION "0.2.1"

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
    int         port;          /* 5480 */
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
} smartwire_opts;

/*
 * Open a connection from an options struct. Returns NULL on failure and writes
 * a human-readable reason into errbuf.
 */
smartwire_conn *smartwire_connect_opts(const smartwire_opts *opts,
                    char *errbuf, size_t errlen);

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

/* Free a string returned by this library (e.g. smartwire_tls_peer_cert_pem). */
void smartwire_free_string(char *s);

/* Close and free the connection. Safe on NULL. */
void smartwire_close(smartwire_conn *c);

/*
 * Run a SQL statement.
 * Row-returning statements give a result set (possibly with zero rows).
 * DDL/DML give an EMPTY result set (0 columns) — read smartwire_update_count().
 * Returns NULL on server or I/O error — read smartwire_error(c); the connection
 * remains usable after a server error (the driver drains to ready).
 */
smartwire_result *smartwire_query(smartwire_conn *c, const char *sql);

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
 * ("INSERT 0 5" / "UPDATE 3"); -1 when the tag carried none. */
long long smartwire_update_count(const smartwire_conn *c);

/* The last error message on this connection (server text verbatim, or a
 * clear client-side reason). Never NULL; empty string if no error yet. */
const char *smartwire_error(const smartwire_conn *c);

/* ---- result accessors ---- */

int smartwire_ncols(const smartwire_result *r);
int smartwire_nrows(const smartwire_result *r);

/* Column name / PG-style type OID (INT4=23, VARCHAR=1043, NVARCHAR=2530,
 * NUMERIC=1700, DATE=1082, TIME=1083, TIMESTAMP=1114, BOOL=16, ...). */
const char *smartwire_col_name(const smartwire_result *r, int col);
int smartwire_col_oid(const smartwire_result *r, int col);

/* Cell value as a UTF-8 string, or NULL for SQL NULL. The pointer is
 * owned by the result and valid until smartwire_result_free(). */
const char *smartwire_value(const smartwire_result *r, int row, int col);

void smartwire_result_free(smartwire_result *r);

#ifdef __cplusplus
}
#endif

#endif /* SMARTWIRE_H */
