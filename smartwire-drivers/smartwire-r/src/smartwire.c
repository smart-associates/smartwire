/*
 * smartwire.c: the compiled part of the SmartWire R driver (Issue #988).
 *
 * Base R has no TLS socket and no GSS-API. This file gives the R code both:
 *
 *   1. A socket transport with an optional TLS session (OpenSSL). The R code
 *      uses it for every connection that can become TLS. The rules are those
 *      of the SmartWire C driver: TLS 1.2 floor, ssl_verify none / ca / full,
 *      a pinned root certificate, and the forward-secrecy report. The
 *      transport uses POSIX sockets, and Winsock 2 on Windows (the OpenSSL
 *      of Rtools, linked static).
 *   2. The GSS-API calls of a Kerberos login (krb5). The wire exchange stays
 *      in R; this file only makes and checks the tokens.
 *
 * The configure script sets SW_HAVE_TLS and SW_HAVE_GSS. Without one of them
 * the functions of that feature stop with an error, and sw_r_caps() tells
 * the R code so that it refuses the feature BEFORE any network I/O. A
 * missing feature must never give an unsecured connection in silence.
 *
 * No function here blocks longer than the timeout that R gives it. Only
 * sw_r_io_take() keeps data in a user-space buffer (the bytes after the last
 * whole message that it gives back); every read and wait serves that buffer
 * first, so the R code sees the same byte stream. The login never calls
 * sw_r_io_take(): after the plaintext 'S' answer of the server, the next
 * byte on the socket is the first TLS byte (sw_r_io_tls() checks that the
 * buffer is empty).
 *
 * Interrupts (Ctrl-C). R only notes a SIGINT; R code sees it later. The
 * driver reads an answer with interrupts held back (suspendInterrupts), and
 * a base R socket still delivers an interrupt inside its wait. This file
 * does the same in ONE place: sw_r_io_wait(), which the R code calls inside
 * allowInterrupts(). It holds no C state, so R_CheckUserInterrupt() may
 * leave it by a long jump. A read and a write never raise: a read gives back
 * the bytes that it has, and a write goes on to its end.
 */
#define R_NO_REMAP
#define STRICT_R_HEADERS
#if defined(_WIN32) && defined(SW_HAVE_TLS)
/* Windows: the transport uses Winsock 2. Its headers must come before any
 * header that includes windows.h. */
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <wincrypt.h>
#endif
#include <R.h>
#include <Rinternals.h>
#include <R_ext/Rdynload.h>

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef SW_HAVE_TLS
#include <errno.h>
#ifndef _WIN32
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <time.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#endif
#include <openssl/ssl.h>
#include <openssl/x509v3.h>
#include <openssl/err.h>
#include <openssl/pem.h>

#if OPENSSL_VERSION_NUMBER < 0x10101000L
#error "OpenSSL 1.1.1 or later is required (TLS1_3_VERSION, NID_kx_any)"
#endif
#if OPENSSL_VERSION_NUMBER < 0x30000000L
#define SSL_get1_peer_certificate SSL_get_peer_certificate
#endif

/* A write to a socket that the peer closed raises SIGPIPE. The driver must
 * give an error instead. Plain sockets send with MSG_NOSIGNAL. macOS has no
 * MSG_NOSIGNAL, so each socket gets SO_NOSIGPIPE there. Windows has no
 * SIGPIPE. */
#ifdef MSG_NOSIGNAL
#define SW_SEND_FLAGS MSG_NOSIGNAL
#else
#define SW_SEND_FLAGS 0
#endif

/* The socket layer of the two platforms. Windows sockets are SOCKET handles,
 * report errors through WSAGetLastError() and have no poll() that reports a
 * failed connect on every Windows version, so the wait uses select(). */
#ifdef _WIN32
typedef SOCKET sw_sock;
#define SW_BAD_SOCK INVALID_SOCKET
#define sw_sock_close(s) closesocket(s)
#define sw_sock_errno() WSAGetLastError()
#define SW_E_INPROGRESS WSAEWOULDBLOCK   /* a non-blocking connect() */
#else
typedef int sw_sock;
#define SW_BAD_SOCK (-1)
#define sw_sock_close(s) close(s)
#define sw_sock_errno() errno
#define SW_E_INPROGRESS EINPROGRESS
#endif
#define SW_WANT_READ 1
#define SW_WANT_WRITE 2
#define SW_WANT_CONNECT 3   /* writable, or (Windows) a failed connect() */

/* 1 when the socket error e means "try again later". */
static int sw_sock_retry(int e)
{
#ifdef _WIN32
    return e == WSAEWOULDBLOCK || e == WSAEINTR || e == WSAEINPROGRESS;
#else
    return e == EINTR || e == EAGAIN || e == EWOULDBLOCK;
#endif
}

/* The text of a socket error number. Windows: the system text comes as
 * UTF-16 and goes to R in the ANSI code page (CP_ACP), which is the native
 * encoding of R on Windows (UTF-8 in R 4.2 and later). The text always ends
 * with the number, so that a reader can look it up when the text is missing
 * or localised. */
static const char *sw_sock_strerror(int e, char *buf, size_t len)
{
#ifdef _WIN32
    WCHAR w[256];
    char mb[512];
    DWORD n = FormatMessageW(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS,
                             NULL, (DWORD)e, 0, w, (DWORD)(sizeof w / sizeof w[0]), NULL);
    while (n > 0 && (w[n - 1] == L'\r' || w[n - 1] == L'\n' || w[n - 1] == L'.'))
        w[--n] = 0;
    /* The system text gets the room that the number leaves: a long text is
     * cut, the number never is. The cut is made in UTF-16, one character at
     * a time (two for a surrogate pair), and the text is converted again.
     * So the cut never splits a multibyte character of the result, in UTF-8
     * or in a double-byte code page. */
    int room = len > 48 ? (int)(len - 48) : 0;
    if (room > (int)sizeof mb - 1) room = (int)sizeof mb - 1;
    int m = 0;
    while (n > 0) {
        m = WideCharToMultiByte(CP_ACP, 0, w, (int)n, NULL, 0, NULL, NULL);
        if (m > 0 && m <= room) break;
        n--;
        if (n > 0 && w[n - 1] >= 0xD800 && w[n - 1] <= 0xDBFF) n--;
        m = 0;
    }
    if (m > 0) m = WideCharToMultiByte(CP_ACP, 0, w, (int)n, mb, room, NULL, NULL);
    size_t k = m > 0 ? (size_t)m : 0;
    if (k > 0) memcpy(buf, mb, k);
    snprintf(buf + k, len - k, k > 0 ? " (Windows socket error %d)" : "Windows socket error %d", e);
    return buf;
#else
    snprintf(buf, len, "%s", strerror(e));
    return buf;
#endif
}

#ifdef _WIN32
/* WSAStartup() must succeed once before the first socket call. R_init_smartwire
 * sets this flag; sw_r_io_connect() refuses to work without it. */
static int sw_wsa_ok = 0;
/* 1 when OPENSSL_init_ssl() with OPENSSL_INIT_NO_LOAD_CONFIG succeeded. */
static int sw_ssl_init_ok = 0;

/* Windows: the trust store for ssl_verify without ssl_root_cert. The OpenSSL
 * of Rtools has a default certificate folder that Windows reads as a path on
 * the current drive (C:\usr\lib\mxe\...), and any local user can create
 * that folder. So this build never uses the OpenSSL default paths. It loads
 * the "ROOT" store of the current user. That store shows the roots of the
 * machine (which only an administrator can change) and the roots that this
 * user added (Windows asks the user to confirm each one). A root
 * certificate that is also in the "Disallowed" store is skipped. The filter
 * applies to these roots only: OpenSSL does not look up an intermediate or
 * a server certificate in "Disallowed". When "Disallowed" cannot be opened,
 * *no_filter is set to 1 and the caller warns: the roots then load without
 * the filter, and the user must see that. Windows downloads public roots
 * on demand, when its own TLS code first needs one; a root that Windows did
 * not download yet is not in the store, so ssl_verify "ca" or "full" then
 * fails closed with a verify error. The result is the count of certificates
 * added. */
static int sw_load_windows_roots(SSL_CTX *ctx, int *no_filter)
{
    *no_filter = 0;
    HCERTSTORE st = CertOpenSystemStoreW(0, L"ROOT");
    if (!st) return 0;
    HCERTSTORE bad = CertOpenSystemStoreW(0, L"Disallowed");
    if (!bad) {
        DWORD le = GetLastError();
        *no_filter = le ? (int)le : -1;   /* -1: Windows gave no error number */
    }
    X509_STORE *xs = SSL_CTX_get_cert_store(ctx);
    PCCERT_CONTEXT c = NULL;
    int n = 0;
    while ((c = CertEnumCertificatesInStore(st, c)) != NULL) {
        if (bad) {
            PCCERT_CONTEXT hit = CertFindCertificateInStore(
                bad, X509_ASN_ENCODING | PKCS_7_ASN_ENCODING, 0, CERT_FIND_EXISTING, c, NULL);
            if (hit) { CertFreeCertificateContext(hit); continue; }
        }
        const unsigned char *der = c->pbCertEncoded;
        X509 *x = d2i_X509(NULL, &der, (long)c->cbCertEncoded);
        if (x) {
            if (X509_STORE_add_cert(xs, x) == 1) n++;
            X509_free(x);
        }
    }
    ERR_clear_error();      /* a duplicate certificate is not an error */
    if (bad) CertCloseStore(bad, 0);
    CertCloseStore(st, 0);
    return n;
}
#endif

#define SW_ERR_MAX 1024

typedef struct {
    sw_sock fd;
    SSL_CTX *ctx;
    SSL *ssl;          /* not NULL when the session is TLS */
    int dead;          /* end of file or a read error was seen */
    char err[SW_ERR_MAX];   /* the text of a TLS read error, for the next read */
    /* The read buffer of sw_r_io_take(): bytes rbuf[rpos .. rlen) are
     * received and not yet given to R. NULL until the first take. */
    unsigned char *rbuf;
    int rpos, rlen;
} sw_io;

/* The size of the read buffer of sw_r_io_take(). A message that does not
 * fit (a row holds at most 64 KiB) goes through sw_r_io_read(). */
#define SW_RBUF_SIZE (256 * 1024)
#define SW_HAVE_BUFFERED(io) ((io)->rbuf && (io)->rlen > (io)->rpos)

static int64_t sw_now_ms(void)
{
#ifdef _WIN32
    return (int64_t)GetTickCount64();
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
#endif
}

/* Wait for the event on fd, at most ms. 1 = ready (also after a hangup:
 * the next read or write reports it), 0 = time is over, -2 = a signal came
 * (the caller goes back to R, which then handles an interrupt), -1 = the
 * wait itself failed: *err gets the error number, and the caller raises an
 * error with it. A failed wait is no answer: read as "ready", the caller
 * would spin until its deadline and then report a timeout. Windows has no
 * signals that cut a wait, so it never gives -2; the wait of sw_r_io_wait()
 * is cut into slices instead (SW_WAIT_SLICE_MS). A ready socket does not
 * promise progress (a partial TLS record), so each caller also checks its
 * deadline after a 1. */
static int sw_poll(sw_sock fd, int want, int64_t ms, int *err)
{
    if (ms < 0) ms = 0;
    if (ms > 2000000000) ms = 2000000000;
#ifdef _WIN32
    fd_set rd, wr, ex;
    FD_ZERO(&rd); FD_ZERO(&wr); FD_ZERO(&ex);
    if (want == SW_WANT_READ) FD_SET(fd, &rd); else FD_SET(fd, &wr);
    /* Windows reports a failed connect() in exceptfds. Only the connect wait
     * asks for it: on a connected socket exceptfds reports out-of-band data,
     * which is no answer to "can I read or write". */
    if (want == SW_WANT_CONNECT) FD_SET(fd, &ex);
    struct timeval tv;
    tv.tv_sec = (long)(ms / 1000);
    tv.tv_usec = (long)((ms % 1000) * 1000);
    int r = select(0, &rd, &wr, &ex, &tv);
    if (r > 0) return 1;
    if (r == 0) return 0;
    *err = WSAGetLastError();
    return -1;
#else
    struct pollfd p;
    p.fd = fd; p.events = want == SW_WANT_READ ? POLLIN : POLLOUT; p.revents = 0;  /* POLLOUT also for SW_WANT_CONNECT */
    int r = poll(&p, 1, (int)ms);
    if (r > 0) return 1;
    if (r == 0) return 0;
    if (errno == EINTR) return -2;
    *err = errno;
    return -1;
#endif
}

/* The longest single wait of sw_r_io_wait(). On Windows a Ctrl-C does not
 * cut a select(), so the wait checks for an interrupt between slices. */
#ifdef _WIN32
#define SW_WAIT_SLICE_MS 100
#else
#define SW_WAIT_SLICE_MS 2000000000
#endif

static void sw_io_release(sw_io *io)
{
    if (io->ssl) { SSL_free(io->ssl); io->ssl = NULL; }
    if (io->ctx) { SSL_CTX_free(io->ctx); io->ctx = NULL; }
    if (io->fd != SW_BAD_SOCK) { sw_sock_close(io->fd); io->fd = SW_BAD_SOCK; }
}

static sw_io *sw_io_get(SEXP p)
{
    sw_io *io = TYPEOF(p) == EXTPTRSXP ? (sw_io *)R_ExternalPtrAddr(p) : NULL;
    if (!io || io->fd == SW_BAD_SOCK) Rf_error("smartwire: connection is closed");
    return io;
}

static int sw_int_arg(SEXP x, const char *name)
{
    if ((TYPEOF(x) != INTSXP && TYPEOF(x) != REALSXP) || XLENGTH(x) != 1)
        Rf_error("smartwire internal: %s must be one number", name);
    double v = Rf_asReal(x);
    if (ISNAN(v) || v < 0 || v > 2147483647.0)
        Rf_error("smartwire internal: %s is out of range", name);
    return (int)v;
}

static const char *sw_str_arg(SEXP x, const char *name)
{
    if (TYPEOF(x) != STRSXP || XLENGTH(x) != 1 || STRING_ELT(x, 0) == NA_STRING)
        Rf_error("smartwire internal: %s must be one string", name);
    return CHAR(STRING_ELT(x, 0));
}

/* ---- the TLS socket BIO ----------------------------------------------------
 * OpenSSL writes from SSL_read (an alert), SSL_shutdown and SSL_connect too.
 * Its stock socket BIO uses write(), which raises SIGPIPE on a dead peer. So
 * the TLS session gets a BIO that sends with MSG_NOSIGNAL (the same BIO as in
 * the SmartWire C driver). It never closes the fd. */
#ifdef MSG_NOSIGNAL
static int sw_bio_fd(BIO *b) { return (int)(intptr_t)BIO_get_data(b); }

static int sw_bio_retry(int e)
{
    return e == EINTR || e == EAGAIN || e == EWOULDBLOCK || e == EINPROGRESS || e == EALREADY;
}

static int sw_bio_write(BIO *b, const char *d, int n)
{
    BIO_clear_retry_flags(b);
    ssize_t r = send(sw_bio_fd(b), d, (size_t)n, MSG_NOSIGNAL);
    if (r < 0 && sw_bio_retry(errno)) BIO_set_retry_write(b);
    return (int)r;
}

static int sw_bio_read(BIO *b, char *d, int n)
{
    if (!d) return 0;
    BIO_clear_retry_flags(b);
    ssize_t r = recv(sw_bio_fd(b), d, (size_t)n, 0);
    if (r < 0 && sw_bio_retry(errno)) BIO_set_retry_read(b);
    else if (r == 0) BIO_set_flags(b, BIO_FLAGS_IN_EOF);
    return (int)r;
}

static int sw_bio_puts(BIO *b, const char *s) { return sw_bio_write(b, s, (int)strlen(s)); }

static long sw_bio_ctrl(BIO *b, int cmd, long num, void *ptr)
{
    (void)num;
    switch (cmd) {
    case BIO_C_GET_FD:
        if (ptr) *(int *)ptr = sw_bio_fd(b);
        return sw_bio_fd(b);
    case BIO_CTRL_EOF:   return BIO_test_flags(b, BIO_FLAGS_IN_EOF) != 0;
    case BIO_CTRL_FLUSH: return 1;
    case BIO_CTRL_GET_CLOSE: return BIO_NOCLOSE;
    case BIO_CTRL_SET_CLOSE: return 1;
    default: return 0;
    }
}

static BIO_METHOD *sw_bio_method;

/* 1, or 0 when OpenSSL has no memory: the caller then fails the connect. */
static int sw_ssl_bind_fd(SSL *ssl, sw_sock fd)
{
    if (!sw_bio_method) {       /* R runs this code on one thread */
        BIO_METHOD *m = BIO_meth_new(BIO_get_new_index() | BIO_TYPE_SOURCE_SINK |
                                     BIO_TYPE_DESCRIPTOR, "smartwire socket");
        if (m && BIO_meth_set_write(m, sw_bio_write) && BIO_meth_set_read(m, sw_bio_read) &&
            BIO_meth_set_puts(m, sw_bio_puts) && BIO_meth_set_ctrl(m, sw_bio_ctrl))
            sw_bio_method = m;
        else if (m)
            BIO_meth_free(m);
    }
    if (!sw_bio_method) return 0;
    BIO *b = BIO_new(sw_bio_method);
    if (!b) return 0;
    BIO_set_data(b, (void *)(intptr_t)fd);
    BIO_set_init(b, 1);
    SSL_set_bio(ssl, b, b);
    return 1;
}
#else
/* No MSG_NOSIGNAL (macOS, Windows): the stock socket BIO of OpenSSL. macOS
 * has SO_NOSIGPIPE on the socket, and Windows has no SIGPIPE. On Windows
 * OpenSSL takes the SOCKET handle as an int: Winsock handles are kernel
 * handles, and Windows keeps their values below 2^32. */
static int sw_ssl_bind_fd(SSL *ssl, sw_sock fd) { return SSL_set_fd(ssl, (int)fd) == 1; }
#endif

/* ---- connect ---------------------------------------------------------------- */

/* sw_r_io_connect(host, port, timeout_ms): a TCP connection, non-blocking.
 * The result is an external pointer with NO finalizer, on purpose. NPS 7.2
 * restarts when a client closes its socket under a running statement, so
 * only the R code may close: its finalizer of the connection first cancels
 * and drains a busy connection, and then calls sw_r_io_close(). A finalizer
 * here could run before that one and close the socket too early.
 * The cost: when R code drops the pointer and never calls sw_r_io_close()
 * (only a defect in the R code can do that; sw_connect() closes on each
 * error path and registers the finalizer of the connection), the socket, the
 * SSL object and the SSL_CTX stay allocated until the R process ends. */
SEXP sw_r_io_connect(SEXP host_, SEXP port_, SEXP timeout_)
{
    const char *host = sw_str_arg(host_, "host");
    int port = sw_int_arg(port_, "port");
    int timeout = sw_int_arg(timeout_, "timeout");
    if (port < 1 || port > 65535)
        Rf_error("port must be an integer from 1 to 65535 (got %d); nothing was sent", port);
#ifdef _WIN32
    if (!sw_wsa_ok) Rf_error("connect %s:%d: Winsock (WSAStartup) is not available", host, port);
#endif

    struct addrinfo hints, *ai = NULL, *a;
    memset(&hints, 0, sizeof hints);
    hints.ai_socktype = SOCK_STREAM;
    char portstr[16], why[256];
    snprintf(portstr, sizeof portstr, "%d", port);
    int gerr = getaddrinfo(host, portstr, &hints, &ai);
    if (gerr) Rf_error("resolve %s: %s", host, gai_strerror(gerr));

    int64_t end = sw_now_ms() + timeout;
    snprintf(why, sizeof why, "no address");
    sw_sock fd = SW_BAD_SOCK;
    char ebuf[200];
    for (a = ai; a && fd == SW_BAD_SOCK; a = a->ai_next) {
        sw_sock s = socket(a->ai_family, SOCK_STREAM, 0);
        if (s == SW_BAD_SOCK) {
            snprintf(why, sizeof why, "%s", sw_sock_strerror(sw_sock_errno(), ebuf, sizeof ebuf));
            continue;
        }
#ifdef _WIN32
        u_long nb = 1;
        if (ioctlsocket(s, FIONBIO, &nb) != 0) {
#else
        int fl = fcntl(s, F_GETFL, 0);
        if (fl < 0 || fcntl(s, F_SETFL, fl | O_NONBLOCK) < 0) {
#endif
            snprintf(why, sizeof why, "non-blocking mode: %s",
                     sw_sock_strerror(sw_sock_errno(), ebuf, sizeof ebuf));
            sw_sock_close(s);
            continue;
        }
        int rc = connect(s, a->ai_addr, a->ai_addrlen);
        int cerr = rc < 0 ? sw_sock_errno() : 0;
        if (rc < 0 && cerr == SW_E_INPROGRESS) {
            int pr, werr = 0;
            do { pr = sw_poll(s, SW_WANT_CONNECT, end - sw_now_ms(), &werr); }
            while (pr == -2 && sw_now_ms() < end);
            if (pr == -1) {
                snprintf(why, sizeof why, "the wait for the connect failed: %s",
                         sw_sock_strerror(werr, ebuf, sizeof ebuf));
                sw_sock_close(s);
                continue;
            }
            if (pr != 1) {
                snprintf(why, sizeof why, "no answer within %d s", timeout / 1000);
                sw_sock_close(s);
                continue;
            }
            int soerr = 0;
            socklen_t sl = sizeof soerr;
            if (getsockopt(s, SOL_SOCKET, SO_ERROR, (char *)&soerr, &sl) < 0) soerr = sw_sock_errno();
            if (soerr) {
                snprintf(why, sizeof why, "%s", sw_sock_strerror(soerr, ebuf, sizeof ebuf));
                sw_sock_close(s);
                continue;
            }
        } else if (rc < 0) {
            snprintf(why, sizeof why, "%s", sw_sock_strerror(cerr, ebuf, sizeof ebuf));
            sw_sock_close(s);
            continue;
        }
        fd = s;
    }
    freeaddrinfo(ai);
    if (fd == SW_BAD_SOCK) Rf_error("connect %s:%d: %s", host, port, why);

    int one = 1;
#ifdef SO_NOSIGPIPE
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, (const char *)&one, sizeof one);
    sw_io *io = (sw_io *)calloc(1, sizeof *io);
    if (!io) { sw_sock_close(fd); Rf_error("out of memory"); }
    io->fd = fd;
    return R_MakeExternalPtr(io, R_NilValue, R_NilValue);
}

/* ---- TLS -------------------------------------------------------------------- */

#define TLS_VERIFY_NONE 0
#define TLS_VERIFY_CA   1
#define TLS_VERIFY_FULL 2

static const char *sw_verify_name(int mode)
{
    return mode == TLS_VERIFY_FULL ? "full" : mode == TLS_VERIFY_CA ? "ca" : "none";
}

/* 1 when the key exchange of the session is forward secret, else 0. TLS 1.3
 * has only (EC)DHE key exchanges. In TLS 1.2 a static RSA key exchange (NPS
 * 7.2 picks AES256-SHA256) keeps no ephemeral key: who gets the RSA key of
 * the server can decrypt a recorded session. */
static int sw_forward_secret(SSL *ssl)
{
    if (SSL_version(ssl) >= TLS1_3_VERSION) return 1;
    const SSL_CIPHER *ci = SSL_get_current_cipher(ssl);
    if (!ci) return 0;
    switch (SSL_CIPHER_get_kx_nid(ci)) {
    case NID_kx_ecdhe: case NID_kx_dhe:
    case NID_kx_ecdhe_psk: case NID_kx_dhe_psk:
    case NID_kx_any:
        return 1;
    default:
        return 0;
    }
}

static SEXP sw_tls_summary(SSL *ssl, int with_cert)
{
    SEXP out = PROTECT(Rf_allocVector(VECSXP, 5));
    SEXP nm = PROTECT(Rf_allocVector(STRSXP, 5));
    SET_STRING_ELT(nm, 0, Rf_mkChar("protocol"));
    SET_STRING_ELT(nm, 1, Rf_mkChar("cipher"));
    SET_STRING_ELT(nm, 2, Rf_mkChar("forward_secret"));
    SET_STRING_ELT(nm, 3, Rf_mkChar("peer_cert_pem"));
    SET_STRING_ELT(nm, 4, Rf_mkChar("min_protocol"));
    Rf_setAttrib(out, R_NamesSymbol, nm);
    SET_VECTOR_ELT(out, 0, Rf_mkString(SSL_get_version(ssl)));
    SET_VECTOR_ELT(out, 1, Rf_mkString(SSL_get_cipher_name(ssl)));
    SET_VECTOR_ELT(out, 2, Rf_ScalarLogical(sw_forward_secret(ssl)));
    SET_VECTOR_ELT(out, 3, R_NilValue);
    /* The lowest protocol version that this session accepted in its
     * handshake, read back from OpenSSL (not a constant of this file). */
    {
        long mv = SSL_get_min_proto_version(ssl);
        SET_VECTOR_ELT(out, 4, Rf_mkString(mv == TLS1_3_VERSION ? "TLSv1.3"
                                           : mv == TLS1_2_VERSION ? "TLSv1.2"
                                           : mv == TLS1_1_VERSION ? "TLSv1.1"
                                           : mv == TLS1_VERSION ? "TLSv1"
                                           : "none"));
    }
    if (with_cert) {
        X509 *cert = SSL_get1_peer_certificate(ssl);
        BIO *bio = cert ? BIO_new(BIO_s_mem()) : NULL;
        if (bio && PEM_write_bio_X509(bio, cert)) {
            char *data = NULL;
            long n = BIO_get_mem_data(bio, &data);
            if (n > 0) {
                SEXP s = PROTECT(Rf_allocVector(STRSXP, 1));
                SET_STRING_ELT(s, 0, Rf_mkCharLen(data, (int)n));
                SET_VECTOR_ELT(out, 3, s);
                UNPROTECT(1);
            }
        }
        if (bio) BIO_free(bio);
        if (cert) X509_free(cert);
    }
    UNPROTECT(2);
    return out;
}

/* sw_r_io_tls(ptr, host, port, verify, root_cert, timeout_ms): the TLS
 * handshake on the open socket. host is the name that the caller dialled: it
 * is the SNI name and, with verify "full", the name that the certificate
 * must carry. Stops with the reason when the handshake or the certificate
 * check fails; the R code then closes the socket. The result is the protocol,
 * the cipher and the forward-secrecy flag. */
SEXP sw_r_io_tls(SEXP ptr, SEXP host_, SEXP port_, SEXP verify_, SEXP root_, SEXP timeout_)
{
    sw_io *io = sw_io_get(ptr);
    const char *host = sw_str_arg(host_, "host");
    int port = sw_int_arg(port_, "port");
    int verify_mode = sw_int_arg(verify_, "verify");
    const char *root = Rf_isNull(root_) ? NULL : sw_str_arg(root_, "ssl_root_cert");
    int timeout = sw_int_arg(timeout_, "timeout");
    if (io->ssl) Rf_error("the session is TLS already");
    if (SW_HAVE_BUFFERED(io))
        Rf_error("smartwire internal: received bytes wait in the read buffer; no TLS session was started");
    if (verify_mode > TLS_VERIFY_FULL) Rf_error("smartwire internal: unknown verify mode");

#ifdef _WIN32
    if (!sw_ssl_init_ok) Rf_error("OpenSSL could not be initialised; no TLS session was started");
    int no_filter = 0;      /* set by sw_load_windows_roots() */
#endif
    ERR_clear_error();
    io->ctx = SSL_CTX_new(TLS_client_method());
    if (!io->ctx) Rf_error("SSL_CTX_new failed");
    /* (#179, owner decision) The floor is TLS 1.2 and OpenSSL security level
     * 1. Both lab appliances negotiate TLS 1.2 and refuse TLS 1.0 and 1.1.
     * Level 1 still accepts the stock NPS 7.x certificate (RSA 1024 with an
     * MD5 signature). It refuses RSA keys below 1024 bits and suites below
     * 80 bits. None of these choices changes VERIFICATION. */
    SSL_CTX_set_security_level(io->ctx, 1);
    if (SSL_CTX_set_min_proto_version(io->ctx, TLS1_2_VERSION) != 1)
        Rf_error("could not set the TLS 1.2 floor");
    /* "ALL" includes the anonymous (aNULL) suites. An anonymous suite sends
     * no certificate, so SSL_VERIFY_PEER has nothing to refuse. The list
     * excludes aNULL when the caller asks for verification; !eNULL keeps
     * encryption in every mode. */
    if (SSL_CTX_set_cipher_list(io->ctx, verify_mode == TLS_VERIFY_NONE
                                ? "ALL:!eNULL:@SECLEVEL=1"
                                : "ALL:!aNULL:!eNULL:@SECLEVEL=1") != 1)
        Rf_error("could not set the TLS cipher list");
    SSL_CTX_set_mode(io->ctx, SSL_MODE_ENABLE_PARTIAL_WRITE |
                              SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);
    if (verify_mode == TLS_VERIFY_NONE) {
        SSL_CTX_set_verify(io->ctx, SSL_VERIFY_NONE, NULL);
    } else {
        SSL_CTX_set_verify(io->ctx, SSL_VERIFY_PEER, NULL);
        if (root) {
            if (SSL_CTX_load_verify_locations(io->ctx, root, NULL) != 1)
                Rf_error("ssl_root_cert=\"%s\" could not be loaded as a PEM "
                         "certificate (check the path is readable and the file "
                         "holds a PEM-encoded X.509 certificate)", root);
            /* The pinned certificate is a trust anchor in its own right. An
             * appliance sends its leaf certificate alone, and the leaf is not
             * self-signed. PARTIAL_CHAIN stops the chain walk at any trusted
             * certificate, which is what a pin means. */
            X509_VERIFY_PARAM *cp = SSL_CTX_get0_param(io->ctx);
            X509_VERIFY_PARAM_set_flags(cp, X509_V_FLAG_PARTIAL_CHAIN);
#ifdef _WIN32
        } else if (sw_load_windows_roots(io->ctx, &no_filter) < 1) {
#else
        } else if (SSL_CTX_set_default_verify_paths(io->ctx) != 1) {
#endif
            Rf_error("ssl_verify=\"%s\" was requested with no ssl_root_cert and "
                     "the system trust store could not be loaded",
                     sw_verify_name(verify_mode));
        }
    }
#ifdef _WIN32
    /* Fail-open must be visible: the roots loaded, but a root that Windows
     * marks as untrusted was not filtered out. */
    /* Said once for each R process: the store stays closed for this user. */
    static int sw_warned_no_filter = 0;
    if (no_filter && !sw_warned_no_filter) {
        sw_warned_no_filter = 1;
        char code[48];
        if (no_filter > 0) snprintf(code, sizeof code, "Windows error %d", no_filter);
        else snprintf(code, sizeof code, "no Windows error number");
        Rf_warning("smartwire: the Windows \"Disallowed\" certificate store could not be "
                   "opened (%s): the trusted roots were loaded without that filter", code);
    }
#endif
    io->ssl = SSL_new(io->ctx);
    if (!io->ssl) Rf_error("SSL_new failed");
    SSL_set_tlsext_host_name(io->ssl, host);
    if (verify_mode == TLS_VERIFY_FULL) {
        /* Chain validation alone accepts a certificate of ANOTHER host, so
         * "full" adds the name check. An IP address must match an iPAddress
         * SAN, which is a different call from the DNS name check. */
        X509_VERIFY_PARAM *vp = SSL_get0_param(io->ssl);
        X509_VERIFY_PARAM_set_hostflags(vp, X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS);
        int is_ip = X509_VERIFY_PARAM_set1_ip_asc(vp, host) == 1;
        if (!is_ip && X509_VERIFY_PARAM_set1_host(vp, host, 0) != 1)
            Rf_error("could not set the expected certificate hostname \"%s\"", host);
    }
    if (!sw_ssl_bind_fd(io->ssl, io->fd))
        Rf_error("could not attach the TLS session to the socket");

    int64_t end = sw_now_ms() + timeout;
    int rc, timed_out = 0;
    for (;;) {
        ERR_clear_error();
        rc = SSL_connect(io->ssl);
        if (rc == 1) break;
        int e = SSL_get_error(io->ssl, rc);
        if (e != SSL_ERROR_WANT_READ && e != SSL_ERROR_WANT_WRITE) break;
        int werr = 0;
        int pr = sw_poll(io->fd, e == SSL_ERROR_WANT_READ ? SW_WANT_READ : SW_WANT_WRITE,
                         end - sw_now_ms(), &werr);
        if (pr == -1) {
            char wbuf[200];
            Rf_error("TLS handshake failed with %s: the wait for the socket failed: %s",
                     host, sw_sock_strerror(werr, wbuf, sizeof wbuf));
        }
        if (pr == 0 || sw_now_ms() >= end) { timed_out = 1; break; }
    }
    if (timed_out)
        Rf_error("TLS handshake failed with %s: no answer within %d s", host, timeout / 1000);
    if (rc != 1) {
        long vr = SSL_get_verify_result(io->ssl);
        /* Only a REAL verify error is a certificate problem. A handshake
         * that failed for another reason leaves vr at X509_V_OK. */
        if (verify_mode != TLS_VERIFY_NONE && vr != X509_V_OK)
            Rf_error("TLS certificate verification failed for %s "
                     "(ssl_verify=\"%s\"): %s. Appliances ship SELF-SIGNED "
                     "certificates that no system trust store contains: pass "
                     "ssl_root_cert with the path of the appliance certificate "
                     "(copy it from <data-dir>/security/server-cert.pem). A stock "
                     "appliance certificate has CN=dashDB and no subjectAltName, "
                     "so ssl_verify=\"full\" cannot pass against one: use \"ca\" "
                     "with the certificate pinned, which still stops an active "
                     "man-in-the-middle.",
                     host, sw_verify_name(verify_mode),
                     X509_verify_cert_error_string(vr));
        unsigned long ec = ERR_peek_last_error();
        char ebuf[256] = "";
        if (ec) ERR_error_string_n(ec, ebuf, sizeof ebuf);
        int reason = ec ? ERR_GET_REASON(ec) : 0;
        /* "wrong version number" means that the server sent non-TLS bytes
         * after 'S' (an error frame, a proxy, the wrong port), not an old
         * TLS version. This check comes first. */
        int not_tls = reason == SSL_R_WRONG_VERSION_NUMBER
            || reason == SSL_R_WRONG_SSL_VERSION
            || reason == SSL_R_PACKET_LENGTH_TOO_LONG
            || reason == SSL_R_HTTP_REQUEST
#ifdef SSL_R_RECORD_LAYER_FAILURE
            || reason == SSL_R_RECORD_LAYER_FAILURE
#endif
            || strstr(ebuf, "wrong version number")
            || strstr(ebuf, "record layer failure")
            || strstr(ebuf, "packet length too long")
            || strstr(ebuf, "http request");
        int proto_err = !not_tls && (reason == SSL_R_UNSUPPORTED_PROTOCOL
            || reason == SSL_R_TLSV1_ALERT_PROTOCOL_VERSION
            || reason == SSL_R_NO_PROTOCOLS_AVAILABLE
            || reason == SSL_R_VERSION_TOO_LOW
            || strstr(ebuf, "unsupported protocol")
            || strstr(ebuf, "protocol version")
            || strstr(ebuf, "no protocols available")
            || strstr(ebuf, "version too low"));
        if (not_tls)
            Rf_error("TLS handshake failed: the server answered with non-TLS "
                     "bytes after accepting TLS; check the host and port "
                     "(%s:%d). OpenSSL: %s", host, port, ebuf);
        if (proto_err)
            Rf_error("TLS handshake failed: the server offers no TLS 1.2 "
                     "(NPS 7.x: set enable_tls_v12 = true in postgresql.conf "
                     "and restart; see TLS-CERTIFICATES.md). OpenSSL: %s", ebuf);
        Rf_error("TLS handshake failed with %s. OpenSSL: %s",
                 host, ec ? ebuf : "(no detail)");
    }
    /* Defence in depth behind the cipher list: with verification on, a
     * handshake that succeeded must also have given a peer certificate that
     * verified. */
    if (verify_mode != TLS_VERIFY_NONE) {
        X509 *pc = SSL_get1_peer_certificate(io->ssl);
        long vr = SSL_get_verify_result(io->ssl);
        if (pc) X509_free(pc);
        if (!pc)
            Rf_error("TLS peer presented no certificate (cipher %s), but "
                     "ssl_verify requires a verified server certificate; "
                     "refusing the connection", SSL_get_cipher_name(io->ssl));
        if (vr != X509_V_OK)
            Rf_error("TLS peer certificate did not verify: %s",
                     X509_verify_cert_error_string(vr));
    }
    return sw_tls_summary(io->ssl, 0);
}

/* sw_r_io_info(ptr): NULL for a plaintext session; else the protocol, the
 * cipher, the forward-secrecy flag and the peer certificate as PEM. */
SEXP sw_r_io_info(SEXP ptr)
{
    sw_io *io = sw_io_get(ptr);
    return io->ssl ? sw_tls_summary(io->ssl, 1) : R_NilValue;
}

/* ---- read, wait, write, close ---------------------------------------------- */

/* Note the end of the stream, or keep the text of a TLS error for the read. */
static void sw_tls_read_failed(sw_io *io, int rc)
{
    int e = SSL_get_error(io->ssl, rc);
    io->dead = 1;
    if (e == SSL_ERROR_ZERO_RETURN) return;          /* close_notify */
    unsigned long ec = ERR_peek_last_error();
    if (e == SSL_ERROR_SYSCALL) return;              /* the socket ended or failed */
#ifdef SSL_R_UNEXPECTED_EOF_WHILE_READING
    if (ec && ERR_GET_REASON(ec) == SSL_R_UNEXPECTED_EOF_WHILE_READING) return;
#endif
    char ebuf[256] = "(no detail)";
    if (ec) ERR_error_string_n(ec, ebuf, sizeof ebuf);
    snprintf(io->err, sizeof io->err, "TLS read failed: %s", ebuf);
}

/* sw_r_io_wait(ptr, timeout_ms): TRUE when a read does not block: data is
 * there, or the stream ended or failed (the read then reports it). FALSE
 * when the time is over or a signal came. On TLS a readable socket is not
 * enough (a partial record gives no data), so this peeks one byte. */
SEXP sw_r_io_wait(SEXP ptr, SEXP timeout_)
{
    sw_io *io = sw_io_get(ptr);
    int timeout = sw_int_arg(timeout_, "timeout");
    if (io->dead || SW_HAVE_BUFFERED(io)) return Rf_ScalarLogical(1);
    int64_t end = sw_now_ms() + timeout;
    /* An interrupt that came before this call: raise it now, as the wait of
     * a base R socket does. When the caller holds interrupts back, this
     * call does nothing. */
    R_CheckUserInterrupt();
    int last = 0;                       /* the deadline passed on a ready socket */
    int64_t next_check = sw_now_ms() + SW_WAIT_SLICE_MS;
    for (;;) {
        int want = SW_WANT_READ;
        if (io->ssl) {
            char c;
            ERR_clear_error();
            int rc = SSL_peek(io->ssl, &c, 1);
            if (rc > 0) return Rf_ScalarLogical(1);
            int e = SSL_get_error(io->ssl, rc);
            if (e == SSL_ERROR_WANT_WRITE) want = SW_WANT_WRITE;
            else if (e != SSL_ERROR_WANT_READ) {
                sw_tls_read_failed(io, rc);
                return Rf_ScalarLogical(1);
            }
        }
        if (last) return Rf_ScalarLogical(0);
        int64_t left = end - sw_now_ms();
        if (left < 0) left = 0;
        int werr = 0;
        int pr = sw_poll(io->fd, want, left > SW_WAIT_SLICE_MS ? SW_WAIT_SLICE_MS : left, &werr);
        if (pr == -1) {
            char wbuf[200];
            Rf_error("the wait for the socket failed: %s",
                     sw_sock_strerror(werr, wbuf, sizeof wbuf));
        }
        if (pr == 1 && !io->ssl) return Rf_ScalarLogical(1);
        /* (Windows) The end of a slice with time left is a point to check
         * for a Ctrl-C, as a signal is on the other platforms. */
        if (pr == -2 || (pr == 0 && sw_now_ms() < end)) {
            /* A signal cut the wait. A SIGINT leaves here as an R interrupt
             * (no C state is held). Any other signal (a profiler tick, a
             * child that ended) is no answer to "is there data": go on with
             * the time that is left. To read it as "no data" made the driver
             * send a cancel request that it did not need. */
            R_CheckUserInterrupt();
            if (sw_now_ms() < end) continue;
        }
        /* pr == 1 on a TLS session: the socket is ready, but it can give no
         * whole record (a partial record).
         * Then the loop must not spin past the deadline: after it, one more
         * peek decides. While time is left, a Ctrl-C is still checked once
         * in each slice (Windows). */
        if (sw_now_ms() >= end) {
            if (pr != 1) return Rf_ScalarLogical(0);
            last = 1;
        } else if (pr == 1 && sw_now_ms() >= next_check) {
            R_CheckUserInterrupt();
            next_check = sw_now_ms() + SW_WAIT_SLICE_MS;
        }
    }
}

/* sw_r_io_read(ptr, n, timeout_ms): reads until n bytes are there, the
 * stream ends, the time is over, or a signal comes before the first byte.
 * It never raises an interrupt. The result is the bytes
 * read (0 to n). The attribute "eof" is TRUE when the stream ended. A TLS
 * error (a bad record, for example) stops with its text. */
SEXP sw_r_io_read(SEXP ptr, SEXP n_, SEXP timeout_)
{
    sw_io *io = sw_io_get(ptr);
    int n = sw_int_arg(n_, "n");
    int timeout = sw_int_arg(timeout_, "timeout");
    SEXP buf = PROTECT(Rf_allocVector(RAWSXP, n));
    unsigned char *p = RAW(buf);
    int got = 0, eof = io->dead;
    /* The bytes that sw_r_io_take() received and did not give back come
     * first: they are the next bytes of the stream. */
    if (SW_HAVE_BUFFERED(io)) {
        int k = io->rlen - io->rpos;
        if (k > n) k = n;
        memcpy(p, io->rbuf + io->rpos, (size_t)k);
        io->rpos += k;
        got = k;
    }
    int64_t end = sw_now_ms() + timeout;
    while (got < n && !eof) {
        int want = SW_WANT_READ;
        if (io->ssl) {
            ERR_clear_error();
            int rc = SSL_read(io->ssl, p + got, n - got);
            if (rc > 0) { got += rc; continue; }
            int e = SSL_get_error(io->ssl, rc);
            if (e == SSL_ERROR_WANT_WRITE) want = SW_WANT_WRITE;
            else if (e != SSL_ERROR_WANT_READ) { sw_tls_read_failed(io, rc); eof = 1; break; }
        } else {
            int rc = (int)recv(io->fd, (char *)(p + got), n - got, 0);
            if (rc > 0) { got += rc; continue; }
            if (rc == 0) { io->dead = 1; eof = 1; break; }
            if (!sw_sock_retry(sw_sock_errno())) {
                io->dead = 1; eof = 1; break;
            }
        }
        int64_t left = end - sw_now_ms();
        if (left <= 0) break;
        /* A signal: with no byte read, go back to R (its next wait raises a
         * pending interrupt). With bytes in hand, go on: they must not be
         * lost in the middle of a message. */
        int werr = 0;
        int pr = sw_poll(io->fd, want, left, &werr);
        if (pr == -1) {
            /* A failed wait ends the stream with an error: never 0 bytes
             * that read as "no data yet". The error is raised now (no byte
             * read) or at the next read (bytes in hand). */
            char wbuf[200];
            snprintf(io->err, sizeof io->err, "read failed: the wait for the socket failed: %s",
                     sw_sock_strerror(werr, wbuf, sizeof wbuf));
            io->dead = 1; eof = 1; break;
        }
        if (pr == -2 && got == 0) break;
    }
    if (eof && got == 0 && io->err[0]) {
        /* Raise the TLS error once; later reads give end of file. */
        char msg[SW_ERR_MAX];
        snprintf(msg, sizeof msg, "%s", io->err);
        io->err[0] = 0;
        UNPROTECT(1);
        Rf_error("%s", msg);
    }
    SEXP out = buf;
    if (got < n) {
        out = PROTECT(Rf_allocVector(RAWSXP, got));
        if (got) memcpy(RAW(out), p, (size_t)got);
        if (eof) Rf_setAttrib(out, Rf_install("eof"), Rf_ScalarLogical(1));
        UNPROTECT(1);
    }
    UNPROTECT(1);
    return out;
}

/* sw_r_io_write(ptr, bytes, timeout_ms): writes every byte, or stops with an
 * error. A signal does not cut a write: half a message on the wire would
 * break the stream. The timeout is the longest time with NO progress: each
 * partial write starts it again, so a large block on a slow link does not
 * fail while data moves. */
SEXP sw_r_io_write(SEXP ptr, SEXP bytes, SEXP timeout_)
{
    sw_io *io = sw_io_get(ptr);
    int timeout = sw_int_arg(timeout_, "timeout");
    if (TYPEOF(bytes) != RAWSXP) Rf_error("smartwire internal: write needs a raw vector");
    const unsigned char *p = RAW(bytes);
    R_xlen_t n = XLENGTH(bytes), done = 0;
    int64_t end = sw_now_ms() + timeout;
    while (done < n) {
        int want = SW_WANT_WRITE;
        int chunk = (int)((n - done) > 1048576 ? 1048576 : (n - done));
        if (io->ssl) {
            ERR_clear_error();
            int rc = SSL_write(io->ssl, p + done, chunk);
            if (rc > 0) { done += rc; end = sw_now_ms() + timeout; continue; }
            int e = SSL_get_error(io->ssl, rc);
            if (e == SSL_ERROR_WANT_READ) want = SW_WANT_READ;
            else if (e != SSL_ERROR_WANT_WRITE) {
                unsigned long ec = ERR_peek_last_error();
                char ebuf[256] = "the connection ended";
                if (ec) ERR_error_string_n(ec, ebuf, sizeof ebuf);
                Rf_error("TLS write failed: %s", ebuf);
            }
        } else {
            int rc = (int)send(io->fd, (const char *)(p + done), chunk, SW_SEND_FLAGS);
            if (rc > 0) { done += rc; end = sw_now_ms() + timeout; continue; }
            int se = sw_sock_errno();
            if (rc < 0 && !sw_sock_retry(se)) {
                char ebuf[200];
                Rf_error("write failed: %s", sw_sock_strerror(se, ebuf, sizeof ebuf));
            }
        }
        int64_t left = end - sw_now_ms();
        if (left <= 0)
            Rf_error("write failed: the server took no data for %d s", timeout / 1000);
        int werr = 0;
        if (sw_poll(io->fd, want, left > 1000 ? 1000 : left, &werr) == -1) {
            char wbuf[200];
            Rf_error("write failed: the wait for the socket failed: %s",
                     sw_sock_strerror(werr, wbuf, sizeof wbuf));
        }
    }
    return R_NilValue;
}

/* Read what the socket has NOW into the read buffer, with no wait: a
 * plaintext session polls with timeout 0 before each recv() (so a recv()
 * never waits and never runs into a receive timeout, which can lose data on
 * Windows); a TLS session reads on its non-blocking socket, as
 * sw_r_io_read() does. End of file and errors are noted as sw_r_io_read()
 * notes them; the reads report them after the buffered bytes. */
static void sw_fill(sw_io *io)
{
    if (!io->rbuf) {
        io->rbuf = (unsigned char *)malloc(SW_RBUF_SIZE);
        if (!io->rbuf) return;
        io->rpos = io->rlen = 0;
    }
    if (io->rpos == io->rlen) io->rpos = io->rlen = 0;
    else if (io->rpos > 0) {
        memmove(io->rbuf, io->rbuf + io->rpos, (size_t)(io->rlen - io->rpos));
        io->rlen -= io->rpos;
        io->rpos = 0;
    }
    while (!io->dead && io->rlen < SW_RBUF_SIZE) {
        int room = SW_RBUF_SIZE - io->rlen;
        if (io->ssl) {
            ERR_clear_error();
            int rc = SSL_read(io->ssl, io->rbuf + io->rlen, room);
            if (rc > 0) { io->rlen += rc; continue; }
            int e = SSL_get_error(io->ssl, rc);
            if (e != SSL_ERROR_WANT_READ && e != SSL_ERROR_WANT_WRITE) sw_tls_read_failed(io, rc);
            return;
        }
        int werr = 0;
        int pr = sw_poll(io->fd, SW_WANT_READ, 0, &werr);
        if (pr == -1) {
            /* A failed wait ends the stream with an error, as in
             * sw_r_io_read(): the next read raises it after the buffer. */
            char wbuf[200];
            snprintf(io->err, sizeof io->err, "read failed: the wait for the socket failed: %s",
                     sw_sock_strerror(werr, wbuf, sizeof wbuf));
            io->dead = 1;
            return;
        }
        if (pr != 1) return;                 /* no byte now (or a signal): no wait here */
        int rc = (int)recv(io->fd, (char *)(io->rbuf + io->rlen), room, 0);
        if (rc > 0) { io->rlen += rc; continue; }
        if (rc == 0 || !sw_sock_retry(sw_sock_errno())) io->dead = 1;
        return;
    }
}

/* The big-endian int32 at p. */
static int64_t sw_be32(const unsigned char *p)
{
    int64_t v = ((int64_t)p[0] << 24) | ((int64_t)p[1] << 16) | ((int64_t)p[2] << 8) | p[3];
    return v >= 2147483648LL ? v - 4294967296LL : v;
}

/* sw_r_io_take(ptr, max_msgs, max_bytes): the run of WHOLE dbos row
 * messages ('Y' [4-byte marker] [int32 length] [body]) that the socket has
 * received now, at most max_msgs of them and about max_bytes. It never
 * waits and never raises an interrupt. NULL when the next message is not a
 * whole 'Y' message in the buffer: the R code then reads it with
 * .sw_msg(), which also raises every protocol error. Else list(bodies, bytes):
 * the bodies as raw vectors and the bytes that they took on the wire. The R
 * code stays at a message boundary: a message is taken whole or not at all,
 * and the bytes after it stay in the buffer for the next read. */
SEXP sw_r_io_take(SEXP ptr, SEXP max_msgs_, SEXP max_bytes_)
{
    sw_io *io = sw_io_get(ptr);
    int max_msgs = sw_int_arg(max_msgs_, "max_msgs");
    int max_bytes = sw_int_arg(max_bytes_, "max_bytes");
    if (max_msgs < 1) return R_NilValue;
    /* Pass 1: find the whole messages. Only the first message may need a
     * fill: a fill moves the buffered bytes to the front. */
    int n = 0, at = io->rpos, bytes = 0, filled = 0;
    while (n < max_msgs && bytes < max_bytes) {
        int have = io->rlen - at;
        if (have >= 9) {
            int64_t len = sw_be32(io->rbuf + at + 5);
            /* Another type, or a length that the buffer cannot hold: the
             * R code reads that message (and raises a bad length). */
            if (io->rbuf[at] != 'Y' || len < 0 || len > SW_RBUF_SIZE - 9) break;
            if (have >= 9 + len) {
                at += 9 + (int)len;
                bytes += 9 + (int)len;
                n++;
                continue;
            }
        }
        if (n > 0 || filled) break;     /* not whole yet: no wait here */
        filled = 1;
        sw_fill(io);
        at = io->rpos;
    }
    if (n == 0) return R_NilValue;
    /* Pass 2: copy the bodies. An allocation error here leaves the buffer
     * as it was: nothing is taken until the copy is complete. */
    SEXP bodies = PROTECT(Rf_allocVector(VECSXP, n));
    at = io->rpos;
    for (int i = 0; i < n; i++) {
        int len = (int)sw_be32(io->rbuf + at + 5);
        SEXP b = Rf_allocVector(RAWSXP, len);
        SET_VECTOR_ELT(bodies, i, b);
        if (len) memcpy(RAW(b), io->rbuf + at + 9, (size_t)len);
        at += 9 + len;
    }
    SEXP res = PROTECT(Rf_allocVector(VECSXP, 2));
    SET_VECTOR_ELT(res, 0, bodies);
    SET_VECTOR_ELT(res, 1, Rf_ScalarReal((double)bytes));
    SEXP nm = PROTECT(Rf_allocVector(STRSXP, 2));
    SET_STRING_ELT(nm, 0, Rf_mkChar("bodies"));
    SET_STRING_ELT(nm, 1, Rf_mkChar("bytes"));
    Rf_setAttrib(res, R_NamesSymbol, nm);
    io->rpos = at;    /* taken: no R call can fail after this point */
    UNPROTECT(3);
    return res;
}

/* sw_r_io_close(ptr): closes the socket once. A TLS session sends its
 * close_notify first, without a wait for the answer. */
SEXP sw_r_io_close(SEXP ptr)
{
    sw_io *io = TYPEOF(ptr) == EXTPTRSXP ? (sw_io *)R_ExternalPtrAddr(ptr) : NULL;
    if (!io) return R_NilValue;
    if (io->ssl && !io->dead && io->fd != SW_BAD_SOCK) { ERR_clear_error(); (void)SSL_shutdown(io->ssl); }
    sw_io_release(io);
    free(io->rbuf);
    free(io);
    R_ClearExternalPtr(ptr);
    return R_NilValue;
}

#else  /* !SW_HAVE_TLS */

static SEXP sw_no_tls(void)
{
    Rf_error("this build of the smartwire package has no TLS support");
    return R_NilValue;
}
SEXP sw_r_io_connect(SEXP a, SEXP b, SEXP c) { (void)a; (void)b; (void)c; return sw_no_tls(); }
SEXP sw_r_io_tls(SEXP a, SEXP b, SEXP c, SEXP d, SEXP e, SEXP f)
{ (void)a; (void)b; (void)c; (void)d; (void)e; (void)f; return sw_no_tls(); }
SEXP sw_r_io_info(SEXP a) { (void)a; return sw_no_tls(); }
SEXP sw_r_io_wait(SEXP a, SEXP b) { (void)a; (void)b; return sw_no_tls(); }
SEXP sw_r_io_read(SEXP a, SEXP b, SEXP c) { (void)a; (void)b; (void)c; return sw_no_tls(); }
SEXP sw_r_io_take(SEXP a, SEXP b, SEXP c) { (void)a; (void)b; (void)c; return sw_no_tls(); }
SEXP sw_r_io_write(SEXP a, SEXP b, SEXP c) { (void)a; (void)b; (void)c; return sw_no_tls(); }
SEXP sw_r_io_close(SEXP a) { (void)a; return R_NilValue; }

#endif /* SW_HAVE_TLS */

/* ---- Kerberos (GSS-API) ------------------------------------------------------ */

#ifdef SW_HAVE_GSS
#if defined(SW_GSS_FRAMEWORK)
#include <GSS/GSS.h>
#else
#include <gssapi/gssapi.h>
#endif

/* The Kerberos 5 mechanism, 1.2.840.113554.1.2.2. */
static gss_OID_desc sw_oid_krb5 =
    { 9, (void *)"\x2a\x86\x48\x86\xf7\x12\x01\x02\x02" };
/* The host-based service name type, 1.2.840.113554.1.2.1.4. */
static gss_OID_desc sw_oid_hostsvc =
    { 10, (void *)"\x2a\x86\x48\x86\xf7\x12\x01\x02\x01\x04" };

typedef struct { gss_ctx_id_t ctx; gss_name_t target; } sw_gss;

static void sw_gss_release(sw_gss *g)
{
    OM_uint32 ignore;
    if (g->ctx != GSS_C_NO_CONTEXT) gss_delete_sec_context(&ignore, &g->ctx, GSS_C_NO_BUFFER);
    if (g->target != GSS_C_NO_NAME) gss_release_name(&ignore, &g->target);
    g->ctx = GSS_C_NO_CONTEXT;
    g->target = GSS_C_NO_NAME;
}

static void sw_gss_finalize(SEXP p)
{
    sw_gss *g = (sw_gss *)R_ExternalPtrAddr(p);
    if (!g) return;
    sw_gss_release(g);
    free(g);
    R_ClearExternalPtr(p);
}

static void sw_gss_status_text(OM_uint32 code, int type, char *out, size_t outlen)
{
    OM_uint32 ctxid = 0, minor = 0;
    size_t used = 0;
    out[0] = 0;
    do {
        gss_buffer_desc msg = GSS_C_EMPTY_BUFFER;
        if (GSS_ERROR(gss_display_status(&minor, code, type, GSS_C_NO_OID, &ctxid, &msg)))
            return;
        if (msg.value && used + msg.length + 2 < outlen) {
            if (used) { out[used++] = ';'; out[used++] = ' '; }
            memcpy(out + used, msg.value, msg.length);
            used += msg.length;
            out[used] = 0;
        }
        gss_release_buffer(&minor, &msg);
    } while (ctxid);
}

/* Turn a GSS-API failure into the text that an operator needs. The most
 * frequent cause is a missing or expired ticket, and the GSS-API text for it
 * does not say what to do. Every other cause is reported with both status
 * chains, so nothing is lost. Never returns. */
static void sw_gss_fail(const char *what, OM_uint32 maj, OM_uint32 min)
{
    char gtext[256], mtext[256];
    sw_gss_status_text(maj, GSS_C_GSS_CODE, gtext, sizeof gtext);
    sw_gss_status_text(min, GSS_C_MECH_CODE, mtext, sizeof mtext);
    if (strstr(mtext, "credentials cache") || strstr(mtext, "No credentials") ||
        strstr(gtext, "No credentials") || strstr(mtext, "not found in cache") ||
        strstr(mtext, "No Kerberos credentials") || strstr(mtext, "No such file"))
        Rf_error("no Kerberos ticket: run kinit and retry (%s: %s)", what, mtext);
    if (strstr(mtext, "expired") || strstr(gtext, "expired"))
        Rf_error("Kerberos ticket expired: run kinit and retry (%s: %s)", what, mtext);
    if (strstr(mtext, "Server not found"))
        Rf_error("Kerberos: SPN netezza/<host> is not in the KDC. The host "
                 "must be the appliance FQDN exactly as it appears in the "
                 "keytab of the appliance (%s: %s)", what, mtext);
    if (strstr(mtext, "Clock skew"))
        Rf_error("Kerberos: clock skew between this host and the KDC is too "
                 "great (%s: %s)", what, mtext);
    Rf_error("Kerberos %s failed: %s / %s", what, gtext, mtext);
}

/* sw_r_gss_new(host): the security context for the service netezza@host. */
SEXP sw_r_gss_new(SEXP host_)
{
    if (TYPEOF(host_) != STRSXP || XLENGTH(host_) != 1 || STRING_ELT(host_, 0) == NA_STRING)
        Rf_error("smartwire internal: host must be one string");
    const char *host = CHAR(STRING_ELT(host_, 0));
    sw_gss *g = (sw_gss *)calloc(1, sizeof *g);
    if (!g) Rf_error("out of memory");
    g->ctx = GSS_C_NO_CONTEXT;
    g->target = GSS_C_NO_NAME;
    SEXP ptr = PROTECT(R_MakeExternalPtr(g, R_NilValue, R_NilValue));
    R_RegisterCFinalizerEx(ptr, sw_gss_finalize, TRUE);
    char spn[512];
    if (strlen(host) > 400) Rf_error("Kerberos: the host name is too long");
    snprintf(spn, sizeof spn, "netezza@%s", host);   /* host-based service form */
    gss_buffer_desc nb;
    nb.value = spn;
    nb.length = strlen(spn);
    OM_uint32 maj, min;
    maj = gss_import_name(&min, &nb, &sw_oid_hostsvc, &g->target);
    if (GSS_ERROR(maj)) sw_gss_fail("SPN import", maj, min);
    UNPROTECT(1);
    return ptr;
}

/* sw_r_gss_step(ptr, token): one gss_init_sec_context() call. token is NULL
 * for the first call, else the token of the server. The result is
 * list(token = raw, complete = logical, mutual = logical): mutual is TRUE
 * only when the server proved that it holds the service key. */
SEXP sw_r_gss_step(SEXP ptr, SEXP in_)
{
    sw_gss *g = TYPEOF(ptr) == EXTPTRSXP ? (sw_gss *)R_ExternalPtrAddr(ptr) : NULL;
    if (!g) Rf_error("the Kerberos context is closed");
    if (!Rf_isNull(in_) && TYPEOF(in_) != RAWSXP)
        Rf_error("smartwire internal: the token must be a raw vector");
    gss_buffer_desc inbuf = GSS_C_EMPTY_BUFFER, outbuf = GSS_C_EMPTY_BUFFER;
    if (!Rf_isNull(in_)) { inbuf.length = (size_t)XLENGTH(in_); inbuf.value = RAW(in_); }
    OM_uint32 maj, min, flags = 0, ignore;
    maj = gss_init_sec_context(&min, GSS_C_NO_CREDENTIAL, &g->ctx, g->target, &sw_oid_krb5,
                               GSS_C_MUTUAL_FLAG, 0, GSS_C_NO_CHANNEL_BINDINGS,
                               inbuf.length ? &inbuf : GSS_C_NO_BUFFER, NULL, &outbuf,
                               &flags, NULL);
    if (GSS_ERROR(maj)) {
        if (outbuf.value) gss_release_buffer(&ignore, &outbuf);
        sw_gss_fail("context initialisation", maj, min);
    }
    /* Copy the token into R memory, then give the buffer back to the library
     * before anything else can fail. */
    SEXP tok = PROTECT(Rf_allocVector(RAWSXP, (R_xlen_t)outbuf.length));
    if (outbuf.length) memcpy(RAW(tok), outbuf.value, outbuf.length);
    if (outbuf.value) gss_release_buffer(&ignore, &outbuf);
    SEXP out = PROTECT(Rf_allocVector(VECSXP, 3));
    SEXP nm = PROTECT(Rf_allocVector(STRSXP, 3));
    SET_STRING_ELT(nm, 0, Rf_mkChar("token"));
    SET_STRING_ELT(nm, 1, Rf_mkChar("complete"));
    SET_STRING_ELT(nm, 2, Rf_mkChar("mutual"));
    Rf_setAttrib(out, R_NamesSymbol, nm);
    SET_VECTOR_ELT(out, 0, tok);
    SET_VECTOR_ELT(out, 1, Rf_ScalarLogical((maj & GSS_S_CONTINUE_NEEDED) ? 0 : 1));
    SET_VECTOR_ELT(out, 2, Rf_ScalarLogical((flags & GSS_C_MUTUAL_FLAG) ? 1 : 0));
    UNPROTECT(3);
    return out;
}

SEXP sw_r_gss_free(SEXP ptr)
{
    if (TYPEOF(ptr) == EXTPTRSXP) sw_gss_finalize(ptr);
    return R_NilValue;
}

#else  /* !SW_HAVE_GSS */

static SEXP sw_no_gss(void)
{
    Rf_error("this build of the smartwire package has no Kerberos (GSS-API) support");
    return R_NilValue;
}
SEXP sw_r_gss_new(SEXP a) { (void)a; return sw_no_gss(); }
SEXP sw_r_gss_step(SEXP a, SEXP b) { (void)a; (void)b; return sw_no_gss(); }
SEXP sw_r_gss_free(SEXP a) { (void)a; return R_NilValue; }

#endif /* SW_HAVE_GSS */

/* sw_r_caps(): c(native = TRUE, tls = , kerberos = ): what this build has. */
SEXP sw_r_caps(void)
{
    SEXP out = PROTECT(Rf_allocVector(LGLSXP, 3));
    SEXP nm = PROTECT(Rf_allocVector(STRSXP, 3));
    SET_STRING_ELT(nm, 0, Rf_mkChar("native"));
    SET_STRING_ELT(nm, 1, Rf_mkChar("tls"));
    SET_STRING_ELT(nm, 2, Rf_mkChar("kerberos"));
    Rf_setAttrib(out, R_NamesSymbol, nm);
    LOGICAL(out)[0] = 1;
#ifdef SW_HAVE_TLS
    LOGICAL(out)[1] = 1;
#else
    LOGICAL(out)[1] = 0;
#endif
#ifdef SW_HAVE_GSS
    LOGICAL(out)[2] = 1;
#else
    LOGICAL(out)[2] = 0;
#endif
    UNPROTECT(2);
    return out;
}

/* src/decode.c: the batch decoder of dbos rows (no system library). */
SEXP sw_r_dbos_rows(SEXP desc, SEXP bodies, SEXP from_, SEXP ncols_, SEXP enc_, SEXP jenc_);
SEXP sw_r_rows_frame(SEXP rows, SEXP ncol_);

static const R_CallMethodDef sw_call_methods[] = {
    {"sw_r_caps",       (DL_FUNC)&sw_r_caps,       0},
    {"sw_r_io_connect", (DL_FUNC)&sw_r_io_connect, 3},
    {"sw_r_io_tls",     (DL_FUNC)&sw_r_io_tls,     6},
    {"sw_r_io_info",    (DL_FUNC)&sw_r_io_info,    1},
    {"sw_r_io_wait",    (DL_FUNC)&sw_r_io_wait,    2},
    {"sw_r_io_read",    (DL_FUNC)&sw_r_io_read,    3},
    {"sw_r_io_write",   (DL_FUNC)&sw_r_io_write,   3},
    {"sw_r_io_take",    (DL_FUNC)&sw_r_io_take,    3},
    {"sw_r_dbos_rows",  (DL_FUNC)&sw_r_dbos_rows,  6},
    {"sw_r_rows_frame", (DL_FUNC)&sw_r_rows_frame, 2},
    {"sw_r_io_close",   (DL_FUNC)&sw_r_io_close,   1},
    {"sw_r_gss_new",    (DL_FUNC)&sw_r_gss_new,    1},
    {"sw_r_gss_step",   (DL_FUNC)&sw_r_gss_step,   2},
    {"sw_r_gss_free",   (DL_FUNC)&sw_r_gss_free,   1},
    {NULL, NULL, 0}
};

void R_init_smartwire(DllInfo *dll)
{
    R_registerRoutines(dll, NULL, sw_call_methods, NULL, NULL);
    R_useDynamicSymbols(dll, FALSE);
#if defined(_WIN32) && defined(SW_HAVE_TLS)
    WSADATA wsa;
    sw_wsa_ok = WSAStartup(MAKEWORD(2, 2), &wsa) == 0;
    /* The OpenSSL of Rtools reads its configuration file from a folder that
     * any local user can create (see sw_load_windows_roots), and also from
     * the OPENSSL_CONF variable. A configuration file can load a provider
     * DLL or lower the TLS rules of this driver. So the Windows build never
     * reads one. This call must come before any other OpenSSL call. The
     * guard needs the STATIC OpenSSL of Rtools: this DLL then has its own
     * copy of OpenSSL. With a shared OpenSSL DLL that another package
     * already initialised, the configuration is read already, and this
     * call changes nothing. */
    sw_ssl_init_ok = OPENSSL_init_ssl(OPENSSL_INIT_NO_LOAD_CONFIG, NULL) == 1;
#endif
}

#if defined(_WIN32) && defined(SW_HAVE_TLS)
void R_unload_smartwire(DllInfo *dll)
{
    (void)dll;
    if (sw_wsa_ok) WSACleanup();
    sw_wsa_ok = 0;
}
#endif
