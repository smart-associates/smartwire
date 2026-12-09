/*
 * Regression test for #752: a certificate check (ssl_verify ca/full or an
 * ssl_root_cert) needs a TLS session.
 *   1. At security_level 1 it is refused before any network I/O, with a
 *      configuration error and no "on-path attacker" text.
 *   2. At security_level 0 the client asks for TLS (level 2 on the wire), as
 *      require_forward_secrecy does; before, it sent 0 and the server
 *      answered 'N'.
 * Unity build WITH TLS. The fake appliance is in fake_tls_appliance.h.
 */
#define _GNU_SOURCE
#include "../src/smartwire.c"
#include "fake_tls_appliance.h"

static int failures;
#define CHECK(cond, ...) do { if (cond) { printf("ok   "); printf(__VA_ARGS__); printf("\n"); } \
    else { failures++; fprintf(stderr, "FAIL "); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

static const fake_cfg NO_TLS = { 0, 0, 0, NULL, 2048, NULL, NULL };

static void level1(const char *root, const char *verify)
{
    smartwire_opts o; memset(&o, 0, sizeof o);
    o.host = "127.0.0.1"; o.port = 1; o.database = "D"; o.user = "U"; o.password = "P";
    o.security_level = 1; o.ssl_root_cert = root; o.ssl_verify = verify;
    char err[512] = "";
    smartwire_conn *c = smartwire_connect_opts(&o, err, sizeof err);
    CHECK(c == NULL && strstr(err, "needs TLS, but security_level=1 allows only cleartext") &&
          !strstr(err, "on-path") && !strstr(err, "connect 127"),
          "level 1 verify=%s root=%s refused before any I/O [%s]", verify ? verify : "-", root ? root : "-", err);
    if (c) smartwire_close(c);
}

int main(void)
{
    signal(SIGPIPE, SIG_IGN);
    level1(NULL, "ca");
    level1(NULL, "full");
    level1("test/tls_cert_level_752_test.c", NULL);   /* any readable file passes the fopen check */
    for (int i = 0; i < 2; i++) {
        fake_srv s; fake_start(&s, &NO_TLS);
        smartwire_opts o; memset(&o, 0, sizeof o);
        o.host = "127.0.0.1"; o.port = s.port; o.database = "DB"; o.user = "u"; o.password = "p";
        o.security_level = 0; o.ssl_verify = i ? NULL : "ca";
        o.ssl_root_cert = i ? "test/tls_cert_level_752_test.c" : NULL;
        char err[512] = "";
        smartwire_conn *c = smartwire_connect_opts(&o, err, sizeof err);
        fake_report rep = fake_finish(&s);
        CHECK(c == NULL && rep.level == 2, "level 0 + certificate check asks for TLS: level %d sent [%s]", rep.level, err);
        if (c) smartwire_close(c);
    }
    if (failures) { fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    printf("tls_cert_level_752_test: all passed\n");
    return 0;
}
