/*
 * (#981) A fake NPS answer on a socketpair, for unity-build tests that
 * #include "../src/smartwire.c" first. The test writes the server answers
 * BEFORE the call (the client only reads them in order), and afterwards
 * reads what the client sent with sent_sql(). Small answers only: the
 * socket buffers must hold them.
 */
#include <assert.h>
#include <fcntl.h>
#include <string.h>
#include <sys/socket.h>
#include <pthread.h>
#include <stdint.h>

static int failures;

#define CHECK(cond, ...) do { int ok_ = (cond); \
        if (ok_) { printf("ok   "); printf(__VA_ARGS__); printf("\n"); } \
        else { failures++; fprintf(stderr, "FAIL "); fprintf(stderr, __VA_ARGS__); \
               fprintf(stderr, "\n"); } } while (0)

static int g_fd;                 /* server end of the current socketpair */
static smartwire_conn C;

/* The answers go to a queue, and a writer thread sends them in large
 * writes while the client reads. Direct small writes would block the test:
 * an AF_UNIX socket charges a whole buffer unit for each small write, so a
 * few thousand frames fill the send buffer before the client reads any. */
static pthread_mutex_t q_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t q_cv = PTHREAD_COND_INITIALIZER;
static unsigned char *q_buf;
static size_t q_len, q_cap;
static int q_stop, q_busy;
static pthread_t q_thr;

static void *q_writer(void *arg)
{
    int fd = (int)(intptr_t)arg;
    pthread_mutex_lock(&q_mu);
    for (;;) {
        while (!q_len && !q_stop) pthread_cond_wait(&q_cv, &q_mu);
        if (!q_len && q_stop) break;
        unsigned char *b = q_buf; size_t n = q_len;
        q_buf = NULL; q_len = q_cap = 0; q_busy = 1;
        pthread_mutex_unlock(&q_mu);
        for (size_t o = 0; o < n; ) {
            ssize_t w = write(fd, b + o, n - o);
            if (w <= 0) break;                  /* the client closed: drop the rest */
            o += (size_t)w;
        }
        free(b);
        pthread_mutex_lock(&q_mu);
        q_busy = 0;
        pthread_cond_broadcast(&q_cv);
    }
    pthread_mutex_unlock(&q_mu);
    return NULL;
}

static void q_put(const void *p, size_t n)
{
    pthread_mutex_lock(&q_mu);
    if (q_len + n > q_cap) {
        size_t cap = q_cap ? q_cap * 2 : 4096;
        while (cap < q_len + n) cap *= 2;
        q_buf = realloc(q_buf, cap);
        assert(q_buf);
        q_cap = cap;
    }
    memcpy(q_buf + q_len, p, n);
    q_len += n;
    pthread_cond_broadcast(&q_cv);
    pthread_mutex_unlock(&q_mu);
}

static void frame(char type, const void *body, size_t n)
{
    unsigned char hdr[9] = { (unsigned char)type, 0, 0, 0, 0,
        (unsigned char)(n >> 24), (unsigned char)(n >> 16),
        (unsigned char)(n >> 8), (unsigned char)n };
    q_put(hdr, 9);
    if (n) q_put(body, n);
}

static void put_be32(unsigned char *p, int32_t v)
{ p[0] = (unsigned char)(v >> 24); p[1] = (unsigned char)(v >> 16); p[2] = (unsigned char)(v >> 8); p[3] = (unsigned char)v; }

static void frame_C(const char *tag) { frame('C', tag, strlen(tag) + 1); }
__attribute__((unused)) static void frame_E(const char *text) { frame('E', text, strlen(text) + 1); }
__attribute__((unused)) static void frame_N(const char *text) { frame('N', text, strlen(text) + 1); }
static void frame_Z(void) { static const unsigned char z[1]; frame('Z', z, 0); }
/* A whole answer of one statement with a tag only. */
__attribute__((unused)) static void answer_tag(const char *tag) { frame_C(tag); frame_Z(); }

/* 'T' with ncols columns; names[i], oids[i] */
__attribute__((unused)) static void frame_T(int ncols, const char *const *names, const int *oids)
{
    unsigned char b[4096];         /* the external_table query has 44 columns */
    size_t o = 2;
    b[0] = (unsigned char)(ncols >> 8); b[1] = (unsigned char)ncols;
    for (int i = 0; i < ncols; i++) {
        size_t n = strlen(names[i]) + 1;
        memcpy(b + o, names[i], n); o += n;
        put_be32(b + o, oids[i]); o += 4;
        memset(b + o, 0, 7); o += 7;
    }
    frame('T', b, o);
}

/* 'D' with ncols text values; NULL = SQL NULL */
__attribute__((unused)) static void frame_D(int ncols, const char *const *vals)
{
    unsigned char b[4096];
    size_t bml = ((size_t)ncols + 7) / 8, o = bml;
    memset(b, 0, bml);
    for (int i = 0; i < ncols; i++) {
        if (!vals[i]) continue;
        b[i / 8] |= (unsigned char)(0x80 >> (i % 8));
        size_t n = strlen(vals[i]);
        put_be32(b + o, (int32_t)(n + 4)); o += 4;
        memcpy(b + o, vals[i], n); o += n;
    }
    frame('D', b, o);
}

__attribute__((unused)) static void answer_select1(void)
{
    const char *n[] = {"ONE"}; const int t[] = {23}; const char *v[] = {"1"};
    frame_T(1, n, t); frame_D(1, v); frame_C("SELECT 1"); frame_Z();
}

static void begin_conn(void)
{
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    int big = 1 << 20;
    setsockopt(sv[0], SOL_SOCKET, SO_SNDBUF, &big, sizeof big);
    setsockopt(sv[1], SOL_SOCKET, SO_RCVBUF, &big, sizeof big);
    setsockopt(sv[1], SOL_SOCKET, SO_SNDBUF, &big, sizeof big);
    setsockopt(sv[0], SOL_SOCKET, SO_RCVBUF, &big, sizeof big);
    /* A client that waits for an answer the test did not write must fail
     * the test, not hang it: the library polls with no deadline when no
     * timeout is set. SIGALRM ends the process with a failure status. */
    alarm(60);
    dbos_free(&C.dbos);
    results_clear(&C);
    memset(&C, 0, sizeof C);
    C.fd = sv[0];
    g_fd = sv[1];
    q_stop = 0;
    assert(pthread_create(&q_thr, NULL, q_writer, (void *)(intptr_t)sv[1]) == 0);
}

static void end_conn(void)
{
    if (C.fd >= 0) shutdown(C.fd, SHUT_RDWR);  /* a writer blocked on a full buffer wakes */
    pthread_mutex_lock(&q_mu);
    q_stop = 1;
    pthread_cond_broadcast(&q_cv);
    pthread_mutex_unlock(&q_mu);
    pthread_join(q_thr, NULL);
    free(q_buf); q_buf = NULL; q_len = q_cap = 0;
    close(g_fd);
    if (C.fd >= 0) close(C.fd);
    C.fd = -1;
    results_clear(&C);
    notices_clear(&C);
    free(C.srv_err); C.srv_err = NULL;      /* the text of a server error (sw_note_server_error) */
}

/* Every SQL text the client sent since the last call, each followed by
 * '|'. A message is ['P'][4-byte marker][sql][NUL]. */
static char sent_buf[1 << 18];
__attribute__((unused)) static const char *sent_sql(void)
{
    static unsigned char raw[1 << 18];
    size_t n = 0;
    int fl = fcntl(g_fd, F_GETFL);
    fcntl(g_fd, F_SETFL, fl | O_NONBLOCK);
    ssize_t r;
    while (n < sizeof raw && (r = read(g_fd, raw + n, sizeof raw - n)) > 0) n += (size_t)r;
    fcntl(g_fd, F_SETFL, fl);
    size_t o = 0, i = 0;
    while (i + 5 <= n && raw[i] == 'P') {
        i += 5;
        while (i < n && raw[i] && o + 2 < sizeof sent_buf) sent_buf[o++] = (char)raw[i++];
        i++;
        sent_buf[o++] = '|';
    }
    sent_buf[o] = 0;
    return sent_buf;
}
