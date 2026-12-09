/*
 * Regression test for #39: when the caller asks for a certificate check
 * (ssl_verify "ca"/"full", or ssl_root_cert), a cleartext 'N' answer to
 * SSL_NEGOTIATE must be fatal, the same as for security_level 3.
 *
 * A forked fake server on 127.0.0.1 plays the on-path attacker: it answers
 * 'N' to every handshake step, then asks for AUTH_REQ_PASSWORD (code 3) and
 * records every opcode and any password frame the client sends. Links the
 * real static library (TLS build), because the shipped artifact is what must
 * refuse. Before the fix, the ssl_verify cases sent the password in cleartext.
 */
#include "smartwire.h"

#include <arpa/inet.h>
#include <assert.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

static int read_full(int fd, void *buf, size_t n)
{
    while (n) {
        ssize_t r = read(fd, buf, n);
        if (r <= 0) return -1;
        buf = (char *)buf + r; n -= (size_t)r;
    }
    return 0;
}

/* Child: one connection. Writes "op=<n>\n" per handshake frame and
 * "PW=<text>\n" for the frame after the auth request, into logfd. */
static void fake_server(int lfd, int logfd)
{
    alarm(10);
    int fd = accept(lfd, NULL, NULL);
    if (fd < 0) _exit(2);
    for (;;) {
        unsigned char h[4];
        if (read_full(fd, h, 4)) break;
        uint32_t total = ((uint32_t)h[0] << 24) | (h[1] << 16) | (h[2] << 8) | h[3];
        if (total < 6 || total > 4096) break;
        unsigned char p[4096];
        if (read_full(fd, p, total - 4)) break;
        unsigned op = (p[0] << 8) | p[1];
        dprintf(logfd, "op=%u\n", op);
        if (op != 1000) {                      /* every step: 'N' */
            if (write(fd, "N", 1) != 1) break;
            continue;
        }
        /* CLIENT_DONE: request the cleartext password */
        unsigned char req[5] = { 'R', 0, 0, 0, 3 };
        if (write(fd, req, 5) != 5) break;
        if (read_full(fd, h, 4)) break;
        total = ((uint32_t)h[0] << 24) | (h[1] << 16) | (h[2] << 8) | h[3];
        if (total < 4 || total > 4096) break;
        if (read_full(fd, p, total - 4)) break;
        p[total - 4] = 0;
        dprintf(logfd, "PW=%s\n", (char *)p);
        break;
    }
    close(fd);
    _exit(0);
}

/* Run one connect against a fresh fake server. Returns the server log. */
static char *attempt(int level, const char *verify, const char *root, char *err, size_t errlen,
                     int *connected)
{
    int lfd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a; memset(&a, 0, sizeof a);
    a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    assert(bind(lfd, (struct sockaddr *)&a, sizeof a) == 0 && listen(lfd, 1) == 0);
    socklen_t al = sizeof a;
    assert(getsockname(lfd, (struct sockaddr *)&a, &al) == 0);
    int pp[2]; assert(pipe(pp) == 0);
    pid_t pid = fork();
    if (pid == 0) { close(pp[0]); fake_server(lfd, pp[1]); }
    close(lfd); close(pp[1]);

    smartwire_opts o; memset(&o, 0, sizeof o);
    o.host = "127.0.0.1"; o.port = ntohs(a.sin_port);
    o.database = "DB"; o.user = "u39"; o.password = "S3cretDummy";
    o.security_level = level; o.ssl_verify = verify; o.ssl_root_cert = root;
    smartwire_conn *c = smartwire_connect_opts(&o, err, errlen);
    *connected = c != NULL;
    smartwire_close(c);

    static char log[4096]; size_t n = 0; ssize_t r;
    while ((r = read(pp[0], log + n, sizeof log - 1 - n)) > 0) n += (size_t)r;
    log[n] = 0;
    close(pp[0]);
    int st; waitpid(pid, &st, 0);
    return log;
}

static void expect_refused(const char *name, int level, const char *verify,
                           const char *root, const char *why)
{
    char err[512] = ""; int ok;
    char *log = attempt(level, verify, root, err, sizeof err, &ok);
    if (ok || !strstr(err, "refused TLS ('N')") || !strstr(err, why)) {
        fprintf(stderr, "FAIL %s: connected=%d err=[%s]\n", name, ok, err); exit(1);
    }
    /* No handshake step after SSL_NEGOTIATE (opcode 11), and no password. */
    if (strstr(log, "op=3\n") || strstr(log, "PW=")) {
        fprintf(stderr, "FAIL %s: client continued in cleartext:\n%s", name, log); exit(1);
    }
    printf("ok %s: %s\n", name, err);
}

static void expect_password_sent(const char *name, int level, const char *verify)
{
    char err[512] = ""; int ok;
    char *log = attempt(level, verify, NULL, err, sizeof err, &ok);
    /* The harness itself must reach the password step, or the refusals above
     * prove nothing. */
    if (!strstr(log, "PW=S3cretDummy")) {
        fprintf(stderr, "FAIL %s: password step not reached (err=[%s]):\n%s", name, err, log);
        exit(1);
    }
    printf("ok %s: cleartext allowed without a TLS demand (as before)\n", name);
}

int main(void)
{
    signal(SIGPIPE, SIG_IGN);
    expect_password_sent("control_level0_no_verify", 0, NULL);
    expect_password_sent("control_level2_verify_none", 2, "none");
    expect_refused("verify_ca_level2", 2, "ca", NULL, "ssl_verify requires");
    expect_refused("verify_full_level0", 0, "full", NULL, "ssl_verify requires");
    expect_refused("root_cert_only_level2", 2, NULL, "/dev/null" /* #494: must be readable, else the missing-file error comes first */,
                   "ssl_root_cert requires");
    expect_refused("level3", 3, NULL, NULL, "security_level 3 requires");
    printf("ALL OK\n");
    return 0;
}
