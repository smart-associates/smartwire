/*
 * Fake NPS appliance with a real TLS server, for the offline TLS policy tests
 * (#134 forward secrecy, #179 TLS floor). Include it AFTER
 * "../src/smartwire.c" (unity build WITH TLS).
 *
 * fake_start() forks a child that listens on 127.0.0.1. The child answers the
 * cleartext NPS handshake, answers 'S' (or 'N' when cfg.tls is 0) to
 * SSL_NEGOTIATE, and then runs OpenSSL's server side with the protocol
 * versions, cipher list and certificate of the config. After the handshake it
 * answers each handshake step with 'N', sends AUTH_OK and ReadyForQuery, and
 * answers each query with a bare ReadyForQuery.
 *
 * The child counts every application byte it receives AFTER the TLS
 * handshake. fake_finish() returns that count and the handshake result, so a
 * test can prove that a refused session sent no authentication message.
 */
#ifndef FAKE_TLS_APPLIANCE_H
#define FAKE_TLS_APPLIANCE_H

#include <arpa/inet.h>
#include <assert.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/wait.h>

typedef struct {
    int tls;                 /* 1: answer 'S' and run TLS; 0: answer 'N' */
    int min_version;         /* server protocol bounds, e.g. TLS1_2_VERSION */
    int max_version;
    const char *ciphers;     /* TLS 1.2 and lower cipher list; NULL = default */
    int rsa_bits;            /* server key size */
    const EVP_MD *md;        /* certificate signature hash */
    const char *cert_pem;    /* if set, the server certificate is written here */
} fake_cfg;

/* (#179 review) If set: after 'S' the fake server sends these cleartext bytes
 * instead of a TLS handshake (a server that accepts TLS and then answers with
 * non-TLS bytes). A global, not a fake_cfg field, so the positional fake_cfg
 * initialisers of the tests stay complete. */
static const char *fake_raw_after_s;

/* (#307) If set: on a query that holds "c307_end" the fake server sends
 * "abc", then ends the session. 1: TLS close_notify, then TCP
 * close. 2: TCP close with no close_notify. */
static int fake_end_after_ready;

typedef struct {
    pid_t pid;
    int port;
    int report_fd;           /* read end: "hs=<0|1> bytes=<n>\n" */
    EVP_PKEY *key;
    X509 *cert;
} fake_srv;

/* eof: the client closed the socket (read gave 0), not an error or a hang.
 * level: the security level the client asked for in SSL_NEGOTIATE. */
typedef struct { int handshake_ok; long bytes; int eof; int level; } fake_report;

static fake_cfg fk_cfg;
static fake_srv *fk_srv;

static int fk_read_full(int fd, void *buf, size_t n)
{
    while (n) {
        ssize_t r = read(fd, buf, n);
        if (r <= 0) return -1;
        buf = (char *)buf + r; n -= (size_t)r;
    }
    return 0;
}

/* ---- child: I/O over the plain socket or the TLS session ---------------- */

static SSL *fk_ssl;
static int fk_fd;
static long fk_bytes;
static int fk_hs_ok;
static int fk_report_w;
static int fk_eof;
static int fk_level = -1;

static void fk_report_and_exit(int code)
{
    dprintf(fk_report_w, "hs=%d bytes=%ld eof=%d lvl=%d\n", fk_hs_ok, fk_bytes, fk_eof, fk_level);
    _exit(code);
}

static void fk_in(void *buf, size_t n)
{
    while (n) {
        errno = 0;
        int r = fk_ssl ? SSL_read(fk_ssl, buf, (int)n) : (int)read(fk_fd, buf, n);
        if (r <= 0) {                                /* the client closed */
            if (!fk_ssl) fk_eof = r == 0;
            else {
                int e = SSL_get_error(fk_ssl, r);
                /* a TCP close without close_notify is EOF as well:
                 * OpenSSL 3 calls it "unexpected eof while reading" */
                unsigned long q = ERR_peek_last_error();
                fk_eof = e == SSL_ERROR_ZERO_RETURN || (e == SSL_ERROR_SYSCALL && errno == 0) ||
                         (e == SSL_ERROR_SSL && ERR_GET_REASON(q) == SSL_R_UNEXPECTED_EOF_WHILE_READING);
            }
            fk_report_and_exit(0);
        }
        fk_bytes += r;
        buf = (char *)buf + r; n -= (size_t)r;
    }
}

static void fk_out(const void *buf, size_t n)
{
    int w = fk_ssl ? SSL_write(fk_ssl, buf, (int)n) : (int)write(fk_fd, buf, n);
    if (w != (int)n) fk_report_and_exit(3);
}

/* [type][4-byte marker][int32 body length = 0]: ReadyForQuery */
static void fk_ready(void)
{
    unsigned char z[9] = { 'Z', 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0 };
    fk_out(z, sizeof z);
}

static void fk_child(int lfd)
{
    alarm(15);
    int fd = accept(lfd, NULL, NULL);
    if (fd < 0) _exit(2);
    fk_fd = fd;
    /* cleartext prelude, until SSL_CONNECT (12), or SSL_NEGOTIATE without TLS */
    for (;;) {
        unsigned char h[4], p[512];
        if (fk_read_full(fd, h, 4)) _exit(0);
        uint32_t total = ((uint32_t)h[0] << 24) | (h[1] << 16) | (h[2] << 8) | h[3];
        if (total < 6 || total - 4 > sizeof p) _exit(3);
        if (fk_read_full(fd, p, total - 4)) _exit(3);
        unsigned op = (p[0] << 8) | p[1];
        if (op == 11) {                               /* SSL_NEGOTIATE */
            if (total >= 10)
                fk_level = (int)(((uint32_t)p[2] << 24) | (p[3] << 16) | (p[4] << 8) | p[5]);
            if (write(fd, fk_cfg.tls ? "S" : "N", 1) != 1) _exit(3);
            if (!fk_cfg.tls) break;
            continue;
        }
        if (op == 12) break;                          /* SSL_CONNECT: no reply */
        if (write(fd, "N", 1) != 1) _exit(3);
    }
    if (fk_cfg.tls && fake_raw_after_s) {
        if (write(fd, fake_raw_after_s, strlen(fake_raw_after_s)) < 0) _exit(3);
        /* count what the client sends after the bytes, until it closes */
        unsigned char b[256];
        ssize_t r;
        while ((r = read(fd, b, sizeof b)) > 0) fk_bytes += r;
        fk_eof = r == 0;
        fk_report_and_exit(0);
    }
    if (fk_cfg.tls) {
        SSL_CTX *ctx = SSL_CTX_new(TLS_server_method());
        /* The fake server must be able to offer what the CLIENT should
         * refuse, so its own policy is fully open. */
        SSL_CTX_set_security_level(ctx, 0);
        SSL_CTX_set_min_proto_version(ctx, fk_cfg.min_version);
        SSL_CTX_set_max_proto_version(ctx, fk_cfg.max_version);
        if (fk_cfg.ciphers &&
            SSL_CTX_set_cipher_list(ctx, fk_cfg.ciphers) != 1) _exit(5);
        if (SSL_CTX_use_certificate(ctx, fk_srv->cert) != 1 ||
            SSL_CTX_use_PrivateKey(ctx, fk_srv->key) != 1) _exit(5);
        fk_ssl = SSL_new(ctx);
        SSL_set_fd(fk_ssl, fd);
        if (SSL_accept(fk_ssl) != 1) {
            fk_ssl = NULL;                            /* count raw bytes after */
            fk_report_and_exit(0);
        }
        fk_hs_ok = 1;
    }
    /* handshake steps: 'N' to each, until CLIENT_DONE (1000) */
    for (;;) {
        unsigned char h[4], p[512];
        fk_in(h, 4);
        uint32_t total = ((uint32_t)h[0] << 24) | (h[1] << 16) | (h[2] << 8) | h[3];
        if (total < 6 || total - 4 > sizeof p) fk_report_and_exit(3);
        fk_in(p, total - 4);
        unsigned op = (p[0] << 8) | p[1];
        if (op == 1000) break;
        fk_out("N", 1);
    }
    unsigned char ok[5] = { 'R', 0, 0, 0, 0 };        /* AUTH_OK */
    fk_out(ok, sizeof ok);
    fk_ready();
    for (;;) {                                        /* queries: bare 'Z' */
        unsigned char h[5], ch;
        char q[64]; size_t ql = 0;
        fk_in(h, 5);
        do { fk_in(&ch, 1); if (ql < sizeof q - 1) q[ql++] = (char)ch; } while (ch);
        q[ql] = 0;
        if (fake_end_after_ready && strstr(q, "c307_end")) {
            fk_out("abc", 3);
            if (fake_end_after_ready == 1 && fk_ssl) SSL_shutdown(fk_ssl);
            close(fk_fd);
            _exit(0);
        }
        fk_ready();
    }
}

/* ---- parent -------------------------------------------------------------- */

static void fake_start(fake_srv *s, const fake_cfg *cfg)
{
    memset(s, 0, sizeof *s);
    fk_cfg = *cfg;
    fk_srv = s;
    s->key = EVP_RSA_gen((unsigned)(cfg->rsa_bits ? cfg->rsa_bits : 2048));
    assert(s->key);
    s->cert = X509_new();
    X509_set_version(s->cert, 2);
    ASN1_INTEGER_set(X509_get_serialNumber(s->cert), 1);
    X509_gmtime_adj(X509_getm_notBefore(s->cert), -60);
    X509_gmtime_adj(X509_getm_notAfter(s->cert), 3600);
    X509_set_pubkey(s->cert, s->key);
    X509_NAME_add_entry_by_txt(X509_get_subject_name(s->cert), "CN", MBSTRING_ASC,
                               (const unsigned char *)"fake-nps", -1, -1, 0);
    X509_set_issuer_name(s->cert, X509_get_subject_name(s->cert));
    assert(X509_sign(s->cert, s->key, cfg->md ? cfg->md : EVP_sha256()) > 0);
    if (cfg->cert_pem) {
        FILE *f = fopen(cfg->cert_pem, "w");
        assert(f);
        PEM_write_X509(f, s->cert);
        fclose(f);
    }

    int lfd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a; memset(&a, 0, sizeof a);
    a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    assert(bind(lfd, (struct sockaddr *)&a, sizeof a) == 0 && listen(lfd, 1) == 0);
    socklen_t al = sizeof a;
    assert(getsockname(lfd, (struct sockaddr *)&a, &al) == 0);
    s->port = ntohs(a.sin_port);

    int rp[2];
    assert(pipe(rp) == 0);
    s->pid = fork();
    assert(s->pid >= 0);
    if (s->pid == 0) {
        close(rp[0]);
        fk_report_w = rp[1];
        fk_child(lfd);
        _exit(0);
    }
    close(rp[1]);
    close(lfd);
    s->report_fd = rp[0];
}

/* Call after smartwire_close(): waits for the child and reads its report. */
static fake_report fake_finish(fake_srv *s)
{
    fake_report r = { -1, -1, -1, -1 };
    char buf[128] = "";
    ssize_t n = read(s->report_fd, buf, sizeof buf - 1);
    if (n > 0) {
        buf[n] = 0;
        sscanf(buf, "hs=%d bytes=%ld eof=%d lvl=%d", &r.handshake_ok, &r.bytes, &r.eof, &r.level);
    }
    close(s->report_fd);
    int st;
    kill(s->pid, SIGTERM);
    waitpid(s->pid, &st, 0);
    X509_free(s->cert);
    EVP_PKEY_free(s->key);
    return r;
}

/* ---- stderr capture -------------------------------------------------------- */

static int cap_saved = -1;
static const char *cap_path;

static inline void capture_stderr_begin(const char *path)
{
    fflush(stderr);
    cap_path = path;
    cap_saved = dup(2);
    int f = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    assert(f >= 0);
    dup2(f, 2);
    close(f);
}

/* Restores stderr; returns how often needle occurs in what was written. */
static inline int capture_stderr_end(const char *needle, char *out, size_t outlen)
{
    fflush(stderr);
    dup2(cap_saved, 2);
    close(cap_saved);
    FILE *f = fopen(cap_path, "r");
    assert(f);
    size_t n = fread(out, 1, outlen - 1, f);
    out[n] = 0;
    fclose(f);
    int count = 0;
    for (const char *p = out; (p = strstr(p, needle)); p += strlen(needle)) count++;
    return count;
}

#endif
