/*
 * Regression test for #816: smartwire_stream_*() reads the rows from the
 * socket one at a time, as the caller asks for them, and an early close reads
 * the rest of the answer (it never closes the socket mid-answer, #188).
 *
 * Unity build (#include the .c), no network. A forked fake server answers by
 * SQL text with NPS frames (P T D C Z, as protocol_sync_test.c). For the SQL
 * "LAZY" it sends the row descriptor and ONE row, and sends the other rows
 * only after the test writes to a control pipe. A library that reads the
 * whole answer before it gives the first row waits for rows that do not
 * come, and the read fails after 3 s.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

#include <assert.h>
#include <signal.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <netinet/in.h>
#include <fcntl.h>

typedef struct { unsigned char *b; size_t n, cap; } fbuf;

static void fr(fbuf *f, char type, const void *body, size_t n)
{
    if (f->n + 9 + n > f->cap) {
        f->cap = (f->n + 9 + n) * 2;
        f->b = realloc(f->b, f->cap);
        assert(f->b);
    }
    unsigned char *p = f->b + f->n;
    p[0] = (unsigned char)type; memset(p + 1, 0xFF, 4);
    p[5] = (unsigned char)(n >> 24); p[6] = (unsigned char)(n >> 16);
    p[7] = (unsigned char)(n >> 8);  p[8] = (unsigned char)n;
    if (n) memcpy(p + 9, body, n);
    f->n += 9 + n;
}
static void fr_s(fbuf *f, char type, const char *s) { fr(f, type, s, strlen(s) + 1); }
static void fr_Z(fbuf *f) { fr(f, 'Z', NULL, 0); }

static void fr_T(fbuf *f, const char *col)
{
    unsigned char t[64]; size_t n = 0;
    t[n++] = 0; t[n++] = 1;
    n += (size_t)sprintf((char *)t + n, "%s", col) + 1;
    memset(t + n, 0, 11); t[n + 3] = 23; n += 11;            /* INT4 */
    fr_s(f, 'P', "blank");
    fr(f, 'T', t, n);
}
static void fr_D(fbuf *f, long v)
{
    char val[32]; size_t vl = (size_t)sprintf(val, "%ld", v);
    unsigned char d[48];
    d[0] = 0x80; d[1] = 0; d[2] = 0; d[3] = 0; d[4] = (unsigned char)(vl + 4);
    memcpy(d + 5, val, vl);
    fr(f, 'D', d, 5 + vl);
}
/* rows from..to of one SELECT, without the descriptor */
static void fr_rows(fbuf *f, long from, long to) { for (long v = from; v <= to; v++) fr_D(f, v); }

static int read_full(int fd, void *buf, size_t n)
{
    while (n) {
        ssize_t r = read(fd, buf, n);
        if (r <= 0) return -1;
        buf = (char *)buf + r; n -= (size_t)r;
    }
    return 0;
}
static void put(int fd, fbuf *f)
{
    size_t off = 0;
    while (off < f->n) {
        ssize_t w = write(fd, f->b + off, f->n - off);
        if (w <= 0) _exit(1);
        off += (size_t)w;
    }
    f->n = 0;
}

#define LAZY_ROWS 5000
#define BIG_ROWS 3000

/* The cancel listener of the fake server (loopback TCP). */
static int cancel_lfd = -1;

/* "ENDLESS": rows until a CancelRequest comes on the cancel listener, then
 * the error NPS sends for a cancelled statement and 'Z'. The main socket is
 * written without blocking, so the fake can always accept the cancel. */
static void serve_endless(int fd, int logfd)
{
    fbuf f = {0};
    fr_T(&f, "N");
    long next = 1;
    size_t off = 0;
    int fl = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    for (;;) {
        if (off == f.n) { f.n = 0; off = 0; fr_rows(&f, next, next + 99); next += 100; }
        struct pollfd p[2] = { { cancel_lfd, POLLIN, 0 }, { fd, POLLOUT, 0 } };
        if (poll(p, 2, 5000) <= 0) _exit(2);
        if (p[0].revents & POLLIN) {
            int cfd = accept(cancel_lfd, NULL, NULL);
            unsigned char m[16];
            if (cfd < 0 || read_full(cfd, m, 16)) _exit(3);
            dprintf(logfd, "CANCEL\n");
            close(cfd);                                 /* EOF: the cancel is applied */
            break;
        }
        if (p[1].revents & POLLOUT) {
            ssize_t w = write(fd, f.b + off, f.n - off);
            if (w > 0) off += (size_t)w;
            else if (w < 0 && errno != EAGAIN) _exit(4);
        }
    }
    fcntl(fd, F_SETFL, fl);
    /* the rows already in the buffer go out first, as on a real socket */
    fbuf rest = {0};
    size_t left = f.n - off;
    while (left) { ssize_t w = write(fd, f.b + off, left); if (w <= 0) _exit(5); off += (size_t)w; left -= (size_t)w; }
    fr_s(&rest, 'E', "ERROR:  Query was cancelled.\n"); fr_Z(&rest);
    put(fd, &rest);
}

/* "STALLC" and "STALLX": one row, then the server is silent until a
 * CancelRequest comes; then the error text and 'Z'. */
static void serve_stall(int fd, int logfd, const char *errtext)
{
    fbuf f = {0};
    fr_T(&f, "N"); fr_D(&f, 1); put(fd, &f);
    struct pollfd p = { cancel_lfd, POLLIN, 0 };
    if (poll(&p, 1, 8000) <= 0) { dprintf(logfd, "NO CANCEL\n"); }
    else {
        int cfd = accept(cancel_lfd, NULL, NULL);
        unsigned char m[16];
        if (cfd < 0 || read_full(cfd, m, 16)) _exit(3);
        dprintf(logfd, "CANCEL\n");
        close(cfd);
    }
    fr_s(&f, 'E', errtext); fr_Z(&f); put(fd, &f);
}

static void serve(int fd, int logfd, int ctl)
{
    fbuf f = {0};
    for (;;) {
        unsigned char h[5];
        if (read_full(fd, h, 5)) _exit(0);              /* client closed */
        char sql[4096]; size_t n = 0;
        for (;;) {
            if (read_full(fd, sql + n, 1)) _exit(0);
            if (sql[n] == 0 || n == sizeof sql - 2) break;
            n++;
        }
        sql[n] = 0;
        dprintf(logfd, "%s\n", sql);
        if (strcmp(sql, "STALLC") == 0) { serve_stall(fd, logfd, "ERROR:  Query was cancelled.\n"); continue; }
        if (strcmp(sql, "STALLX") == 0) { serve_stall(fd, logfd, "ERROR:  disk full; cancel not done\n"); continue; }
        if (strcmp(sql, "ENDLESS") == 0) {
            serve_endless(fd, logfd);
            continue;
        }
        if (strcmp(sql, "LAZY") == 0) {
            fr_T(&f, "N"); fr_D(&f, 1); put(fd, &f);
            char go;
            if (read(ctl, &go, 1) != 1) _exit(1);       /* wait for the test */
            usleep(50 * 1000);                          /* the client must wait (poll) */
            fr_rows(&f, 2, LAZY_ROWS); fr_s(&f, 'C', "SELECT"); fr_Z(&f);
        } else if (strcmp(sql, "SMALL5") == 0) {
            fr_T(&f, "N"); fr_rows(&f, 1, 5); fr_s(&f, 'C', "SELECT"); fr_Z(&f);
        } else if (strcmp(sql, "BIG") == 0) {
            fr_T(&f, "N"); fr_rows(&f, 1, BIG_ROWS); fr_s(&f, 'C', "SELECT"); fr_Z(&f);
        } else if (strcmp(sql, "STALL") == 0) {
            fr_T(&f, "N"); fr_D(&f, 1); put(fd, &f);
            sleep(3);                                   /* a real server stall */
            fr_s(&f, 'C', "SELECT"); fr_Z(&f);
        } else if (strcmp(sql, "SELECT 1") == 0) {
            fr_T(&f, "ONE"); fr_D(&f, 1); fr_s(&f, 'C', "SELECT"); fr_Z(&f);
        } else if (strcmp(sql, "ERR MID") == 0) {
            fr_T(&f, "N"); fr_rows(&f, 1, 2);
            fr_s(&f, 'E', "ERROR:  Divide by 0\n"); fr_Z(&f);
        } else if (strcmp(sql, "ERR FIRST") == 0) {
            fr_s(&f, 'E', "ERROR:  relation does not exist SWTEST.ADMIN.NO_SUCH\n"); fr_Z(&f);
        } else if (strcmp(sql, "TWO SETS") == 0) {
            fr_T(&f, "A"); fr_rows(&f, 1, 1); fr_s(&f, 'C', "SELECT");
            fr_T(&f, "B"); fr_rows(&f, 2, 3); fr_s(&f, 'C', "SELECT"); fr_Z(&f);
        } else if (strcmp(sql, "INSERT ROWS") == 0) {
            fr_s(&f, 'C', "INSERT 0 7"); fr_Z(&f);
        } else {
            fr_s(&f, 'E', "ERROR:  fake server: no answer scripted\n"); fr_Z(&f);
        }
        put(fd, &f);
    }
}

static smartwire_conn *C;
static pid_t child;
static int logr, ctlw;
static char sentlog[8192];

static void start(void)
{
    int sv[2], lp[2], cp[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    struct sockaddr_in a; memset(&a, 0, sizeof a);
    a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    cancel_lfd = socket(AF_INET, SOCK_STREAM, 0);
    socklen_t al = sizeof a;
    assert(bind(cancel_lfd, (struct sockaddr *)&a, sizeof a) == 0 && listen(cancel_lfd, 4) == 0 &&
           getsockname(cancel_lfd, (struct sockaddr *)&a, &al) == 0);
    assert(pipe(lp) == 0 && pipe(cp) == 0);
    child = fork();
    assert(child >= 0);
    if (child == 0) {
        close(sv[0]); close(lp[0]); close(cp[1]);
        serve(sv[1], lp[1], cp[0]);
        _exit(0);
    }
    close(sv[1]); close(lp[1]); close(cp[0]);
    logr = lp[0]; ctlw = cp[1];
    /* A client that waits for the whole answer fails after 3 s. */
    struct timeval tv = { 3, 0 };
    setsockopt(sv[0], SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    close(cancel_lfd);
    C = calloc(1, sizeof *C);
    C->fd = sv[0];
    /* The cancel key and address, as the login sets them. */
    C->have_key = 1; C->be_pid = 1; C->be_key = 2;
    memcpy(&C->peer, &a, sizeof a); C->peerlen = sizeof a;
    pthread_mutex_init(&C->cancel_mu, NULL);
    pthread_cond_init(&C->cancel_cv, NULL);
}

static void stop(void)
{
    smartwire_close(C);
    C = NULL;
    close(ctlw);
    size_t n = 0;
    ssize_t r;
    while ((r = read(logr, sentlog + n, sizeof sentlog - 1 - n)) > 0) n += (size_t)r;
    sentlog[n] = 0;
    close(logr);
    waitpid(child, NULL, 0);
}

static int failures;
#define CHECK(cond, ...) do { if (cond) printf("ok   " __VA_ARGS__); \
    else { printf("FAIL " __VA_ARGS__); failures++; } printf("\n"); } while (0)

/* The connection is in step: the next query gets its own answer. */
static int in_step(void)
{
    smartwire_result *r = smartwire_query(C, "SELECT 1");
    int ok = r && smartwire_nrows(r) == 1 && strcmp(smartwire_col_name(r, 0), "ONE") == 0;
    if (!ok) printf("     (in_step: %s)\n", r ? "wrong result" : smartwire_error(C));
    smartwire_result_free(r);
    return ok;
}

int main(void)
{
    signal(SIGPIPE, SIG_IGN);
    start();

    /* 1. The first row comes before the server sent the rest. */
    smartwire_stream *s = smartwire_stream_open(C, "LAZY");
    CHECK(s != NULL, "LAZY: the stream opens (%s)", s ? "" : smartwire_error(C));
    const smartwire_result *row = smartwire_stream_result(s);
    CHECK(smartwire_ncols(row) == 1 && strcmp(smartwire_col_name(row, 0), "N") == 0 &&
          smartwire_col_oid(row, 0) == 23, "LAZY: the columns are known before the first row");
    int rc = smartwire_stream_next(s);
    CHECK(rc == 1 && strcmp(smartwire_value(row, 0, 0), "1") == 0,
          "LAZY: the first row comes while the server holds back the rest (rc %d: %s)",
          rc, rc == 1 ? "" : smartwire_error(C));
    assert(write(ctlw, "g", 1) == 1);
    long n = rc == 1, bad = 0;
    size_t maxcap = 0;
    while ((rc = smartwire_stream_next(s)) == 1) {
        n++;
        char want[32]; sprintf(want, "%ld", n);
        if (smartwire_nrows(row) != 1 || strcmp(smartwire_value(row, 0, 0), want) != 0) bad++;
        if ((size_t)s->rd.sres->cap > maxcap) maxcap = (size_t)s->rd.sres->cap;
    }
    CHECK(rc == 0 && n == LAZY_ROWS && bad == 0, "LAZY: all %d rows in order (got %ld, %ld wrong, rc %d)",
          LAZY_ROWS, n, bad, rc);
    CHECK(maxcap <= 64, "LAZY: the stream holds one row at a time (row slots %zu)", maxcap);
    CHECK(smartwire_stream_next(s) == 0, "LAZY: next after the end gives 0 again");
    CHECK(smartwire_stream_close(s) == 0, "LAZY: close after the end gives 0");
    CHECK(in_step(), "LAZY: the connection is in step after the stream");

    /* 2. An early close reads the rest of the answer. */
    s = smartwire_stream_open(C, "BIG");
    for (int i = 0; s && i < 10; i++) smartwire_stream_next(s);
    CHECK(s && strcmp(smartwire_value(smartwire_stream_result(s), 0, 0), "10") == 0,
          "BIG: 10 rows read");
    rc = smartwire_stream_close(s);
    CHECK(rc == 0, "BIG: early close gives 0 (%s)", smartwire_error(C));
    CHECK(!C->closed && C->fd >= 0, "BIG: early close keeps the socket open");
    CHECK(in_step(), "BIG: the connection is in step after the early close");

    /* 3. A second query while a stream is open is refused and not sent. */
    s = smartwire_stream_open(C, "BIG");
    smartwire_result *r = smartwire_query(C, "SELECT 1");
    CHECK(r == NULL && strstr(smartwire_error(C), "a stream is open"),
          "busy: smartwire_query() is refused while a stream is open (%s)", smartwire_error(C));
    smartwire_result_free(r);
    CHECK(smartwire_stream_open(C, "SELECT 1") == NULL, "busy: a second stream is refused");
    CHECK(smartwire_next_result(C) == NULL && strstr(smartwire_error(C), "a stream is open"),
          "busy: smartwire_next_result() is refused");
    CHECK(smartwire_stream_next(s) == 1, "busy: the open stream still works");
    smartwire_stream_close(s);
    CHECK(in_step(), "busy: the connection is in step");

    /* 4. An error after rows. */
    s = smartwire_stream_open(C, "ERR MID");
    int r1 = smartwire_stream_next(s), r2 = smartwire_stream_next(s), r3 = smartwire_stream_next(s);
    CHECK(r1 == 1 && r2 == 1 && r3 == -1 && strstr(smartwire_error(C), "Divide by 0"),
          "ERR MID: two rows, then -1 with the server text (%d %d %d: %s)", r1, r2, r3,
          smartwire_error(C));
    CHECK(smartwire_stream_next(s) == -1, "ERR MID: next after the error gives -1 again");
    CHECK(smartwire_stream_close(s) == 0, "ERR MID: close gives 0");
    CHECK(in_step(), "ERR MID: the connection is in step");

    /* 5. An error before the first row: open gives NULL. */
    s = smartwire_stream_open(C, "ERR FIRST");
    CHECK(s == NULL && strstr(smartwire_error(C), "relation does not exist"),
          "ERR FIRST: open gives NULL with the server text");
    CHECK(in_step(), "ERR FIRST: the connection is in step");

    /* 6. A second row set fails the stream and is read to the end. */
    s = smartwire_stream_open(C, "TWO SETS");
    r1 = smartwire_stream_next(s); r2 = smartwire_stream_next(s);
    CHECK(r1 == 1 && r2 == -1 && strstr(smartwire_error(C), "second statement"),
          "TWO SETS: one row, then -1 (%d %d: %s)", r1, r2, smartwire_error(C));
    smartwire_stream_close(s);
    CHECK(in_step(), "TWO SETS: the connection is in step");

    /* 7. A statement with no rows. */
    s = smartwire_stream_open(C, "INSERT ROWS");
    CHECK(s && smartwire_ncols(smartwire_stream_result(s)) == 0 && smartwire_stream_next(s) == 0 &&
          smartwire_update_count(C) == 7, "INSERT: no rows, the count is 7");
    smartwire_stream_close(s);

    /* 8. Early close of an answer that does not end: after the grace time
     * the close sends a CancelRequest and reads to 'Z'; the socket stays. */
    sw_stream_grace_ms = 100;
    s = smartwire_stream_open(C, "ENDLESS");
    for (int i = 0; s && i < 10; i++) smartwire_stream_next(s);
    long long t0 = sw_now_ms();
    rc = smartwire_stream_close(s);
    long long took = sw_now_ms() - t0;
    CHECK(rc == 0 && !C->closed && C->fd >= 0 && smartwire_error(C)[0] == 0,
          "ENDLESS: the close cancels, drains and keeps the socket (rc %d, %lld ms: %s)",
          rc, took, smartwire_error(C));
    CHECK(in_step(), "ENDLESS: the connection is in step");

    /* 8b. A server that stays silent: the close cancels after the grace time
     * (100 ms), not after a read timeout, and keeps the connection. */
    int flc = fcntl(C->fd, F_GETFL, 0);
    fcntl(C->fd, F_SETFL, flc | O_NONBLOCK);              /* as after a real login */
    C->nonblocking = 1;
    s = smartwire_stream_open(C, "STALLC");
    smartwire_stream_next(s);
    t0 = sw_now_ms();
    rc = smartwire_stream_close(s);
    took = sw_now_ms() - t0;
    CHECK(rc == 0 && took < 1000 && smartwire_error(C)[0] == 0,
          "STALLC: the close cancels a silent server near the grace time (rc %d, %lld ms: %s)",
          rc, took, smartwire_error(C));
    CHECK(in_step(), "STALLC: the connection is in step");
    /* 8c. After our cancel, an error that only NAMES a cancel is a real
     * error: the close reports it (1). */
    s = smartwire_stream_open(C, "STALLX");
    smartwire_stream_next(s);
    rc = smartwire_stream_close(s);
    CHECK(rc == 1 && strstr(smartwire_error(C), "disk full"),
          "STALLX: a real error after the cancel is kept (rc %d: %s)", rc, smartwire_error(C));
    CHECK(in_step(), "STALLX: the connection is in step");
    fcntl(C->fd, F_SETFL, flc);
    C->nonblocking = 0;

    /* 9. Inside a transaction the close sends no cancel (a cancel fails the
     * transaction): it reads the rest. */
    sw_stream_grace_ms = 0;
    C->in_tx = 1;
    s = smartwire_stream_open(C, "BIG");
    smartwire_stream_next(s);
    t0 = sw_now_ms();
    rc = smartwire_stream_close(s);
    took = sw_now_ms() - t0;
    /* This fake does not accept a cancel during "BIG": a CancelRequest would
     * wait for its 5 s deadline. */
    CHECK(rc == 0 && C->in_tx == 1 && C->tx_failed == 0 && took < 2000,
          "BIG in a transaction: drained, no cancel (%lld ms)", took);
    C->in_tx = 0;
    sw_stream_grace_ms = 1000;

    /* 10. The query timeout counts only the waits for the server. The
     * caller holds row 1 for 300 ms (timeout 200 ms), then the server sends
     * the rest at once: the next read must wait a moment, and a deadline
     * that counted the caller's time would fire there. */
    int fl0 = fcntl(C->fd, F_GETFL, 0);
    fcntl(C->fd, F_SETFL, fl0 | O_NONBLOCK);              /* reads poll and check deadlines */
    C->nonblocking = 1;
    smartwire_set_query_timeout(C, 200);
    s = smartwire_stream_open(C, "LAZY");
    n = 0;
    rc = smartwire_stream_next(s);
    if (rc == 1) n++;
    usleep(300 * 1000);
    assert(write(ctlw, "g", 1) == 1);
    while (s && (rc = smartwire_stream_next(s)) == 1) n++;
    /* A timeout would send a CancelRequest, which this fake does not answer
     * during LAZY: the caller would wait 5 s for it and see "timed out". */
    CHECK(s && rc == 0 && n == LAZY_ROWS && !strstr(smartwire_error(C), "timed out") &&
          s->q.timed_out == 0, "slow consumer: every row, no timeout (%ld, rc %d: %s)",
          n, rc, smartwire_error(C));
    smartwire_stream_close(s);
    smartwire_set_query_timeout(C, 0);
    fcntl(C->fd, F_SETFL, fl0);
    C->nonblocking = 0;
    CHECK(in_step(), "slow consumer: the connection is in step");

    /* 11. smartwire_close() with an open stream reads the rest first. */
    s = smartwire_stream_open(C, "BIG");
    smartwire_stream_next(s);
    stop();
    /* The rows that were drained are lost: never a normal end. */
    rc = smartwire_stream_next(s);
    CHECK(rc == -1 && strstr(smartwire_stream_error(s), "closed before the end of the stream"),
          "close: the stream FAILS after smartwire_close() (rc %d: %s)", rc, smartwire_stream_error(s));
    CHECK(smartwire_stream_next(s) == -1, "close: next after that gives -1 again");
    CHECK(smartwire_stream_close(s) == -1, "close: smartwire_stream_close() frees it, gives -1");
    int nsel = 0;
    for (const char *p = sentlog; (p = strstr(p, "SELECT 1\n")); p++) nsel++;
    int ncancel = 0;
    for (const char *p = sentlog; (p = strstr(p, "CANCEL\n")); p++) ncancel++;
    CHECK(ncancel == 3, "log: one CancelRequest each for ENDLESS, STALLC and STALLX, none for the small "
          "answers and none inside the transaction (%d)", ncancel);
    CHECK(nsel == 10, "log: only the 10 in-step queries reached the server, the refused "
          "ones did not (%d)", nsel);

    /* 12. A real server stall still times out (own connection; the drain
     * deadline is short, and this fake answers no cancel). */
    start();
    C->have_key = 0;
    /* as after a real login: a non-blocking socket, so the reads poll and
     * check the deadlines */
    fcntl(C->fd, F_SETFL, fcntl(C->fd, F_GETFL, 0) | O_NONBLOCK);
    C->nonblocking = 1;
    sw_drain_ms = 300;
    smartwire_set_query_timeout(C, 200);
    s = smartwire_stream_open(C, "STALL");
    r1 = smartwire_stream_next(s);
    t0 = sw_now_ms();
    r2 = smartwire_stream_next(s);
    took = sw_now_ms() - t0;
    CHECK(r1 == 1 && r2 == -1 && strstr(smartwire_error(C), "timed out") && took < 2000,
          "server stall: the timeout fires (%d %d, %lld ms: %s)", r1, r2, took, smartwire_error(C));
    smartwire_stream_close(s);
    stop();
    sw_drain_ms = 10000;
    if (failures) { printf("stream_816_test: %d FAILED\n", failures); return 1; }
    printf("stream_816_test: all passed\n");
    return 0;
}
