/*
 * Regression test for #746 and #747. Unity build.
 *
 * #746: a write to a socket that the peer closed must return an error. It
 * must not end the process with SIGPIPE. The test keeps the default SIGPIPE
 * action, so a missing guard kills the test with signal 13.
 *   1. raw_write() on a socket pair whose peer is closed (plain path).
 *   2. smartwire_connect_opts() against a listener that closes at once,
 *      repeated (the steps of the issue).
 *   3. The guard that wraps the TLS calls: it must absorb a SIGPIPE that
 *      the guarded call raises, and keep one that was already pending.
 * #747: a port outside 1..65535 is refused before any network I/O.
 */
#define _GNU_SOURCE
#include "../src/smartwire.c"
#include <arpa/inet.h>

static int fails;
#define CHECK(c, ...) do { if (!(c)) { fails++; fprintf(stderr, "FAIL: " __VA_ARGS__); fputc('\n', stderr); } } while (0)

static volatile int hits;
static int lfd;

static void *closer(void *a)
{
    (void)a;
    for (;;) {
        int s = accept(lfd, NULL, NULL);
        if (s < 0) return NULL;
        hits++;
        /* A reset, as a firewall or a restarted server gives. */
        struct linger l = {1, 0};
        setsockopt(s, SOL_SOCKET, SO_LINGER, &l, sizeof l);
        close(s);
    }
}

int main(void)
{
    /* 1. plain path */
    int sp[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sp)) return 2;
    close(sp[1]);
    smartwire_conn *c = calloc(1, sizeof *c);
    c->fd = sp[0];
    int r1 = raw_write(c, "abcd", 4);
    int r2 = raw_write(c, "abcd", 4);
    CHECK(r1 == -1 && r2 == -1, "raw_write to a closed peer must fail (%d, %d)", r1, r2);
    CHECK(strstr(c->err, "Broken pipe") != NULL, "error text: [%s]", c->err);
    printf("ok   raw_write to a closed peer returns an error: %s\n", c->err);
    close(sp[0]); free(c);

    /* 2. connect against a peer that closes at once */
    lfd = socket(AF_INET, SOCK_STREAM, 0);
    int one = 1; setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in a = {0}; a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(lfd, (struct sockaddr *)&a, sizeof a) || listen(lfd, 16)) return 2;
    socklen_t al = sizeof a; getsockname(lfd, (struct sockaddr *)&a, &al);
    pthread_t th; pthread_create(&th, NULL, closer, NULL);
    for (int i = 0; i < 30; i++) {
        smartwire_opts o; memset(&o, 0, sizeof o);
        o.host = "127.0.0.1"; o.port = ntohs(a.sin_port); o.database = "D"; o.user = "U"; o.password = "P";
        char err[512] = "";
        smartwire_conn *k = smartwire_connect_opts(&o, err, sizeof err);
        if (k) { smartwire_close(k); fails++; fprintf(stderr, "FAIL: connect to a closing peer succeeded\n"); break; }
        if (!*err) { fails++; fprintf(stderr, "FAIL: no error text\n"); break; }
    }
    printf("ok   30 connects to a closing peer returned errors; the process lived\n");

    /* #747: the refused ports never reach the listener */
    int before = hits;
    int bad[] = {70000, 65536, 0, -1, -5480, 1 << 20};
    for (size_t i = 0; i < sizeof bad / sizeof *bad; i++) {
        smartwire_opts o; memset(&o, 0, sizeof o);
        o.host = "127.0.0.1"; o.port = bad[i]; o.database = "D"; o.user = "U"; o.password = "P";
        char err[512] = "";
        smartwire_conn *k = smartwire_connect_opts(&o, err, sizeof err);
        char want[128]; snprintf(want, sizeof want, "port must be an integer from 1 to 65535 (got %d)", bad[i]);
        CHECK(!k && strstr(err, want), "port %d: [%s]", bad[i], err);
        if (k) smartwire_close(k);
        CHECK(!smartwire_connect("127.0.0.1", bad[i], "D", "U", "P", 0, err, sizeof err) && strstr(err, want),
              "smartwire_connect port %d: [%s]", bad[i], err);
    }
    usleep(200000);
    CHECK(hits == before, "a refused port opened %d connection(s)", hits - before);
    printf("ok   ports 70000, 65536, 0, -1, -5480 and 1<<20 are refused before any I/O\n");

#if !defined(SMARTWIRE_NO_TLS) && !defined(SO_NOSIGPIPE)
    /* 3. the guard around the TLS calls */
    {
        sigset_t s, p; sigemptyset(&s); sigaddset(&s, SIGPIPE);
        int pp[2]; if (pipe(pp)) return 2;
        close(pp[0]);
        sw_sigpipe_guard g;
        sw_sigpipe_block(&g);
        ssize_t w = write(pp[1], "x", 1);              /* raises SIGPIPE: blocked, so pending */
        sw_sigpipe_unblock(&g);                        /* removes it; a pending one would kill us here */
        sigemptyset(&p); sigpending(&p);
        CHECK(w < 0 && errno == EPIPE, "the plain write must fail with EPIPE");
        CHECK(!sigismember(&p, SIGPIPE), "the guard left a pending SIGPIPE");
        pthread_sigmask(SIG_BLOCK, &s, NULL);          /* a caller that blocks SIGPIPE itself */
        sw_sigpipe_block(&g); sw_sigpipe_unblock(&g);
        sigset_t cur; pthread_sigmask(SIG_BLOCK, NULL, &cur);
        CHECK(sigismember(&cur, SIGPIPE) == 1, "the guard changed the mask of the caller");
        printf("ok   the TLS guard absorbs its own SIGPIPE and keeps the caller mask\n");
    }
#endif
    shutdown(lfd, SHUT_RDWR); close(lfd);
    if (fails) { fprintf(stderr, "%d failure(s)\n", fails); return 1; }
    printf("sigpipe_746_test: all passed\n");
    return 0;
}
