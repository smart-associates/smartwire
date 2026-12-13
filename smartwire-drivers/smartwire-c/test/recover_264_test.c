/*
 * Regression test for #264: a connection that breaks in the middle of an
 * answer must never be closed while the server may still run the statement
 * without a cancel first. NPS 7.2 restarts the whole system when a client
 * closes its socket under a running query (#188).
 *
 * - At a message boundary (an 'x' parser abort, a whole 'K' frame that does
 *   not belong in a query answer): send the cancel, drain to 'Z', keep the
 *   connection, mark an open transaction failed.
 * - Inside a message, or when the drain fails: send the cancel, wait until
 *   the server closes the cancel socket, then close.
 * - smartwire_close() on a broken connection whose socket is still open:
 *   cancel first.
 *
 * Unity build (#include the .c), no TLS. A forked fake appliance on
 * 127.0.0.1 logs every SQL text, every CancelRequest, and every client close
 * that comes while a statement still runs ("CLOSE mid-statement"), in order.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

#include <arpa/inet.h>
#include <assert.h>
#include <pthread.h>
#include <signal.h>
#include <sys/wait.h>
#include <time.h>

#define FAKE_PID 4264
#define FAKE_KEY 0x26426400
static const char *LOG = "build/recover_264_fake.log";
static int failures;

#define CHECK(cond, ...) do { if (cond) { printf("ok   "); printf(__VA_ARGS__); printf("\n"); } \
    else { failures++; fprintf(stderr, "FAIL "); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

/* ---- fake appliance (child process, one thread per connection) ----------- */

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

/* 1 when the client has closed its end of fd (EOF waits in the socket). */
static int client_closed(int fd)
{
    char b;
    ssize_t r = recv(fd, &b, 1, MSG_PEEK | MSG_DONTWAIT);
    return r == 0 || (r < 0 && errno != EAGAIN && errno != EWOULDBLOCK);
}

/* Run for ms unless a cancel arrives. While it runs, a client close is the
 * event NPS 7.2 restarts on: log it. Returns 1 cancelled, 2 closed, 0 done. */
static int slow(int fd, int ms)
{
    pthread_mutex_lock(&mu); running = 1; cancel_flag = 0; pthread_mutex_unlock(&mu);
    int rc = 0;
    for (long long end = now_ms() + ms; now_ms() < end; ) {
        pthread_mutex_lock(&mu); int cancelled = cancel_flag; pthread_mutex_unlock(&mu);
        if (cancelled) { rc = 1; break; }
        if (client_closed(fd)) {
            /* The flag is set before the cancel socket closes: a client that
             * waited for that close and then closed came after the cancel. */
            pthread_mutex_lock(&mu); cancelled = cancel_flag; pthread_mutex_unlock(&mu);
            if (cancelled) { rc = 1; break; }
            dprintf(logfd, "CLOSE mid-statement\n"); rc = 2; break;
        }
        sleep_ms(5);
    }
    pthread_mutex_lock(&mu); running = 0; cancel_flag = 0; pthread_mutex_unlock(&mu);
    return rc;
}

static void serve_cancel(int fd, const unsigned char *h)
{
    unsigned char b[12];
    if (rd(fd, b, 12)) { dprintf(logfd, "CANCEL short\n"); return; }
    uint32_t code = be32(b), pid = be32(b + 4), key = be32(b + 8);
    int ok = be32(h) == 16 && code == 80877102 && pid == FAKE_PID && key == FAKE_KEY;
    pthread_mutex_lock(&mu);
    if (ok && running) cancel_flag = 1;
    pthread_mutex_unlock(&mu);
    dprintf(logfd, "CANCEL %s\n", ok ? "ok" : "badkey");
}

/* The tail of a cancelled statement: what NPS sends after a cancel. */
static int cancelled_tail(int fd, int how)
{
    if (how == 2) return -1;                         /* the client closed */
    return frame_s(fd, 'E', how == 1 ? "ERROR:  Query was cancelled.\n"
                                     : "ERROR:  External table aborted\n");
}

static void serve_main(int fd, const unsigned char *h)
{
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
        if (rd(fd, q, 5)) { dprintf(logfd, "MAIN EOF\n"); return; }
        for (;;) {
            if (rd(fd, sql + n, 1)) { dprintf(logfd, "MAIN EOF\n"); return; }
            if (!sql[n] || n == sizeof sql - 2) break;
            n++;
        }
        sql[n] = 0;
        dprintf(logfd, "SQL %s\n", sql);
        if (strcmp(sql, "XABORT") == 0) {
            /* 'x' + marker + 4 bytes: the parser abort, read whole */
            unsigned char x[9] = { 'x', 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0 };
            /* (B2) The server ends the statement itself: 'E', 'Z'. No cancel. */
            if (wr(fd, x, 9) || frame_s(fd, 'E', "ERROR:  External table aborted\n")) return;
        } else if (strcmp(sql, "KFRAME") == 0) {
            /* a whole frame of a type that has no place in a query answer */
            if (frame(fd, 'K', k, 8) || cancelled_tail(fd, slow(fd, 3000))) return;
        } else if (strcmp(sql, "GARBAGE") == 0) {
            /* an unknown type: its frame is unknown, the position is lost */
            unsigned char g[8] = { '!', 0xFF, 0xFF, 0xFF, 0xFF, 1, 2, 3 };
            if (wr(fd, g, 8) || cancelled_tail(fd, slow(fd, 3000))) return;
        } else if (strcmp(sql, "XTRICKLE") == 0) {
            /* 'x', then a statement that ignores every cancel and never
             * reaches 'Z': the drain must fail, and the close comes last */
            unsigned char x[9] = { 'x', 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0 };
            if (wr(fd, x, 9)) return;
            for (;;) {
                if (client_closed(fd)) { dprintf(logfd, "CLOSE mid-statement\n"); return; }
                if (frame_s(fd, 'N', "NOTICE:  tick\n")) return;
                sleep_ms(50);
            }
        } else if (strcmp(sql, "REFUSEX") == 0) {
            /* (review S1) an unload to a path outside local_data_dir (the
             * library records a refusal and acks), then an 'x' abort */
            static const char path[] = "/etc/sw264_refused.dat";
            unsigned char u[5 + 26 + 4 + sizeof path] = { 'u', 0xFF, 0xFF, 0xFF, 0xFF };
            put_i32(u + 31, (uint32_t)(sizeof path - 1));
            memcpy(u + 35, path, sizeof path - 1);
            unsigned char ack[4];
            unsigned char x[9] = { 'x', 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0 };
            if (wr(fd, u, 35 + sizeof path - 1) || rd(fd, ack, 4) || wr(fd, x, 9) ||
                frame_s(fd, 'E', "ERROR:  External table aborted\n")) return;
        } else if (strcmp(sql, "LONGNAME") == 0) {
            /* (review S2) a load request whose file name has no end */
            static unsigned char l[9 + 65537];
            memset(l, 'a', sizeof l);
            l[0] = 'l'; memset(l + 1, 0xFF, 4); memset(l + 5, 0, 4);
            if (wr(fd, l, sizeof l) || cancelled_tail(fd, slow(fd, 3000))) return;
        } else if (strncmp(sql, "SLOW ", 5) == 0) {
            int how = slow(fd, atoi(sql + 5));
            if (how == 2) return;
            if (how == 1 ? frame_s(fd, 'E', "ERROR:  Query was cancelled.\n") : select_val(fd, "1"))
                return;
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
        if (be32(h) == 16) serve_cancel(fd, h);
        else { serve_main(fd, h); dprintf(logfd, "MAIN END\n"); }
    }
    close(fd);
    return NULL;
}

static pid_t fake_pid;
static int fake_port;
static char fake_log[16384];

static void fake_start(void)
{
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

/* Stop the fake (after a short wait, so it can log the last close) and
 * keep its log in fake_log. */
static void fake_stop(void)
{
    sleep_ms(150);
    int st;
    kill(fake_pid, SIGKILL);
    waitpid(fake_pid, &st, 0);
    FILE *f = fopen(LOG, "r");
    size_t n = f ? fread(fake_log, 1, sizeof fake_log - 1, f) : 0;
    fake_log[n] = 0;
    if (f) fclose(f);
}

static int log_count(const char *needle)
{
    int count = 0;
    for (const char *p = fake_log; (p = strstr(p, needle)); p++) count++;
    return count;
}

/* Offset of the first (or last) needle in the log, -1 when absent. */
static long log_pos(const char *needle, int last)
{
    long pos = -1;
    for (const char *p = fake_log; (p = strstr(p, needle)); p++) {
        pos = p - fake_log;
        if (!last) break;
    }
    return pos;
}

static smartwire_conn *open_conn(void)
{
    char err[256] = "";
    smartwire_conn *c = smartwire_connect("127.0.0.1", fake_port, "DB", "u264", "pw", 0,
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

/* A boundary failure: cancel, drain to 'Z', keep the connection. */
static void boundary_case(const char *sql, const char *want)
{
    char v[600];
    fake_start();
    smartwire_conn *c = open_conn();
    long long t0 = now_ms();
    one_value(c, sql, v, sizeof v);
    long long dt = now_ms() - t0;
    CHECK(strstr(v, want) && !strstr(v, "connection closed"),
          "%s: the statement fails and the connection stays open [%s]", sql, v);
    CHECK(strstr(v, "Query was cancelled") != NULL,
          "%s: the error keeps the server's answer to the cancel [%s]", sql, v);
    CHECK(dt < 2000, "%s: the cancel ended the statement (%lld ms, not 3000)", sql, dt);
    CHECK(strcmp(one_value(c, "SELECT 42", v, sizeof v), "42") == 0,
          "%s: the next query returns its own answer (%s)", sql, v);
    smartwire_close(c);
    fake_stop();
    CHECK(log_count("CANCEL ok") == 1, "%s: one CancelRequest with the login key", sql);
    CHECK(log_count("CLOSE mid-statement") == 0, "%s: no close while the statement ran", sql);
}

/* (B2) 'x', 'E', 'Z': the server ends the statement itself. The library
 * reads on to 'Z', raises the server error, sends NO cancel (a cancel after
 * the end of the answer would hit the next statement) and keeps the
 * connection. */
static void test_x_abort_ends_itself(void)
{
    char v[600];
    fake_start();
    smartwire_conn *c = open_conn();
    one_value(c, "XABORT", v, sizeof v);
    CHECK(strstr(v, "External table aborted") && !strstr(v, "connection closed"),
          "XABORT: the server error is raised and the connection stays [%s]", v);
    CHECK(strcmp(one_value(c, "SELECT 42", v, sizeof v), "42") == 0,
          "XABORT: the next query returns its own answer (%s)", v);
    smartwire_close(c);
    fake_stop();
    CHECK(log_count("CANCEL ok") == 0, "XABORT: no CancelRequest for an answer that ends by itself");
    CHECK(log_count("CLOSE mid-statement") == 0, "XABORT: no close while the statement ran");
}

static void test_x_abort_in_tx_marks_failed(void)
{
    char v[600];
    fake_start();
    smartwire_conn *c = open_conn();
    one_value(c, "BEGIN", v, sizeof v);
    one_value(c, "XABORT", v, sizeof v);
    CHECK(smartwire_transaction_status(c) == SMARTWIRE_TX_FAILED,
          "'x' in a transaction: the transaction is FAILED (status %d)",
          smartwire_transaction_status(c));
    CHECK(strcmp(one_value(c, "ROLLBACK", v, sizeof v), "(no row)") == 0 &&
          smartwire_transaction_status(c) == SMARTWIRE_TX_IDLE,
          "'x' in a transaction: the caller's ROLLBACK ends it (%s)", v);
    smartwire_close(c);
    fake_stop();
    CHECK(log_count("CLOSE mid-statement") == 0, "'x' in a transaction: no close mid-statement");
}

/* Inside a message: cancel, wait for the cancel socket, then close. */
static void test_garbage_cancels_before_close(void)
{
    char v[600];
    fake_start();
    smartwire_conn *c = open_conn();
    one_value(c, "GARBAGE", v, sizeof v);
    CHECK(strstr(v, "unexpected message type 0x21") && strstr(v, "connection closed"),
          "unknown frame: the call fails and closes [%s]", v);
    CHECK(strstr(one_value(c, "SELECT 42", v, sizeof v), "connection closed") != NULL,
          "unknown frame: later calls fail with connection closed [%s]", v);
    fake_stop();                                   /* BEFORE smartwire_close */
    smartwire_close(c);
    CHECK(log_count("CANCEL ok") == 1, "unknown frame: the cancel was sent (%d)", log_count("CANCEL ok"));
    CHECK(log_count("CLOSE mid-statement") == 0, "unknown frame: no close while the statement ran");
    CHECK(log_count("MAIN END") == 1 && log_pos("CANCEL ok", 0) < log_pos("MAIN END", 0),
          "unknown frame: the library closed its socket itself, after the cancel [%s]", fake_log);
}

/* The drain fails (no 'Z' within the deadline): the close is the last
 * resort, and a cancel goes out just before it. */
static void test_drain_fails_cancel_then_close(void)
{
    char v[600];
    sw_drain_ms = 700;
    fake_start();
    smartwire_conn *c = open_conn();
    long long t0 = now_ms();
    one_value(c, "XTRICKLE", v, sizeof v);
    long long dt = now_ms() - t0;
    CHECK(strstr(v, "did not end the statement") && strstr(v, "connection closed"),
          "drain fails: the call fails and closes [%s]", v);
    CHECK(dt >= 650 && dt < 2500, "drain fails: one drain deadline (%lld ms)", dt);
    fake_stop();                                   /* BEFORE smartwire_close */
    smartwire_close(c);
    int n = log_count("CANCEL ok");
    CHECK(n == 2, "drain fails: cancel at half the deadline, cancel before the close (%d)", n);
    CHECK(log_count("CLOSE mid-statement") == 1 &&
          log_pos("CANCEL ok", 1) < log_pos("CLOSE mid-statement", 0),
          "drain fails: the last cancel came before the close [%s]", fake_log);
    sw_drain_ms = 10000;
}

/* smartwire_close() on a connection that is marked broken while its socket
 * is still open and a statement may run: cancel first. */
static void test_close_of_broken_conn_cancels_first(void)
{
    fake_start();
    smartwire_conn *c = open_conn();
    static const char sql[] = "SLOW 3000";
    unsigned char m[5 + sizeof sql];
    m[0] = 'P'; memset(m + 1, 0xFF, 4); memcpy(m + 5, sql, sizeof sql);
    assert(raw_write(c, m, sizeof m) == 0);        /* the statement runs */
    sleep_ms(100);
    c->closed = 1;                                 /* broken, socket still open */
    smartwire_close(c);
    fake_stop();
    CHECK(log_count("CANCEL ok") == 1, "close of a broken connection: the cancel was sent first");
    CHECK(log_count("CLOSE mid-statement") == 0,
          "close of a broken connection: no close while the statement ran [%s]", fake_log);
}

/* (review S1) A refusal and an 'x' in one statement: the recovery reports
 * the refusal with this statement and clears it, so the NEXT call returns
 * its own answer, never the old refusal. */
static void test_refusal_then_x_does_not_leak(void)
{
    char v[600], err[256] = "";
    fake_start();
    smartwire_opts o = {0};
    o.host = "127.0.0.1"; o.port = fake_port; o.database = "DB";
    o.user = "u264"; o.password = "pw"; o.local_data_dir = "build";
    smartwire_conn *c = smartwire_connect_opts(&o, err, sizeof err);
    if (!c) fprintf(stderr, "connect: %s\n", err);
    assert(c);
    one_value(c, "REFUSEX", v, sizeof v);
    CHECK(strstr(v, "External table aborted") && strstr(v, "also:") && !strstr(v, "connection closed"),
          "refusal + 'x': one error names both, the connection stays [%s]", v);
    CHECK(strcmp(one_value(c, "SELECT 42", v, sizeof v), "42") == 0,
          "refusal + 'x': the next query returns its own answer, not the old refusal (%s)", v);
    CHECK(strcmp(one_value(c, "SELECT 43", v, sizeof v), "43") == 0,
          "refusal + 'x': and the one after it (%s)", v);
    smartwire_close(c);
    fake_stop();
    CHECK(log_count("CLOSE mid-statement") == 0, "refusal + 'x': no close mid-statement");
}

/* (review S2) A file name longer than 64 KiB: cancel, then close. */
static void test_long_name_cancels_before_close(void)
{
    char v[600];
    fake_start();
    smartwire_conn *c = open_conn();
    one_value(c, "LONGNAME", v, sizeof v);
    CHECK(strstr(v, "longer than 65536") && strstr(v, "connection closed"),
          "long name: the call fails and closes [%s]", v);
    fake_stop();                                   /* BEFORE smartwire_close */
    smartwire_close(c);
    CHECK(log_count("CANCEL ok") == 1 && log_count("CLOSE mid-statement") == 0 &&
          log_count("MAIN END") == 1 && log_pos("CANCEL ok", 0) < log_pos("MAIN END", 0),
          "long name: the cancel came before the close [%s]", fake_log);
}

/* (review S4) A write that fails (a dead socket) while the server may run a
 * statement: cancel, then close; a COMMIT reports outcome unknown (08007). */
static void test_write_failure_cancels_before_close(void)
{
    fake_start();
    smartwire_conn *c = open_conn();
    static const char sql[] = "SLOW 3000";
    unsigned char m[5 + sizeof sql];
    m[0] = 'P'; memset(m + 1, 0xFF, 4); memcpy(m + 5, sql, sizeof sql);
    assert(raw_write(c, m, sizeof m) == 0);        /* a statement runs */
    sleep_ms(100);
    sw_test_fail_write = 1;                        /* the next write fails */
    smartwire_result *r = smartwire_query(c, "COMMIT");
    const char *e = smartwire_error(c);
    CHECK(!r && strncmp(e, "commit outcome unknown", 22) == 0 && strstr(e, "SQLSTATE 08007") &&
          strstr(e, "injected") && strstr(e, "connection closed") && !strstr(e, "rolled back"),
          "write failure on COMMIT: outcome unknown, closed [%s]", e);
    fake_stop();                                   /* BEFORE smartwire_close */
    smartwire_close(c);
    CHECK(log_count("CANCEL ok") == 1 && log_count("CLOSE mid-statement") == 0 &&
          log_count("MAIN END") == 1 && log_pos("CANCEL ok", 0) < log_pos("MAIN END", 0),
          "write failure: the cancel came before the close [%s]", fake_log);
}

int main(void)
{
    signal(SIGPIPE, SIG_IGN);
    test_x_abort_ends_itself();
    boundary_case("KFRAME", "unexpected message type 0x4b");
    test_x_abort_in_tx_marks_failed();
    test_garbage_cancels_before_close();
    test_drain_fails_cancel_then_close();
    test_close_of_broken_conn_cancels_first();
    test_refusal_then_x_does_not_leak();
    test_long_name_cancels_before_close();
    test_write_failure_cancels_before_close();
    if (failures) { fprintf(stderr, "recover_264_test: %d FAILED\n", failures); return 1; }
    printf("recover_264_test: all ok\n");
    return 0;
}
