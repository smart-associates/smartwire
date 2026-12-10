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
 *   4. (reopened) TLS on a peer that closed after the handshake: read_n()
 *      (SSL_read), sw_read_until() (SSL_read) and SSL_shutdown(). OpenSSL
 *      writes an alert from inside these calls. Before the fix that write
 *      raised SIGPIPE and the test died with signal 13 (exit 141).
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


#ifndef SMARTWIRE_NO_TLS
/* A TLS server on one end of a socket pair. mode 0: close right after the
 * handshake. mode 1: send a corrupt application record, then close (the
 * client must answer with a bad_record_mac alert). */
static EVP_PKEY *t_key;
static X509 *t_cert;
typedef struct { int fd; int mode; } t_srv_arg;

static void *t_server(void *a)
{
    t_srv_arg *t = a;
    SSL_CTX *ctx = SSL_CTX_new(TLS_server_method());
    SSL_CTX_use_certificate(ctx, t_cert);
    SSL_CTX_use_PrivateKey(ctx, t_key);
    SSL_CTX_set_num_tickets(ctx, 0);
    SSL *s = SSL_new(ctx);
    SSL_set_fd(s, t->fd);
    if (SSL_accept(s) == 1 && t->mode == 1) {
        static const unsigned char bad[] = {0x17, 0x03, 0x03, 0x00, 0x20,
            1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32};
        if (write(t->fd, bad, sizeof bad) < 0) {}
    }
    close(t->fd);                                       /* no close_notify */
    SSL_free(s); SSL_CTX_free(ctx);
    return NULL;
}

/* Connect a client conn through the production BIO binding. Returns NULL
 * when the handshake failed. */
static smartwire_conn *t_client(int mode, pthread_t *th, t_srv_arg *arg)
{
    int sp[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sp)) return NULL;
    arg->fd = sp[1]; arg->mode = mode;
    pthread_create(th, NULL, t_server, arg);
    smartwire_conn *c = calloc(1, sizeof *c);
    c->fd = sp[0];
    c->ssl_ctx = SSL_CTX_new(TLS_client_method());
    c->ssl = SSL_new(c->ssl_ctx);
    if (!sw_ssl_bind_fd(c->ssl, sp[0]) || SSL_connect(c->ssl) != 1) return NULL;
    pthread_join(*th, NULL);                            /* the peer is gone now */
    usleep(20000);
    return c;
}

static void t_free(smartwire_conn *c)
{
    SSL_free(c->ssl); SSL_CTX_free(c->ssl_ctx); close(c->fd); free(c);
}
#endif

int main(void)
{
    /* A parent shell may ignore or block SIGPIPE; the test needs the default. */
    signal(SIGPIPE, SIG_DFL);
    { sigset_t u; sigemptyset(&u); sigaddset(&u, SIGPIPE); pthread_sigmask(SIG_UNBLOCK, &u, NULL); }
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
        pthread_sigmask(SIG_UNBLOCK, &s, NULL);        /* section 4 needs the default mask */
        printf("ok   the TLS guard absorbs its own SIGPIPE and keeps the caller mask\n");
    }
#endif
#ifndef SMARTWIRE_NO_TLS
    /* 4. TLS calls that write from inside, on a dead peer */
    {
        t_key = EVP_RSA_gen(2048);
        t_cert = X509_new();
        ASN1_INTEGER_set(X509_get_serialNumber(t_cert), 1);
        X509_gmtime_adj(X509_getm_notBefore(t_cert), -60);
        X509_gmtime_adj(X509_getm_notAfter(t_cert), 3600);
        X509_set_pubkey(t_cert, t_key);
        X509_set_issuer_name(t_cert, X509_get_subject_name(t_cert));
        X509_sign(t_cert, t_key, EVP_sha256());
        for (int mode = 0; mode < 2; mode++) {
            pthread_t th; t_srv_arg arg;
            smartwire_conn *k = t_client(mode, &th, &arg);
            CHECK(k != NULL, "mode %d: the TLS handshake failed", mode);
            if (!k) continue;
            unsigned char b[8];
            int r = read_n(k, b, sizeof b);
            CHECK(r == -1 && strstr(k->err, "SSL_read failed"), "mode %d read_n: %d [%s]", mode, r, k->err);
            r = raw_write(k, "abcd", 4);
            CHECK(r == -1, "mode %d: SSL_write to a dead peer returned %d", mode, r);
            int sd = SSL_shutdown(k->ssl);
            CHECK(sd < 0 || sd == 0 || sd == 1, "mode %d SSL_shutdown", mode);
            t_free(k);
            printf("ok   TLS mode %d: SSL_read, SSL_write and SSL_shutdown on a dead peer return errors\n", mode);
        }
        /* sw_read_until (the login reader) on a corrupt record + close */
        pthread_t th; t_srv_arg arg;
        smartwire_conn *k = t_client(1, &th, &arg);
        CHECK(k != NULL, "read_until: the TLS handshake failed");
        if (k) {
            unsigned char b[8];
            ssize_t r = sw_read_until(k, b, sizeof b, sw_now_ms() + 2000);
            CHECK(r == -2 || r == 0, "sw_read_until on a corrupt record returned %zd", r);
            SSL_shutdown(k->ssl);
            t_free(k);
            printf("ok   sw_read_until on a dead TLS peer returns an error\n");
        }
        X509_free(t_cert); EVP_PKEY_free(t_key);
    }
#endif
    shutdown(lfd, SHUT_RDWR); close(lfd);
    if (fails) { fprintf(stderr, "%d failure(s)\n", fails); return 1; }
    printf("sigpipe_746_test: all passed\n");
    return 0;
}
