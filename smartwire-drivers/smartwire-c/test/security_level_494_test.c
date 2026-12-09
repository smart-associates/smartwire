/*
 * Regression test for #494: smartwire_connect_opts refuses a security_level
 * outside 0..3 and a missing ssl_root_cert before any network I/O, at every
 * level. The host is a closed local port: if the guard did not fire, the
 * error would be "connect ...", not the message asserted here.
 */
#include "../include/smartwire.h"
#include <stdio.h>
#include <string.h>

static int failures;

static void expect(int level, const char *root, const char *verify, const char *want)
{
    smartwire_opts o; memset(&o, 0, sizeof o);
    o.host = "127.0.0.1"; o.port = 1; o.database = "D"; o.user = "U"; o.password = "P";
    o.security_level = level; o.ssl_root_cert = root; o.ssl_verify = verify;
    char err[512] = "";
    smartwire_conn *c = smartwire_connect_opts(&o, err, sizeof err);
    if (c) { smartwire_close(c); failures++; fprintf(stderr, "FAIL level %d: connected\n", level); return; }
    if (strstr(err, want)) printf("ok   level %d root=%s -> %s\n", level, root ? root : "-", err);
    else { failures++; fprintf(stderr, "FAIL level %d root=%s: [%s] lacks [%s]\n", level, root ? root : "-", err, want); }
}

int main(void)
{
    expect(-1, NULL, NULL, "security_level must be 0 to 3 (got -1)");
    expect(4, NULL, NULL, "security_level must be 0 to 3 (got 4)");
    expect(9, NULL, NULL, "security_level must be 0 to 3 (got 9)");
    for (int l = 0; l <= 3; l++)
        expect(l, "/nonexistent/494.pem", NULL, "ssl_root_cert=\"/nonexistent/494.pem\" cannot be read");
    expect(0, NULL, NULL, "connect 127.0.0.1");   /* valid level: reaches the network */
    expect(3, NULL, NULL, "connect 127.0.0.1");
    if (failures) { fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    printf("security_level_494_test: all passed\n");
    return 0;
}
