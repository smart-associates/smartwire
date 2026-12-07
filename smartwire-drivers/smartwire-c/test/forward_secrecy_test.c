/*
 * Regression test for #134 phase 2: a TLS session without forward secrecy.
 *
 * NPS 7.2 picks TLS 1.2 AES256-SHA256: static RSA key exchange. A recorded
 * session can then be decrypted later with the server's RSA key. The library
 * must:
 *   1. connect by default, and write ONE warning per connection to stderr;
 *   2. with SMARTWIRE_REQUIRE_FORWARD_SECRECY, close the session before any
 *      authentication message and fail with an error that names the
 *      protocol and the cipher;
 *   3. write no warning for ECDHE (TLS 1.2) and TLS 1.3;
 *   4. ignore the flag when the session is not TLS;
 *   5. report protocol, cipher and the forward-secrecy flag through
 *      smartwire_tls_protocol/_cipher/_forward_secret.
 *
 * Unity build (#include the .c) WITH TLS. The fake appliance is in
 * fake_tls_appliance.h.
 */
#define _GNU_SOURCE
#include "../src/smartwire.c"
#include "fake_tls_appliance.h"

#define WARN_NEEDLE "TLS session without forward secrecy"
static const char *CAP = "build/forward_secrecy_stderr.txt";
static int failures;

#define CHECK(cond, ...) do { if (cond) { printf("ok   "); printf(__VA_ARGS__); printf("\n"); } \
    else { failures++; fprintf(stderr, "FAIL "); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

static const fake_cfg RSA_KX = { 1, TLS1_2_VERSION, TLS1_2_VERSION, "AES256-SHA256", 2048, NULL, NULL };
static const fake_cfg ECDHE  = { 1, TLS1_2_VERSION, TLS1_2_VERSION, "ECDHE-RSA-AES256-GCM-SHA384", 2048, NULL, NULL };
static const fake_cfg TLS13  = { 1, TLS1_3_VERSION, TLS1_3_VERSION, NULL, 2048, NULL, NULL };
static const fake_cfg NO_TLS = { 0, 0, 0, NULL, 2048, NULL, NULL };

typedef struct {
    smartwire_conn *c;
    char err[512];
    int warnings;
    char out[8192];
    fake_report rep;
    char protocol[32], cipher[64];
    int fs;
} run_result;

/* Connect to a fresh fake appliance, run one query, close. */
static run_result run(const fake_cfg *cfg, int security_level, unsigned flags)
{
    run_result r; memset(&r, 0, sizeof r);
    fake_srv s;
    fake_start(&s, cfg);
    smartwire_opts o; memset(&o, 0, sizeof o);
    o.host = "127.0.0.1"; o.port = s.port; o.database = "DB";
    o.user = "fsvictim134"; o.password = "S3cretDummy";
    o.security_level = security_level;
    capture_stderr_begin(CAP);
    r.c = smartwire_connect_opts_flags(&o, flags, r.err, sizeof r.err);
    if (r.c) {
        const char *p = smartwire_tls_protocol(r.c), *ci = smartwire_tls_cipher(r.c);
        snprintf(r.protocol, sizeof r.protocol, "%s", p ? p : "(null)");
        snprintf(r.cipher, sizeof r.cipher, "%s", ci ? ci : "(null)");
        r.fs = smartwire_tls_forward_secret(r.c);
        /* a query after the connect must not warn again */
        smartwire_result *q = smartwire_query(r.c, "SELECT 1");
        if (q) smartwire_result_free(q);
    }
    smartwire_close(r.c);
    r.warnings = capture_stderr_end(WARN_NEEDLE, r.out, sizeof r.out);
    r.rep = fake_finish(&s);
    return r;
}

int main(void)
{
    signal(SIGPIPE, SIG_IGN);
    run_result r;

    /* 1. default: RSA key exchange connects and warns once */
    r = run(&RSA_KX, 2, 0);
    CHECK(r.c != NULL, "rsa_kx connects by default (err=[%s])", r.err);
    CHECK(r.warnings == 1, "rsa_kx writes exactly one warning (got %d)", r.warnings);
    CHECK(strstr(r.out, "(TLSv1.2 AES256-SHA256)") != NULL,
          "the warning names protocol and cipher: %.200s", r.out);
    CHECK(strstr(r.out, "require_forward_secrecy") != NULL, "the warning names the option");
    CHECK(strcmp(r.protocol, "TLSv1.2") == 0 && strcmp(r.cipher, "AES256-SHA256") == 0,
          "tls getters give %s %s", r.protocol, r.cipher);
    CHECK(r.fs == 0, "smartwire_tls_forward_secret is 0 for RSA key exchange (got %d)", r.fs);
    CHECK(r.rep.handshake_ok == 1 && r.rep.bytes > 0,
          "the fake server counts the authentication bytes of an accepted session (%ld)",
          r.rep.bytes);

    /* a second connection warns again: one warning per connection */
    r = run(&RSA_KX, 3, 0);
    CHECK(r.c != NULL && r.warnings == 1, "second rsa_kx connection warns once more (got %d)", r.warnings);

    /* 2. ECDHE and TLS 1.3: forward secret, no warning */
    r = run(&ECDHE, 2, 0);
    CHECK(r.c != NULL && r.warnings == 0 && r.fs == 1,
          "ecdhe connects, no warning, fs=1 (c=%p warnings=%d fs=%d %s %s err=[%s])",
          (void *)r.c, r.warnings, r.fs, r.protocol, r.cipher, r.err);
    r = run(&TLS13, 2, 0);
    CHECK(r.c != NULL && r.warnings == 0 && r.fs == 1 && strcmp(r.protocol, "TLSv1.3") == 0,
          "tls1.3 connects, no warning, fs=1 (warnings=%d fs=%d %s %s err=[%s])",
          r.warnings, r.fs, r.protocol, r.cipher, r.err);

    /* 3. the opt-in flag refuses RSA key exchange before authentication */
    r = run(&RSA_KX, 3, SMARTWIRE_REQUIRE_FORWARD_SECRECY);
    CHECK(r.c == NULL, "require_forward_secrecy refuses rsa_kx");
    CHECK(strstr(r.err, "TLSv1.2") && strstr(r.err, "AES256-SHA256") &&
          strstr(r.err, "forward secrecy"),
          "the error names protocol and cipher: [%s]", r.err);
    CHECK(r.rep.handshake_ok == 1 && r.rep.bytes == 0,
          "the server got no byte after the handshake: no USER, no password "
          "(hs=%d bytes=%ld)", r.rep.handshake_ok, r.rep.bytes);

    /* the flag accepts forward-secret sessions */
    r = run(&ECDHE, 3, SMARTWIRE_REQUIRE_FORWARD_SECRECY);
    CHECK(r.c != NULL, "require_forward_secrecy accepts ecdhe (err=[%s])", r.err);
    r = run(&TLS13, 3, SMARTWIRE_REQUIRE_FORWARD_SECRECY);
    CHECK(r.c != NULL, "require_forward_secrecy accepts tls1.3 (err=[%s])", r.err);

    /* 4. (amendment) the flag demands TLS: a server that declines TLS is
     * refused before any login byte; without the flag nothing changes */
    for (int lvl = 0; lvl <= 2; lvl += 2) {
        r = run(&NO_TLS, lvl, SMARTWIRE_REQUIRE_FORWARD_SECRECY);
        CHECK(r.c == NULL && strstr(r.err, "require_forward_secrecy needs a TLS session"),
              "security_level %d, server declines TLS: refused [%s]", lvl, r.err);
        CHECK(r.rep.bytes == 0 && r.rep.eof == 1,
              "security_level %d: no login byte reached the server, and it saw EOF "
              "(bytes %ld eof %d)", lvl, r.rep.bytes, r.rep.eof);
        CHECK(r.rep.level == 2, "security_level %d + flag asks for TLS: level %d sent",
              lvl, r.rep.level);
    }
    /* (amendment 2) level 0 + flag asks for TLS, so a TLS server connects */
    r = run(&ECDHE, 0, SMARTWIRE_REQUIRE_FORWARD_SECRECY);
    CHECK(r.c != NULL && r.fs == 1 && r.rep.level == 2,
          "security_level 0 + flag: asks for TLS (level %d) and connects over %s (err=[%s])",
          r.rep.level, r.protocol, r.err);
    /* the refusal of a non-forward-secret session also closes the socket */
    r = run(&RSA_KX, 3, SMARTWIRE_REQUIRE_FORWARD_SECRECY);
    CHECK(r.c == NULL && r.rep.eof == 1, "rsa_kx refusal: the server saw EOF (eof %d)", r.rep.eof);
    r = run(&NO_TLS, 0, 0);
    CHECK(r.c != NULL && r.warnings == 0 && r.rep.bytes > 0 && r.rep.level == 0,
          "without the flag a cleartext session connects as before (err=[%s])", r.err);
    CHECK(strcmp(r.protocol, "(null)") == 0 && strcmp(r.cipher, "(null)") == 0 && r.fs == -1,
          "cleartext: protocol and cipher NULL, forward_secret -1 (%s %s %d)",
          r.protocol, r.cipher, r.fs);
    {   /* security_level 1 never asks for TLS: refused before any network I/O */
        smartwire_opts o; memset(&o, 0, sizeof o);
        o.host = "127.0.0.1"; o.port = 1; o.database = "DB"; o.user = "u"; o.password = "p";
        o.security_level = 1;
        char err[512] = "";
        smartwire_conn *c = smartwire_connect_opts_flags(&o, SMARTWIRE_REQUIRE_FORWARD_SECRECY,
                                                         err, sizeof err);
        CHECK(c == NULL && strstr(err, "require_forward_secrecy needs a TLS session") &&
              !strstr(err, "Connection refused"), "security_level 1: refused before any I/O [%s]", err);
        smartwire_close(c);
    }

    /* 5. an unknown flag bit is refused, before any network I/O */
    {
        smartwire_opts o; memset(&o, 0, sizeof o);
        o.host = "127.0.0.1"; o.port = 1; o.database = "DB"; o.user = "u"; o.password = "p";
        char err[256] = "";
        smartwire_conn *c = smartwire_connect_opts_flags(&o, 0x80000000u, err, sizeof err);
        CHECK(c == NULL && strstr(err, "unknown flag"), "unknown flag refused: [%s]", err);
        smartwire_close(c);
    }

    /* 6. the getters are NULL-safe */
    CHECK(smartwire_tls_protocol(NULL) == NULL && smartwire_tls_cipher(NULL) == NULL &&
          smartwire_tls_forward_secret(NULL) == -1, "tls getters are NULL-safe");

    if (failures) { fprintf(stderr, "forward_secrecy_test: %d FAILED\n", failures); return 1; }
    printf("forward_secrecy_test: all ok\n");
    return 0;
}
