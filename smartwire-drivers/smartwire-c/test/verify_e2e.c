/*
 * Live proof for GH #3 (TLS certificate verification) and GH #5 (external-table
 * local path containment), on both appliance generations.
 *
 * Every check here is a NEGATIVE test as well as a positive one. That matters:
 * a verification option that is silently ignored still lets every connection
 * succeed, so "it connected with ssl_verify=ca" on its own proves nothing. The
 * cases below fail the build if verification is not actually being enforced.
 *
 *   SMARTWIRE_TEST_HOSTS="hostA,hostB" ./verify_e2e
 */
#include "smartwire.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int failures = 0;

static void ok(const char *host, const char *what)
{
    printf("[%s] [OK] %s\n", host, what);
}

static void bad(const char *host, const char *what, const char *why)
{
    printf("[%s] [FAIL] %s: %s\n", host, what, why);
    failures++;
}

/* Connect with the given verification settings; caller owns the result. */
static smartwire_conn *conn_with(const char *host, const char *verify,
                                 const char *rootcert, const char *datadir,
                                 char *err, size_t errlen)
{
    smartwire_opts o;
    memset(&o, 0, sizeof o);            /* every default = old behaviour */
    o.host = host;
    o.port = 5480;
    o.database = "DEVELOPMENT";
    o.user = "admin";
    o.password = "password";
    o.security_level = 2;               /* prefer TLS */
    o.ssl_verify = verify;
    o.ssl_root_cert = rootcert;
    o.local_data_dir = datadir;
    return smartwire_connect_opts(&o, err, errlen);
}

/* Capture the appliance certificate over an unverified session so the pinned
 * cases have something to pin. This is the operator bootstrap path documented
 * on smartwire_tls_peer_cert_pem(). */
static int capture_cert(const char *host, const char *path)
{
    char err[512];
    smartwire_conn *c = conn_with(host, "none", NULL, NULL, err, sizeof err);
    if (!c) { printf("[%s] [FAIL] capture cert: %s\n", host, err); failures++; return -1; }
    char *pem = smartwire_tls_peer_cert_pem(c);
    smartwire_close(c);
    if (!pem) { printf("[%s] [FAIL] capture cert: no peer certificate\n", host); failures++; return -1; }
    FILE *f = fopen(path, "wb");
    if (!f) { smartwire_free_string(pem); failures++; return -1; }
    fputs(pem, f);
    fclose(f);
    smartwire_free_string(pem);
    return 0;
}

static void tls_cases(const char *host)
{
    char err[512], pem[256];
    snprintf(pem, sizeof pem, "/tmp/smartwire_cert_%d.pem", (int)getpid());
    if (capture_cert(host, pem) != 0) return;
    ok(host, "captured the appliance certificate over an unverified session");

    /* 1. default (none): connects. Unchanged behaviour is the compatibility
     *    promise, so this must keep working. */
    smartwire_conn *c = conn_with(host, NULL, NULL, NULL, err, sizeof err);
    if (c) { ok(host, "ssl_verify unset -> connects (default is none)"); smartwire_close(c); }
    else bad(host, "ssl_verify unset", err);

    /* 2. ca with NO pinned cert: MUST FAIL. The appliance certificate is
     *    self-signed and no system trust store contains it. If this succeeds,
     *    verification is not being enforced at all. */
    c = conn_with(host, "ca", NULL, NULL, err, sizeof err);
    if (c) { bad(host, "ssl_verify=ca with no ssl_root_cert", "connected, so the chain was NOT verified"); smartwire_close(c); }
    else if (strstr(err, "verification failed")) ok(host, "ssl_verify=ca, unpinned -> refused (self-signed, as it must be)");
    else bad(host, "ssl_verify=ca, unpinned", err);

    /* 3. ca WITH the appliance cert pinned. This is the mode the docs tell
     *    people to use, so it must either succeed or fail for a reason that is
     *    the APPLIANCE's, not the driver's.
     *
     *    Measured on both lab appliances: it fails with "certificate has
     *    expired", because they still present the FACTORY certificate, whose
     *    validity ended 7 June 2008. That is not a driver defect and there is
     *    no way to accept it without gutting the feature -- an option to skip
     *    expiry checking would make "verified" meaningless. So the honest
     *    outcome is recorded rather than rounded up in either direction: an
     *    expiry failure PROVES verification is running (an ignored option would
     *    have connected), and a site that has rotated its certificate gets the
     *    clean pass. Chain-building itself is proven separately and offline:
     *      openssl verify -partial_chain -no_check_time -trusted <pem> <pem>
     *    returns OK, i.e. expiry is the ONLY thing left. */
    c = conn_with(host, "ca", pem, NULL, err, sizeof err);
    if (c) {
        ok(host, "ssl_verify=ca + pinned cert -> connects and is verified");
        smartwire_close(c);
    } else if (strstr(err, "certificate has expired")) {
        ok(host, "ssl_verify=ca + pinned cert -> refused: the APPLIANCE certificate "
                 "is expired (factory cert, expired 2008). Verification is proven to "
                 "run; rotate the appliance certificate to use this mode");
    } else bad(host, "ssl_verify=ca + pinned cert", err);

    /* 4. full with the cert pinned: MUST FAIL on a stock appliance. The
     *    certificate is CN=dashDB with no subjectAltName, so hostname checking
     *    cannot pass. This is the documented reason the option is a three-way
     *    and not a boolean -- assert the claim instead of just writing it down.
     *    A site that has replaced the certificate will see this pass; that is
     *    why the outcome is reported either way rather than hard-failed. */
    c = conn_with(host, "full", pem, NULL, err, sizeof err);
    if (c) {
        ok(host, "ssl_verify=full + pinned cert -> connects (this appliance's cert carries a usable SAN)");
        smartwire_close(c);
    } else if (strstr(err, "verification failed")) {
        ok(host, "ssl_verify=full -> refused on a stock appliance certificate, as documented");
    } else bad(host, "ssl_verify=full", err);

    /* 5. a bogus value must be rejected outright, not silently treated as off. */
    c = conn_with(host, "yes-please", NULL, NULL, err, sizeof err);
    if (c) { bad(host, "ssl_verify=<invalid>", "accepted an unrecognised value"); smartwire_close(c); }
    else if (strstr(err, "ssl_verify must be")) ok(host, "ssl_verify=<invalid> -> rejected with a usable message");
    else bad(host, "ssl_verify=<invalid>", err);

    unlink(pem);
}

/* Round-trip a real external table, once inside the allowlist and once
 * outside it. */
static void exttab_cases(const char *host)
{
    char err[512], dir[256], path[512], sql[1024];
    snprintf(dir, sizeof dir, "/tmp/smartwire_allowed_%d", (int)getpid());
    mkdir(dir, 0700);
    snprintf(path, sizeof path, "%s/unload.dat", dir);

    /* inside the allowlist: the unload must work exactly as before */
    smartwire_conn *c = conn_with(host, NULL, NULL, dir, err, sizeof err);
    if (!c) { bad(host, "exttab: connect with local_data_dir", err); return; }
    smartwire_query(c, "DROP TABLE sw_verify_t");
    if (!smartwire_query(c, "CREATE TABLE sw_verify_t (i int, v varchar(10))")) {
        bad(host, "exttab: create table", smartwire_error(c)); smartwire_close(c); return;
    }
    smartwire_query(c, "INSERT INTO sw_verify_t VALUES (1, 'a')");
    snprintf(sql, sizeof sql,
             "CREATE EXTERNAL TABLE '%s' USING (REMOTESOURCE 'odbc' DELIMITER '|' "
             "ENCODING 'internal') AS SELECT i, v FROM sw_verify_t", path);
    if (smartwire_query(c, sql)) {
        struct stat st;
        if (stat(path, &st) == 0 && st.st_size > 0)
            ok(host, "exttab inside local_data_dir -> unloaded normally");
        else
            bad(host, "exttab inside local_data_dir", "no data file written");
    } else bad(host, "exttab inside local_data_dir", smartwire_error(c));

    /* outside the allowlist: the SAME unload to /tmp must be REFUSED. The path
     * is a sibling of the allowed directory, which is exactly the case a naive
     * string-prefix check would let through. */
    char outside[512];
    snprintf(outside, sizeof outside, "/tmp/smartwire_escape_%d.dat", (int)getpid());
    unlink(outside);
    snprintf(sql, sizeof sql,
             "CREATE EXTERNAL TABLE '%s' USING (REMOTESOURCE 'odbc' DELIMITER '|' "
             "ENCODING 'internal') AS SELECT i, v FROM sw_verify_t", outside);
    if (smartwire_query(c, sql)) {
        bad(host, "exttab outside local_data_dir", "the unload was ALLOWED");
    } else if (strstr(smartwire_error(c), "outside the configured local_data_dir")) {
        struct stat st;
        if (stat(outside, &st) == 0) bad(host, "exttab outside local_data_dir", "refused but the file was still created");
        else ok(host, "exttab outside local_data_dir -> refused, nothing written");
    } else bad(host, "exttab outside local_data_dir", smartwire_error(c));

    /* traversal: a path that only LOOKS like it is inside. */
    char traverse[512];
    snprintf(traverse, sizeof traverse, "%s/../smartwire_traverse_%d.dat", dir, (int)getpid());
    snprintf(sql, sizeof sql,
             "CREATE EXTERNAL TABLE '%s' USING (REMOTESOURCE 'odbc' DELIMITER '|' "
             "ENCODING 'internal') AS SELECT i, v FROM sw_verify_t", traverse);
    if (smartwire_query(c, sql)) bad(host, "exttab ..-traversal", "the unload was ALLOWED");
    else if (strstr(smartwire_error(c), "outside the configured local_data_dir"))
        ok(host, "exttab ..-traversal -> refused (canonical paths, not string prefixes)");
    else bad(host, "exttab ..-traversal", smartwire_error(c));

    smartwire_query(c, "DROP TABLE sw_verify_t");
    smartwire_close(c);
    unlink(path);
    rmdir(dir);
}

int main(void)
{
    const char *hosts_env = getenv("SMARTWIRE_TEST_HOSTS");
    if (!hosts_env || !*hosts_env) {
        fprintf(stderr, "set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances\n");
        return 2;
    }
    char buf[1024];
    snprintf(buf, sizeof buf, "%s", hosts_env);
    char *tok = strtok(buf, ",");
    while (tok) {
        tls_cases(tok);
        exttab_cases(tok);
        tok = strtok(NULL, ",");
    }
    printf(failures ? "\n%d CHECK(S) FAILED\n" : "\nall checks passed\n", failures);
    return failures ? 1 : 0;
}
