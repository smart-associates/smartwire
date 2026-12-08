/*
 * Regression test for #188: on a timeout or a cancel while a statement runs,
 * the library must (1) send the NPS CancelRequest on a NEW socket and read
 * that socket to EOF, (2) drain the answer to 'Z' within one deadline, and
 * (3) close the connection only when the drain fails. NPS 7.2 aborts the
 * backend and restarts the whole system when a client closes its socket
 * while a query runs.
 *
 * Unity build (#include the .c), no TLS. A forked fake appliance on
 * 127.0.0.1 sends BackendKeyData ('K') at login, runs "slow" statements that
 * stop when a valid CancelRequest arrives, and logs every SQL text and every
 * CancelRequest to a file.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

#include <arpa/inet.h>
#include <assert.h>
#include <pthread.h>
#include <signal.h>
#include <sys/wait.h>
#include <time.h>

#define FAKE_PID 4711
#define FAKE_KEY 0x5eed1234
static const char *LOG = "build/cancel_test_fake.log";
static int failures;

#define CHECK(cond, ...) do { if (cond) { printf("ok   "); printf(__VA_ARGS__); printf("\n"); } \
    else { failures++; fprintf(stderr, "FAIL "); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

/* ---- fake appliance (child process, one thread per connection) ----------- */

static int cancel_delay_ms;          /* the fake applies a cancel this late */
static int fake_ignore;              /* the fake ignores this many valid cancels */
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static int running, cancel_flag;
static int logfd;

static void sleep_ms(int ms)
{
    struct timespec ts = { ms / 1000, (long)(ms % 1000) * 1000000L };
    nanosleep(&ts, NULL);
}

static long long now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static int rd(int fd, void *buf, size_t n)
{
    while (n) {
        ssize_t r = read(fd, buf, n);
        if (r <= 0) return -1;
        buf = (char *)buf + r; n -= (size_t)r;
    }
    return 0;
}

static int wr(int fd, const void *buf, size_t n) { return write(fd, buf, n) == (ssize_t)n ? 0 : -1; }

/* [type][4-byte marker][int32 body length][body] */
static int frame(int fd, char type, const void *body, size_t n)
{
    unsigned char h[9] = { (unsigned char)type, 0xFF, 0xFF, 0xFF, 0xFF,
                           (unsigned char)(n >> 24), (unsigned char)(n >> 16),
                           (unsigned char)(n >> 8), (unsigned char)n };
    return wr(fd, h, 9) || (n && wr(fd, body, n)) ? -1 : 0;
}
static int frame_s(int fd, char type, const char *s) { return frame(fd, type, s, strlen(s) + 1); }
static int ready(int fd) { return frame(fd, 'Z', NULL, 0); }

static int select_val(int fd, const char *val)
{
    unsigned char t[32]; size_t n = 0;
    t[n++] = 0; t[n++] = 1;
    n += (size_t)sprintf((char *)t + n, "V") + 1;
    memset(t + n, 0, 11); t[n + 3] = 23; n += 11;
    unsigned char d[32]; size_t vl = strlen(val);
    d[0] = 0x80; d[1] = 0; d[2] = 0; d[3] = 0; d[4] = (unsigned char)(vl + 4);
    memcpy(d + 5, val, vl);
    return frame_s(fd, 'P', "blank") || frame(fd, 'T', t, n) || frame(fd, 'D', d, 5 + vl) ||
           frame_s(fd, 'C', "SELECT");
}

/* Run for ms unless a cancel arrives. Returns 1 when cancelled. */
static int slow(int ms)
{
    pthread_mutex_lock(&mu); running = 1; cancel_flag = 0; pthread_mutex_unlock(&mu);
    int cancelled = 0;
    for (long long end = now_ms() + ms; now_ms() < end; ) {
        pthread_mutex_lock(&mu); cancelled = cancel_flag; pthread_mutex_unlock(&mu);
        if (cancelled) break;
        sleep_ms(5);
    }
    pthread_mutex_lock(&mu); running = 0; cancel_flag = 0; pthread_mutex_unlock(&mu);
    return cancelled;
}

static void serve_cancel(int fd, const unsigned char *h)
{
    unsigned char b[12];
    if (rd(fd, b, 12)) { dprintf(logfd, "CANCEL short\n"); return; }
    uint32_t code = be32(b), pid = be32(b + 4), key = be32(b + 8);
    int ok = be32(h) == 16 && code == 80877102 && pid == FAKE_PID && key == FAKE_KEY;
    sleep_ms(cancel_delay_ms);
    pthread_mutex_lock(&mu);
    int ignored = ok && fake_ignore > 0;
    if (ignored) fake_ignore--;                      /* a LOST cancel */
    else if (ok && running) cancel_flag = 1;
    pthread_mutex_unlock(&mu);
    dprintf(logfd, "CANCEL %s\n", ignored ? "ignored" : ok ? "ok" : "badkey");
    /* the server closes the cancel socket after it applied the cancel */
}

static void serve_main(int fd, const unsigned char *h)
{
    /* login: 'N' to each step, the first frame's 4 bytes are already read */
    unsigned char p[512];
    uint32_t total = be32(h);
    for (;;) {
        if (total < 6 || total - 4 > sizeof p || rd(fd, p, total - 4)) return;
        unsigned op = (p[0] << 8) | p[1];
        if (op == 1000) break;
        if (wr(fd, "N", 1)) return;
        unsigned char hh[4];
        if (rd(fd, hh, 4)) return;
        total = be32(hh);
    }
    unsigned char ok[5] = { 'R', 0, 0, 0, 0 };
    unsigned char k[8];
    put_i32(k, FAKE_PID); put_i32(k + 4, (uint32_t)FAKE_KEY);
    if (wr(fd, ok, 5) || frame(fd, 'K', k, 8) || ready(fd)) return;
    for (;;) {
        unsigned char q[5];
        char sql[512]; size_t n = 0;
        if (rd(fd, q, 5)) return;
        for (;;) {
            if (rd(fd, sql + n, 1)) return;
            if (!sql[n] || n == sizeof sql - 2) break;
            n++;
        }
        sql[n] = 0;
        dprintf(logfd, "SQL %s\n", sql);
        int ms; char val[32] = "1";
        if (sscanf(sql, "SLOW %d %31s", &ms, val) >= 1) {
            if (slow(ms)) { if (frame_s(fd, 'E', "ERROR:  Query was cancelled.\n")) return; }
            else if (select_val(fd, val)) return;
        } else if (sscanf(sql, "BEGIN; SLOW %d", &ms) == 1) {
            if (frame_s(fd, 'C', "BEGIN")) return;
            if (slow(ms)) {
                if (frame_s(fd, 'N', "NOTICE:  Error occurred while executing PL/pgSQL function\n") ||
                    frame_s(fd, 'E', "ERROR:  Current transaction block is aborted. Must issue ROLLBACK to continue.\n"))
                    return;
            } else if (select_val(fd, val)) return;
        } else if (strcmp(sql, "TRICKLE") == 0) {
            pthread_mutex_lock(&mu); running = 1; pthread_mutex_unlock(&mu);
            for (;;) {                                   /* never reaches 'Z' */
                if (frame_s(fd, 'N', "NOTICE:  tick\n")) return;
                sleep_ms(100);
            }
        } else if (strcmp(sql, "BEGIN") == 0) {
            if (frame_s(fd, 'C', "BEGIN")) return;
        } else if (strcmp(sql, "ROLLBACK") == 0) {
            if (frame_s(fd, 'C', "ROLLBACK")) return;
        } else if (strncmp(sql, "SELECT ", 7) == 0) {
            if (select_val(fd, sql + 7)) return;
        }
        if (ready(fd)) return;
    }
}

static void *conn_thread(void *arg)
{
    int fd = (int)(intptr_t)arg;
    unsigned char h[4];
    if (rd(fd, h, 4) == 0) {
        if (be32(h) == 16) serve_cancel(fd, h);           /* CancelRequest */
        else serve_main(fd, h);
    }
    close(fd);
    return NULL;
}

static pid_t fake_pid;
static int fake_port;

static void fake_start(int delay_ms)
{
    cancel_delay_ms = delay_ms;
    unlink(LOG);
    int lfd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a; memset(&a, 0, sizeof a);
    a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    assert(bind(lfd, (struct sockaddr *)&a, sizeof a) == 0 && listen(lfd, 8) == 0);
    socklen_t al = sizeof a;
    assert(getsockname(lfd, (struct sockaddr *)&a, &al) == 0);
    fake_port = ntohs(a.sin_port);
    fake_pid = fork();
    assert(fake_pid >= 0);
    if (fake_pid == 0) {
        alarm(30);
        logfd = open(LOG, O_WRONLY | O_CREAT | O_APPEND, 0600);
        for (;;) {
            int fd = accept(lfd, NULL, NULL);
            if (fd < 0) _exit(0);
            pthread_t t;
            pthread_create(&t, NULL, conn_thread, (void *)(intptr_t)fd);
            pthread_detach(t);
        }
    }
    close(lfd);
}

/* Stop the fake and return how often needle is in its log. */
static int fake_stop(const char *needle)
{
    int st;
    kill(fake_pid, SIGKILL);
    waitpid(fake_pid, &st, 0);
    FILE *f = fopen(LOG, "r");
    char buf[16384] = "";
    size_t n = f ? fread(buf, 1, sizeof buf - 1, f) : 0;
    buf[n] = 0;
    if (f) fclose(f);
    int count = 0;
    if (needle) for (char *p = buf; (p = strstr(p, needle)); p++) count++;
    return count;
}

static smartwire_conn *open_conn(void)
{
    char err[256] = "";
    smartwire_conn *c = smartwire_connect("127.0.0.1", fake_port, "DB", "u188", "pw", 0,
                                          err, sizeof err);
    if (!c) fprintf(stderr, "connect: %s\n", err);
    assert(c);
    return c;
}

static const char *one_value(smartwire_conn *c, const char *sql, char *out, size_t outlen)
{
    smartwire_result *r = smartwire_query(c, sql);
    if (!r) { snprintf(out, outlen, "ERR: %s", smartwire_error(c)); return out; }
    snprintf(out, outlen, "%s", smartwire_nrows(r) == 1 ? smartwire_value(r, 0, 0) : "(no row)");
    smartwire_result_free(r);
    return out;
}

/* ---- the cases ------------------------------------------------------------ */

static void test_timeout_cancels_and_drains(void)
{
    char v[600];
    fake_start(0);
    smartwire_conn *c = open_conn();
    smartwire_set_query_timeout(c, 200);
    long long t0 = now_ms();
    one_value(c, "SLOW 3000", v, sizeof v);
    long long dt = now_ms() - t0;
    CHECK(strstr(v, "timed out after 200 ms") && strstr(v, "Query was cancelled"),
          "timeout: the error says timed out and cancelled [%s]", v);
    CHECK(dt < 1500, "timeout: the call returned after %lld ms, not 3000", dt);
    CHECK(!strstr(v, "connection closed"), "timeout: the connection stays open");
    smartwire_set_query_timeout(c, 0);
    CHECK(strcmp(one_value(c, "SELECT 42", v, sizeof v), "42") == 0,
          "timeout: the next query returns its own answer (%s)", v);
    smartwire_close(c);
    CHECK(fake_stop("CANCEL ok") == 1, "timeout: one CancelRequest with the login key");
}

static void test_accept_aborted_answer(void)
{
    char v[600];
    fake_start(0);
    smartwire_conn *c = open_conn();
    smartwire_set_query_timeout(c, 200);
    one_value(c, "BEGIN; SLOW 3000", v, sizeof v);
    CHECK(strstr(v, "timed out") && strstr(v, "Current transaction block is aborted"),
          "cancel in NZPLSQL: the aborted-transaction answer is accepted [%s]", v);
    CHECK(smartwire_transaction_status(c) == SMARTWIRE_TX_IDLE,
          "cancel after a BEGIN in the same call: the transaction is rolled back (status %d)",
          smartwire_transaction_status(c));
    smartwire_set_query_timeout(c, 0);
    CHECK(strcmp(one_value(c, "SELECT 42", v, sizeof v), "42") == 0,
          "cancel after BEGIN: the next query returns 42 (%s)", v);
    smartwire_close(c);
    CHECK(fake_stop("SQL ROLLBACK") == 1, "cancel after BEGIN: the library sent ROLLBACK");
}

static void test_cancel_in_callers_transaction(void)
{
    char v[600];
    fake_start(0);
    smartwire_conn *c = open_conn();
    one_value(c, "BEGIN", v, sizeof v);
    smartwire_set_query_timeout(c, 200);
    one_value(c, "BEGIN; SLOW 3000", v, sizeof v);
    CHECK(smartwire_transaction_status(c) == SMARTWIRE_TX_FAILED,
          "cancel in the caller's own transaction: it stays FAILED for the caller (status %d)",
          smartwire_transaction_status(c));
    CHECK(strcmp(one_value(c, "ROLLBACK", v, sizeof v), "(no row)") == 0 &&
          smartwire_transaction_status(c) == SMARTWIRE_TX_IDLE, "the caller's ROLLBACK ends it");
    smartwire_close(c);
    CHECK(fake_stop("SQL ROLLBACK") == 1, "the library sent no ROLLBACK of its own");
}

static void test_late_cancel(void)
{
    char v[600];
    fake_start(300);               /* the fake applies the cancel 300 ms late */
    smartwire_conn *c = open_conn();
    smartwire_set_query_timeout(c, 200);
    one_value(c, "SLOW 250 7", v, sizeof v);
    CHECK(strcmp(v, "7") == 0, "late cancel: the statement that ended on its own gives 7 (%s)", v);
    smartwire_set_query_timeout(c, 0);
    one_value(c, "SLOW 500 43", v, sizeof v);
    CHECK(strcmp(v, "43") == 0, "late cancel: the next statement returns its own answer (%s)", v);
    smartwire_close(c);
    CHECK(fake_stop("CANCEL ok") == 1, "late cancel: one CancelRequest");
}

static void test_trickle_closes_at_deadline(void)
{
    char v[600];
    sw_drain_ms = 700;
    fake_start(0);
    smartwire_conn *c = open_conn();
    smartwire_set_query_timeout(c, 200);
    long long t0 = now_ms();
    one_value(c, "TRICKLE", v, sizeof v);
    long long dt = now_ms() - t0;
    CHECK(strstr(v, "connection closed") != NULL, "trickle: the drain fails and closes [%s]", v);
    CHECK(dt >= 800 && dt < 2000,
          "trickle: one absolute drain deadline, the notices do not extend it (%lld ms)", dt);
    CHECK(strstr(one_value(c, "SELECT 42", v, sizeof v), "connection closed") != NULL,
          "trickle: later calls fail with connection closed [%s]", v);
    smartwire_close(c);
    /* (#264) The third cancel goes out just before the library closes. */
    CHECK(fake_stop("CANCEL ok") == 3,
          "trickle: the cancel was sent, once more at half the drain deadline, and once "
          "more just before the close");
    sw_drain_ms = 10000;
}

/* (F2 addendum 4) The server loses the first cancel. The library sends it
 * once more at half the drain deadline, and does not close mid-query. */
static void test_lost_cancel_is_resent(void)
{
    char v[600];
    sw_drain_ms = 1000;
    fake_ignore = 1;
    fake_start(0);
    smartwire_conn *c = open_conn();
    smartwire_set_query_timeout(c, 200);
    long long t0 = now_ms();
    one_value(c, "SLOW 5000", v, sizeof v);
    long long dt = now_ms() - t0;
    CHECK(strstr(v, "timed out after 200 ms") && strstr(v, "Query was cancelled") &&
          !strstr(v, "connection closed"),
          "lost cancel: the second cancel stops the statement and the connection stays [%s]", v);
    CHECK(dt >= 650 && dt < 1200, "lost cancel: resent at half the drain deadline (%lld ms)", dt);
    smartwire_set_query_timeout(c, 0);
    CHECK(strcmp(one_value(c, "SELECT 42", v, sizeof v), "42") == 0,
          "lost cancel: the next query returns 42 (%s)", v);
    smartwire_close(c);
    int ok = fake_stop("CANCEL ok");
    CHECK(ok == 1, "lost cancel: one ignored and one obeyed CancelRequest (%d obeyed)", ok);
    fake_ignore = 0;
    sw_drain_ms = 10000;
}

typedef struct { smartwire_conn *c; int delay_ms; int rc; char err[256]; } cancel_arg;

static void *cancel_thread(void *p)
{
    cancel_arg *a = p;
    sleep_ms(a->delay_ms);
    a->rc = smartwire_cancel(a->c, a->err, sizeof a->err);
    return NULL;
}

static void test_cancel_from_thread(void)
{
    char v[600];
    fake_start(0);
    smartwire_conn *c = open_conn();
    cancel_arg a = { c, 200, -9, "" };
    pthread_t t;
    pthread_create(&t, NULL, cancel_thread, &a);
    long long t0 = now_ms();
    one_value(c, "SLOW 3000", v, sizeof v);
    long long dt = now_ms() - t0;
    pthread_join(t, NULL);
    CHECK(a.rc == 0, "smartwire_cancel from a second thread returns 0 (%d %s)", a.rc, a.err);
    CHECK(strstr(v, "cancelled") && dt < 1500 && !strstr(v, "connection closed"),
          "the cancelled call fails after %lld ms and keeps the connection [%s]", dt, v);
    CHECK(strcmp(one_value(c, "SELECT 42", v, sizeof v), "42") == 0,
          "after smartwire_cancel the next query returns 42 (%s)", v);
    char err[256] = "";
    CHECK(smartwire_cancel(c, err, sizeof err) == 1, "smartwire_cancel with no statement running sends nothing (1)");
    CHECK(smartwire_cancel(NULL, err, sizeof err) == -1, "smartwire_cancel(NULL) fails: %s", err);
    smartwire_close(c);
    CHECK(fake_stop("CANCEL ok") == 1, "smartwire_cancel: one CancelRequest with the login key");
}

/* (F2 addendum 3) smartwire_cancel() in a second thread fires just as the
 * statement ends by itself, and the fake applies a cancel 300 ms late. The
 * next statement must still return its own answer, at every offset. A cancel
 * in the idle time sends nothing (rc 1). */
static void test_two_thread_late_cancel(void)
{
    static const int offsets[] = { 150, 185, 195, 200, 205, 215, 250 };
    fake_start(300);
    smartwire_conn *c = open_conn();
    int good = 0, n = (int)(sizeof offsets / sizeof offsets[0]);
    char v[600], first[600];
    for (int i = 0; i < n; i++) {
        cancel_arg a = { c, offsets[i], -9, "" };
        pthread_t t;
        pthread_create(&t, NULL, cancel_thread, &a);
        one_value(c, "SLOW 200 7", first, sizeof first);
        /* A gap of 100 ms, so every offset names the FIRST statement or the
         * idle time after it (smartwire_cancel then sends nothing). Without
         * the wait at the end of the call, a cancel sent at 195 ms and
         * applied at 495 ms would still stop the second statement. */
        sleep_ms(100);
        one_value(c, "SLOW 400 43", v, sizeof v);
        pthread_join(t, NULL);
        int ok = strcmp(v, "43") == 0 &&
                 (strcmp(first, "7") == 0 || strstr(first, "Query was cancelled") != NULL);
        if (!ok) fprintf(stderr, "  offset %d ms: first [%s] next [%s] cancel rc %d\n",
                         offsets[i], first, v, a.rc);
        good += ok;
    }
    CHECK(good == n, "two threads, late cancel: the next statement returns its own answer "
          "at %d of %d offsets", good, n);
    smartwire_close(c);
    fake_stop(NULL);
}

int main(void)
{
    signal(SIGPIPE, SIG_IGN);
    test_timeout_cancels_and_drains();
    test_accept_aborted_answer();
    test_cancel_in_callers_transaction();
    test_late_cancel();
    test_trickle_closes_at_deadline();
    test_lost_cancel_is_resent();
    test_cancel_from_thread();
    test_two_thread_late_cancel();
    if (failures) { fprintf(stderr, "cancel_test: %d FAILED\n", failures); return 1; }
    printf("cancel_test: all ok\n");
    return 0;
}
