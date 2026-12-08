/*
 * Live TLS policy test (#134 forward secrecy, #179 TLS floor).
 *
 *   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
 *   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... ./build/tls_policy_e2e
 *
 * Light on purpose: per host four connections, each runs only SELECT 1 and
 * closes with no query in flight. No object is created.
 *
 * Per host:
 *   1. security_level 3, default flags: connects; protocol is TLS 1.2 or
 *      later (#179); exactly one forward-secrecy WARNING on stderr when the
 *      session is not forward secret, none when it is.
 *   2. SMARTWIRE_REQUIRE_FORWARD_SECRECY: refused with protocol and cipher
 *      in the error when the session is not forward secret (NPS 7.2);
 *      connects and runs SELECT 1 when it is (NPS 11.2).
 *   3. ssl_verify "ca" with the appliance certificate pinned (taken from
 *      connection 1): connects at security level 1 (#179).
 * The password is never printed.
 */
#include "smartwire.h"
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int rc;

static int select1(smartwire_conn *c)
{
    smartwire_result *r = smartwire_query(c, "SELECT 1");
    int ok = r && smartwire_nrows(r) == 1 && strcmp(smartwire_value(r, 0, 0), "1") == 0;
    if (r) smartwire_result_free(r);
    return ok;
}

#define CHECK(host, cond, ...) do { printf("[%s] %s ", host, (cond) ? "ok  " : "FAIL"); \
    printf(__VA_ARGS__); printf("\n"); if (!(cond)) rc = 1; } while (0)

static int saved_stderr;
static char cap_path[] = "/tmp/sw_tls_policy_XXXXXX";

static void cap_begin(void)
{
    fflush(stderr);
    int f = mkstemp(cap_path);
    saved_stderr = dup(2);
    dup2(f, 2);
    close(f);
}

static int cap_end(void)
{
    fflush(stderr);
    dup2(saved_stderr, 2);
    close(saved_stderr);
    char buf[8192] = "";
    FILE *f = fopen(cap_path, "r");
    size_t n = f ? fread(buf, 1, sizeof buf - 1, f) : 0;
    buf[n] = 0;
    if (f) fclose(f);
    unlink(cap_path);
    strcpy(cap_path, "/tmp/sw_tls_policy_XXXXXX");
    int count = 0;
    for (char *p = buf; (p = strstr(p, "TLS session without forward secrecy")); p++) count++;
    return count;
}

int main(void)
{
    const char *hosts_env = getenv("SMARTWIRE_TEST_HOSTS");
    const char *user = getenv("SMARTWIRE_TEST_USER");
    const char *pass = getenv("SMARTWIRE_TEST_PASSWORD");
    const char *db = getenv("SMARTWIRE_TEST_DB");
    if (!hosts_env || !*hosts_env || !user || !pass || !db) {
        fprintf(stderr, "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, "
                        "SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB\n");
        return 2;
    }
    char buf[1024];
    snprintf(buf, sizeof buf, "%s", hosts_env);
    for (char *host = strtok(buf, ","); host; host = strtok(NULL, ",")) {
        smartwire_opts o; memset(&o, 0, sizeof o);
        o.host = host; o.port = 5480; o.database = db; o.user = user; o.password = pass;
        o.security_level = 3;
        char err[512] = "";

        /* 1. default */
        cap_begin();
        smartwire_conn *c = smartwire_connect_opts(&o, err, sizeof err);
        int ok1 = c && select1(c);
        int warnings = cap_end();
        if (!c) { CHECK(host, 0, "default connect: %s", err); continue; }
        char proto[32], cipher[64];
        snprintf(proto, sizeof proto, "%s", smartwire_tls_protocol(c));
        snprintf(cipher, sizeof cipher, "%s", smartwire_tls_cipher(c));
        int fs = smartwire_tls_forward_secret(c);
        char *pem = smartwire_tls_peer_cert_pem(c);
        smartwire_close(c);
        CHECK(host, ok1, "default connect, SELECT 1: %s %s forward_secret=%d", proto, cipher, fs);
        CHECK(host, strcmp(proto, "TLSv1.2") == 0 || strcmp(proto, "TLSv1.3") == 0,
              "protocol is TLS 1.2 or later (%s)", proto);
        CHECK(host, warnings == (fs == 0 ? 1 : 0), "forward-secrecy warnings on stderr: %d", warnings);

        /* 2. require forward secrecy */
        err[0] = 0;
        c = smartwire_connect_opts_flags(&o, SMARTWIRE_REQUIRE_FORWARD_SECRECY, err, sizeof err);
        if (fs == 0)
            CHECK(host, !c && strstr(err, proto) && strstr(err, cipher),
                  "require_forward_secrecy refuses: %s", c ? "(connected)" : err);
        else
            CHECK(host, c && select1(c), "require_forward_secrecy connects, SELECT 1 (%s)", err);
        smartwire_close(c);

        /* 3. pinned certificate, ssl_verify "ca" */
        char pin[] = "/tmp/sw_tls_pin_XXXXXX";
        int pf = mkstemp(pin);
        if (pf < 0 || !pem || write(pf, pem, strlen(pem)) != (ssize_t)strlen(pem)) {
            CHECK(host, 0, "could not write the pinned certificate");
        } else {
            o.ssl_verify = "ca"; o.ssl_root_cert = pin;
            err[0] = 0;
            c = smartwire_connect_opts(&o, err, sizeof err);
            CHECK(host, c && select1(c), "ssl_verify=ca, pinned certificate, SELECT 1 (%s)", err);
            smartwire_close(c);
        }
        if (pf >= 0) { close(pf); unlink(pin); }
        smartwire_free_string(pem);
    }
    printf(rc ? "tls_policy_e2e: FAILED\n" : "tls_policy_e2e: all ok\n");
    return rc;
}
