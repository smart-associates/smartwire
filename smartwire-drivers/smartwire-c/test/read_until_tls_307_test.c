/*
 * Regression test for #307 S1/S2: sw_read_until over TLS.
 *
 * A server that ends the session with TCP FIN and no close_notify gives
 * SSL_ERROR_SSL (reason "unexpected eof while reading") on OpenSSL 3, with
 * errno 0. sw_read_until must return 0 (closed), not -2, and must leave no
 * error in the OpenSSL queue. It must also restore the blocking flag of the
 * socket. Unity build WITH TLS; the fake server is in fake_tls_appliance.h.
 */
#define _GNU_SOURCE
#include "../src/smartwire.c"
#include "fake_tls_appliance.h"

static int failures;
#define CHECK(cond, ...) do { if (cond) { printf("ok   "); printf(__VA_ARGS__); printf("\n"); } \
    else { failures++; fprintf(stderr, "FAIL "); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

static const fake_cfg TLS12 = { 1, TLS1_2_VERSION, TLS1_2_VERSION, "ECDHE-RSA-AES256-GCM-SHA384", 2048, NULL, NULL };
static const fake_cfg TLS13 = { 1, TLS1_3_VERSION, TLS1_3_VERSION, NULL, 2048, NULL, NULL };

static void run(const fake_cfg *cfg, int mode, const char *label)
{
    fake_srv s;
    fake_end_after_ready = mode;
    fake_start(&s, cfg);
    smartwire_opts o; memset(&o, 0, sizeof o);
    o.host = "127.0.0.1"; o.port = s.port; o.database = "DB";
    o.user = "u307"; o.password = "dummy";
    char err[512];
    smartwire_conn *c = smartwire_connect_opts(&o, err, sizeof err);
    CHECK(c != NULL, "%s: connects (err=[%s])", label, err);
    if (c) {
        /* the fake sends "abc" and ends the session; the reply is not read */
        {
            const char *q = "SELECT c307_end";
            size_t ql = strlen(q) + 1;
            unsigned char *fr = malloc(5 + ql);
            fr[0] = 'P'; put_i32(fr + 1, 0); memcpy(fr + 5, q, ql);
            CHECK(raw_write(c, fr, 5 + ql) == 0, "%s: the query is sent", label);
            free(fr);
        }
        int before = fcntl(c->fd, F_GETFL, 0);
        char buf[16];
        long long until = sw_now_ms() + 5000;
        ssize_t got = 0, r;
        /* the 3 bytes, then the end of the session */
        while ((r = sw_read_until(c, buf + got, sizeof buf - (size_t)got, until)) > 0) got += r;
        CHECK(got == 3 && memcmp(buf, "abc", 3) == 0, "%s: the data before the end arrives", label);
        CHECK(r == 0, "%s: the end is a close, rc 0 (got %zd)", label, r);
        CHECK(ERR_peek_error() == 0, "%s: no error left in the OpenSSL queue", label);
        int after = fcntl(c->fd, F_GETFL, 0);
        CHECK(((before ^ after) & O_NONBLOCK) == 0, "%s: the blocking flag is restored", label);
        smartwire_close(c);
    }
    fake_finish(&s);
}

int main(void)
{
    signal(SIGPIPE, SIG_IGN);
    run(&TLS12, 1, "TLS1.2 close_notify");
    run(&TLS12, 2, "TLS1.2 no close_notify");
    run(&TLS13, 1, "TLS1.3 close_notify");
    run(&TLS13, 2, "TLS1.3 no close_notify");
    fake_end_after_ready = 0;
    printf(failures ? "FAILED\n" : "all ok\n");
    return failures != 0;
}
