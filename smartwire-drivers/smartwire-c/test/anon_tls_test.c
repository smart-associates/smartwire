/*
 * Regression test for #40: with ssl_verify "ca" or "full", a server that
 * offers only anonymous (aNULL) suites must be refused.
 *
 * Part 1 (end to end): a forked fake appliance on 127.0.0.1 answers the
 * cleartext handshake, says 'S' to SSL_NEGOTIATE, then relays the socket to
 * a certificate-less `openssl s_server -nocert -cipher 'aNULL:@SECLEVEL=0'`.
 * Before the fix, the handshake completed (ADH/AECDH) and the client sent
 * its USER frame over the unauthenticated channel. The test asserts that the
 * connect fails AND that s_server received no application data.
 *
 * Part 2 (the guard itself): the cipher list now stops the handshake before
 * the peer-certificate check can run, so the check is driven directly. A
 * client and an anonymous server complete a handshake over an in-memory BIO
 * pair, and tls_require_peer_cert() must refuse the result.
 *
 * Unity build (#include the .c) WITH TLS, to reach the static helper.
 */
#define _GNU_SOURCE   /* memmem */
#include "../src/smartwire.c"

#include <arpa/inet.h>
#include <assert.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <sys/wait.h>

#define USERNAME "anonvictim40"

static int read_full(int fd, void *buf, size_t n)
{
    while (n) {
        ssize_t r = read(fd, buf, n);
        if (r <= 0) return -1;
        buf = (char *)buf + r; n -= (size_t)r;
    }
    return 0;
}

static int listen_loopback(int *port)
{
    int lfd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a; memset(&a, 0, sizeof a);
    a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    int one = 1;
    setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    assert(bind(lfd, (struct sockaddr *)&a, sizeof a) == 0 && listen(lfd, 1) == 0);
    socklen_t al = sizeof a;
    assert(getsockname(lfd, (struct sockaddr *)&a, &al) == 0);
    *port = ntohs(a.sin_port);
    return lfd;
}

static int connect_loopback(int port)
{
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a; memset(&a, 0, sizeof a);
    a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    a.sin_port = htons((uint16_t)port);
    if (connect(fd, (struct sockaddr *)&a, sizeof a) < 0) { close(fd); return -1; }
    return fd;
}

/* Child: NZ prelude in cleartext, then relay bytes to s_server. */
static void fake_appliance(int lfd, int tls_port)
{
    alarm(15);
    int fd = accept(lfd, NULL, NULL);
    if (fd < 0) _exit(2);
    for (;;) {
        unsigned char h[4], p[512];
        if (read_full(fd, h, 4)) _exit(3);
        uint32_t total = ((uint32_t)h[0] << 24) | (h[1] << 16) | (h[2] << 8) | h[3];
        if (total < 6 || total - 4 > sizeof p) _exit(3);
        if (read_full(fd, p, total - 4)) _exit(3);
        unsigned op = (p[0] << 8) | p[1];
        if (op == 11) { if (write(fd, "S", 1) != 1) _exit(3); continue; }  /* SSL_NEGOTIATE */
        if (op == 12) break;                                                /* SSL_CONNECT: no reply */
        if (write(fd, "N", 1) != 1) _exit(3);
    }
    int up = connect_loopback(tls_port);
    if (up < 0) _exit(4);
    struct pollfd pf[2] = { { fd, POLLIN, 0 }, { up, POLLIN, 0 } };
    unsigned char buf[16384];
    for (;;) {
        if (poll(pf, 2, -1) <= 0) break;
        int from = (pf[0].revents & (POLLIN | POLLHUP)) ? 0 : 1;
        ssize_t n = read(pf[from].fd, buf, sizeof buf);
        if (n <= 0) break;
        if (write(pf[!from].fd, buf, (size_t)n) != n) break;
    }
    _exit(0);
}

static const char *S_OUT = "build/anon_tls_s_server.out";

static int s_stdin_w = -1;

static pid_t start_s_server(int port)
{
    /* s_server shuts down at end of stdin, so stdin is a pipe that this
     * process holds open until the test ends (s_stdin_w). */
    int sp[2]; assert(pipe(sp) == 0);
    unlink(S_OUT);
    pid_t pid = fork();
    if (pid == 0) {
        int out = open(S_OUT, O_WRONLY | O_CREAT | O_TRUNC, 0600);
        close(sp[1]);
        dup2(sp[0], 0); dup2(out, 1); dup2(out, 2);
        char acc[32]; snprintf(acc, sizeof acc, "127.0.0.1:%d", port);
        execlp("openssl", "openssl", "s_server", "-accept", acc, "-nocert",
               "-cipher", "aNULL:@SECLEVEL=0", "-tls1_2", "-naccept", "1",
               (char *)NULL);
        _exit(127);
    }
    close(sp[0]);
    s_stdin_w = sp[1];
    /* wait until s_server prints ACCEPT */
    for (int i = 0; i < 100; i++) {
        FILE *f = fopen(S_OUT, "r");
        char line[256]; int ready = 0;
        while (f && fgets(line, sizeof line, f)) if (strstr(line, "ACCEPT")) ready = 1;
        if (f) fclose(f);
        if (ready) return pid;
        int st;
        if (waitpid(pid, &st, WNOHANG) == pid) break;
        usleep(50000);
    }
    fprintf(stderr, "FAIL: openssl s_server did not start (see %s)\n", S_OUT);
    exit(1);
}

static void test_anonymous_server_refused(const char *verify)
{
    /* free port for s_server: bind 0, read it, release it */
    int tls_port; int tmp = listen_loopback(&tls_port); close(tmp);
    pid_t sp = start_s_server(tls_port);

    int nz_port; int lfd = listen_loopback(&nz_port);
    pid_t ap = fork();
    if (ap == 0) fake_appliance(lfd, tls_port);
    close(lfd);

    char root[] = "build/anon_tls_root.pem";
    /* any PEM certificate works as the pin: the attacker has no key for it */
    FILE *pf = fopen(root, "w"); assert(pf);
    EVP_PKEY *k = EVP_RSA_gen(2048); X509 *x = X509_new();
    X509_set_version(x, 2); ASN1_INTEGER_set(X509_get_serialNumber(x), 1);
    X509_gmtime_adj(X509_getm_notBefore(x), 0); X509_gmtime_adj(X509_getm_notAfter(x), 3600);
    X509_set_pubkey(x, k);
    X509_NAME_add_entry_by_txt(X509_get_subject_name(x), "CN", MBSTRING_ASC,
                               (const unsigned char *)"pin40", -1, -1, 0);
    X509_set_issuer_name(x, X509_get_subject_name(x));
    X509_sign(x, k, EVP_sha256());
    PEM_write_X509(pf, x); fclose(pf); X509_free(x); EVP_PKEY_free(k);

    smartwire_opts o; memset(&o, 0, sizeof o);
    o.host = "127.0.0.1"; o.port = nz_port; o.database = "DB";
    o.user = USERNAME; o.password = "S3cretDummy";
    o.security_level = 2; o.ssl_verify = verify; o.ssl_root_cert = root;
    char err[512] = "";
    smartwire_conn *c = smartwire_connect_opts(&o, err, sizeof err);
    int connected = c != NULL;
    smartwire_close(c);
    int st;
    kill(ap, SIGTERM); waitpid(ap, &st, 0);
    kill(sp, SIGTERM); waitpid(sp, &st, 0);
    close(s_stdin_w);

    /* s_server echoes the application data it receives to stdout */
    FILE *f = fopen(S_OUT, "r"); assert(f);
    char all[65536]; size_t n = fread(all, 1, sizeof all - 1, f); all[n] = 0; fclose(f);
    int leaked = memmem(all, n, USERNAME, strlen(USERNAME)) != NULL;
    if (connected || leaked || !strstr(err, "TLS handshake failed")) {
        fprintf(stderr, "FAIL anonymous_server_refused(%s): connected=%d leaked=%d err=[%s]\n"
                        "s_server output:\n%s\n", verify, connected, leaked, err, all);
        exit(1);
    }
    printf("ok anonymous_server_refused(%s): %.120s...\n", verify, err);
}

/* Part 2: drive tls_require_peer_cert() on a real anonymous session */
static int pump(SSL *a, SSL *b)
{
    for (int i = 0; i < 100; i++) {
        int ra = SSL_do_handshake(a), rb = SSL_do_handshake(b);
        if (ra == 1 && rb == 1) return 0;
    }
    return -1;
}

static void test_guard_refuses_anonymous_session(void)
{
    SSL_CTX *sctx = SSL_CTX_new(TLS_server_method());
    SSL_CTX *cctx = SSL_CTX_new(TLS_client_method());
    SSL_CTX_set_security_level(sctx, 0); SSL_CTX_set_security_level(cctx, 0);
    SSL_CTX_set_max_proto_version(sctx, TLS1_2_VERSION);
    assert(SSL_CTX_set_cipher_list(sctx, "aNULL:@SECLEVEL=0") == 1);
    assert(SSL_CTX_set_cipher_list(cctx, "aNULL:@SECLEVEL=0") == 1);
    SSL_CTX_set_verify(cctx, SSL_VERIFY_PEER, NULL);   /* what ssl_verify=ca sets */
    SSL *s = SSL_new(sctx), *cl = SSL_new(cctx);
    BIO *b1, *b2;
    assert(BIO_new_bio_pair(&b1, 0, &b2, 0) == 1);
    SSL_set_bio(cl, b1, b1); SSL_set_bio(s, b2, b2);
    SSL_set_connect_state(cl); SSL_set_accept_state(s);
    assert(pump(cl, s) == 0);                          /* the handshake DOES complete */
    assert(SSL_get_verify_result(cl) == X509_V_OK);    /* and OpenSSL says "OK" */

    smartwire_conn c; memset(&c, 0, sizeof c);
    c.ssl = cl;
    assert(tls_require_peer_cert(&c) == -1);
    assert(strstr(c.err, "presented no certificate") != NULL);
    printf("ok guard_refuses_anonymous_session: %s\n", c.err);
    SSL_free(cl); SSL_free(s); SSL_CTX_free(cctx); SSL_CTX_free(sctx);
}

int main(void)
{
    signal(SIGPIPE, SIG_IGN);
    test_guard_refuses_anonymous_session();
    test_anonymous_server_refused("ca");
    test_anonymous_server_refused("full");
    printf("ALL OK\n");
    return 0;
}
