/*
 * Regression test for #1065 (docs/session-settings.md 9.10.1): no cancel
 * after the complete answer.
 *
 * A CancelRequest that reaches NPS after the 'Z' of a statement, while the
 * session is idle in a transaction, aborts that transaction, and the server
 * sends an extra 'E' and 'Z'. The library must
 *   1. HOLD a cancel while bytes of the answer are already received, and
 *      send it only at a probe miss, the byte bound, the read-time bound or
 *      the wall-clock bound;
 *   2. send nothing when the reader reads the 'Z' first;
 *   3. read a late 'E' and its 'Z' at the end of the call, before the next
 *      statement, or as the first message of the next answer, fail the
 *      transaction, and report a COMMIT as rolled back (40000);
 *   4. never drop a held cancel when a drain ends early.
 *
 * Unity build (#include the .c), no TLS. A forked fake appliance on
 * 127.0.0.1 behaves like NPS 11.2: a valid cancel that arrives while no
 * statement runs and a transaction is open aborts the transaction and sends
 * 'E' "Query was cancelled." and 'Z' on the session socket.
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
static const char *LOG = "build/late_cancel_1065_fake.log";
static int failures;

#define CHECK(cond, ...) do { if (cond) { printf("ok   "); printf(__VA_ARGS__); printf("\n"); } \
    else { failures++; fprintf(stderr, "FAIL "); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

/* ---- fake appliance (child process, one thread per connection) ----------- */

static int late_delay_ms;            /* the late 'E' comes this long after the cancel socket closed */
static int late_on_next;             /* the late 'E' comes just before the next answer */
static int commit_quiet;             /* COMMIT of an aborted transaction: tag COMMIT, no notice */
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static int running, cancel_flag, in_tx, aborted, pending_late, main_fd = -1;
static int logfd;

static void sleep_ms(int ms)
{
    struct timespec ts = { ms / 1000, (long)(ms % 1000) * 1000000L };
    nanosleep(&ts, NULL);
}

static long long now_ms(void) { return sw_now_ms(); }

static int rd(int fd, void *buf, size_t n)
{
    while (n) {
        ssize_t r = read(fd, buf, n);
        if (r <= 0) return -1;
        buf = (char *)buf + r; n -= (size_t)r;
    }
    return 0;
}

static int wr(int fd, const void *buf, size_t n)
{
    while (n) {
        ssize_t w = send(fd, buf, n, MSG_NOSIGNAL);
        if (w <= 0) return -1;
        buf = (const char *)buf + w; n -= (size_t)w;
    }
    return 0;
}

/* One answer is built in a buffer and sent in ONE write, so the client gets
 * the complete answer at once. */
typedef struct { unsigned char b[65536]; size_t n; } obuf;

static void o_frame(obuf *o, char type, const void *body, size_t n)
{
    unsigned char h[9] = { (unsigned char)type, 0xFF, 0xFF, 0xFF, 0xFF,
                           (unsigned char)(n >> 24), (unsigned char)(n >> 16),
                           (unsigned char)(n >> 8), (unsigned char)n };
    assert(o->n + 9 + n <= sizeof o->b);
    memcpy(o->b + o->n, h, 9); o->n += 9;
    if (n) { memcpy(o->b + o->n, body, n); o->n += n; }
}
static void o_str(obuf *o, char type, const char *s) { o_frame(o, type, s, strlen(s) + 1); }
static void o_ready(obuf *o) { o_frame(o, 'Z', NULL, 0); }
static void o_rowdesc(obuf *o)
{
    unsigned char t[32]; size_t n = 0;
    t[n++] = 0; t[n++] = 1;
    n += (size_t)sprintf((char *)t + n, "V") + 1;
    memset(t + n, 0, 11); t[n + 3] = 23; n += 11;
    o_str(o, 'P', "blank");
    o_frame(o, 'T', t, n);
}
static void o_row(obuf *o, const char *val)
{
    unsigned char d[2100]; size_t vl = strlen(val);
    d[0] = 0x80; d[1] = 0; d[2] = 0; d[3] = (unsigned char)((vl + 4) >> 8); d[4] = (unsigned char)(vl + 4);
    memcpy(d + 5, val, vl);
    o_frame(o, 'D', d, 5 + vl);
}
static int o_send(int fd, obuf *o) { int rc = wr(fd, o->b, o->n); o->n = 0; return rc; }

static void o_late(obuf *o)
{
    o_str(o, 'E', "ERROR:  Query was cancelled.\n");
    o_ready(o);
}

/* Run for ms unless a cancel arrives. Returns 1 when cancelled. */
static int slow(int ms)
{
    int cancelled = 0;
    for (long long end = now_ms() + ms; now_ms() < end; ) {
        pthread_mutex_lock(&mu); cancelled = cancel_flag; pthread_mutex_unlock(&mu);
        if (cancelled) break;
        sleep_ms(2);
    }
    return cancelled;
}

/* Returns 1 when the late answer must go out after the cancel socket closed. */
static int serve_cancel(int fd, const unsigned char *h)
{
    unsigned char b[12];
    if (rd(fd, b, 12)) { dprintf(logfd, "CANCEL short\n"); return 0; }
    uint32_t code = be32(b), pid = be32(b + 4), key = be32(b + 8);
    int ok = be32(h) == 16 && code == 80877102 && pid == FAKE_PID && key == FAKE_KEY;
    int late = 0;
    pthread_mutex_lock(&mu);
    if (ok && running) cancel_flag = 1;
    else if (ok && in_tx && !aborted) {
        /* NPS 11.2: a cancel in an idle transaction aborts it. */
        aborted = 1;
        if (late_on_next) pending_late = 1;
        else late = 1;
    }
    pthread_mutex_unlock(&mu);
    dprintf(logfd, "CANCEL %s\n", !ok ? "badkey" : late || pending_late ? "late" : "ok");
    return late;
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
    static obuf o;
    o.n = 0;
    o_frame(&o, 'K', k, 8); o_ready(&o);
    if (wr(fd, ok, 5) || o_send(fd, &o)) return;
    pthread_mutex_lock(&mu); main_fd = fd; pthread_mutex_unlock(&mu);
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
        int ms, cnt; char val[32] = "1";
        pthread_mutex_lock(&mu);
        if (pending_late) { pending_late = 0; o_late(&o); }
        int was_aborted = aborted;
        running = 1; cancel_flag = 0;
        pthread_mutex_unlock(&mu);
        if (strcmp(sql, "BEGIN") == 0) {
            pthread_mutex_lock(&mu); in_tx = 1; aborted = 0; pthread_mutex_unlock(&mu);
            o_str(&o, 'C', "BEGIN");
        } else if (strcmp(sql, "ROLLBACK") == 0) {
            pthread_mutex_lock(&mu); in_tx = 0; aborted = 0; pthread_mutex_unlock(&mu);
            o_str(&o, 'C', "ROLLBACK");
        } else if (strcmp(sql, "COMMIT") == 0) {
            pthread_mutex_lock(&mu); in_tx = 0; aborted = 0; pthread_mutex_unlock(&mu);
            if (was_aborted && !commit_quiet)
                o_str(&o, 'N', "NOTICE:  transaction is aborted, COMMIT ignored; now accepting queries\n");
            o_str(&o, 'C', "COMMIT");
        } else if (was_aborted) {
            o_str(&o, 'C', "*ABORT STATE*");
        } else if (sscanf(sql, "ROWS %d", &cnt) == 1) {
            o_rowdesc(&o);
            for (int i = 1; i <= cnt; i++) { char v[16]; sprintf(v, "%d", i); o_row(&o, v); }
            o_str(&o, 'C', "SELECT");
        } else if (strcmp(sql, "ROWSLOW") == 0) {
            /* one row now; the statement then runs until a cancel */
            o_rowdesc(&o); o_row(&o, "1");
            if (o_send(fd, &o)) return;
            if (slow(5000)) o_str(&o, 'E', "ERROR:  Query was cancelled.\n");
            else o_str(&o, 'C', "SELECT");
        } else if (strcmp(sql, "FLOOD") == 0) {
            /* rows with no pause until a cancel */
            /* 2000-byte rows: the backlog in the socket buffers is a few
             * thousand rows, so the drain after the cancel is short */
            static char big[2001];
            memset(big, 'x', 2000);
            o_rowdesc(&o);
            for (;;) {
                for (int i = 0; i < 20; i++) o_row(&o, big);
                if (o_send(fd, &o)) return;
                pthread_mutex_lock(&mu); int cf = cancel_flag; pthread_mutex_unlock(&mu);
                if (cf) break;
            }
            o_str(&o, 'E', "ERROR:  Query was cancelled.\n");
        } else if (sscanf(sql, "SLOW %d %31s", &ms, val) >= 1) {
            if (slow(ms)) o_str(&o, 'E', "ERROR:  Query was cancelled.\n");
            else { o_rowdesc(&o); o_row(&o, val); o_str(&o, 'C', "SELECT"); }
        } else if (strncmp(sql, "SELECT ", 7) == 0) {
            o_rowdesc(&o); o_row(&o, sql + 7); o_str(&o, 'C', "SELECT");
        }
        /* The statement ends and the 'Z' goes out under the lock: a cancel
         * finds the statement running, or the session idle after its 'Z'. */
        pthread_mutex_lock(&mu);
        running = 0; cancel_flag = 0;
        o_ready(&o);
        int werr = o_send(fd, &o);
        pthread_mutex_unlock(&mu);
        if (werr) return;
    }
}

static void *conn_thread(void *arg)
{
    int fd = (int)(intptr_t)arg;
    unsigned char h[4];
    int late = 0, is_main = 0;
    if (rd(fd, h, 4) == 0) {
        if (be32(h) == 16) late = serve_cancel(fd, h);    /* CancelRequest */
        else { is_main = 1; serve_main(fd, h); }
    }
    /* the server closes the cancel socket after it applied the cancel */
    close(fd);
    if (is_main) { pthread_mutex_lock(&mu); main_fd = -1; pthread_mutex_unlock(&mu); }
    if (late) {
        sleep_ms(late_delay_ms);
        static obuf lo;
        pthread_mutex_lock(&mu);
        lo.n = 0;
        o_late(&lo);
        if (main_fd >= 0) (void)o_send(main_fd, &lo);
        pthread_mutex_unlock(&mu);
    }
    return NULL;
}

static pid_t fake_pid;
static int fake_port;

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
    fflush(stdout); fflush(stderr);
    fake_pid = fork();
    assert(fake_pid >= 0);
    if (fake_pid == 0) {
        alarm(60);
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

/* How often needle is in the log of the fake, now. */
static int log_count(const char *needle)
{
    FILE *f = fopen(LOG, "r");
    static char buf[65536];
    size_t n = f ? fread(buf, 1, sizeof buf - 1, f) : 0;
    buf[n] = 0;
    if (f) fclose(f);
    int count = 0;
    for (char *p = buf; (p = strstr(p, needle)); p++) count++;
    return count;
}

static int fake_stop(const char *needle)
{
    int st;
    kill(fake_pid, SIGKILL);
    waitpid(fake_pid, &st, 0);
    late_delay_ms = late_on_next = commit_quiet = 0;
    return needle ? log_count(needle) : 0;
}

static smartwire_conn *open_conn(void)
{
    char err[256] = "";
    smartwire_conn *c = smartwire_connect("127.0.0.1", fake_port, "DB", "u1065", "pw", 0,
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

static void reset_bounds(void)
{
    sw_late_probe_ms = 5;
    sw_late_max_bytes = 8LL * 1024 * 1024;
    sw_late_read_ms = 1000;
    sw_late_cap_ms = 30000;
    sw_late_wait_ms = 500;
}

/* ---- the cases ------------------------------------------------------------ */

/* smartwire_cancel() while the complete answer is in the socket buffer, not
 * parsed yet: the cancel is held, the reader reads the 'Z', nothing is sent. */
static void test_cancel_held_then_void(void)
{
    char v[600];
    fake_start();
    smartwire_conn *c = open_conn();
    CHECK(smartwire_begin(c) == 0, "void: BEGIN");
    smartwire_stream *s = smartwire_stream_open(c, "ROWS 3");
    assert(s);
    sleep_ms(150);                                  /* the whole answer is here */
    char err[256] = "";
    CHECK(smartwire_cancel(c, err, sizeof err) == 0, "void: smartwire_cancel returns 0 (held) %s", err);
    CHECK(c->held == 1, "void: the cancel is held, not sent");
    CHECK(log_count("CANCEL") == 0, "void: no CancelRequest reached the server");
    int rows = 0, rc;
    while ((rc = smartwire_stream_next(s)) == 1) rows++;
    CHECK(rc == 0 && rows == 3, "void: the stream gives its 3 rows and ends with 0 (rc %d, %d rows) [%s]",
          rc, rows, smartwire_error(c));
    CHECK(c->held == 0 && atomic_load(&c->held_flag) == 0, "void: the 'Z' made the held cancel void");
    smartwire_stream_close(s);
    CHECK(smartwire_transaction_status(c) == SMARTWIRE_TX_ACTIVE, "void: the transaction is still ACTIVE");
    CHECK(strcmp(one_value(c, "SELECT 42", v, sizeof v), "42") == 0, "void: the next query returns 42 (%s)", v);
    CHECK(smartwire_commit(c) == 0, "void: COMMIT works [%s]", smartwire_error(c));
    smartwire_close(c);
    CHECK(fake_stop("CANCEL") == 0, "void: no CancelRequest at all");
}

/* The query timeout passes while the complete answer is buffered. */
static void test_timeout_held_then_void(void)
{
    fake_start();
    smartwire_conn *c = open_conn();
    smartwire_begin(c);
    smartwire_set_query_timeout(c, 60000);
    smartwire_stream *s = smartwire_stream_open(c, "ROWS 3");
    assert(s);
    sleep_ms(150);
    s->q.timeout_at = 1;                            /* the timeout has passed */
    int rows = 0, rc;
    while ((rc = smartwire_stream_next(s)) == 1) rows++;
    CHECK(s->q.tmo_fired == 1, "timeout void: the timeout fired in the reader");
    CHECK(rc == 0 && rows == 3, "timeout void: the complete answer is the result (rc %d, %d rows) [%s]",
          rc, rows, smartwire_error(c));
    smartwire_stream_close(s);
    CHECK(smartwire_commit(c) == 0, "timeout void: COMMIT works [%s]", smartwire_error(c));
    smartwire_close(c);
    CHECK(fake_stop("CANCEL") == 0, "timeout void: no CancelRequest");
}

/* A paused consumer under a timeout: the wall-clock bound sends the held
 * cancel. It crosses the complete answer, and the server aborts the
 * transaction. The end of the stream reads the late 'E'. */
static void test_paused_consumer_wall_clock(void)
{
    char v[600];
    sw_late_cap_ms = 300;
    fake_start();
    smartwire_conn *c = open_conn();
    smartwire_begin(c);
    smartwire_set_query_timeout(c, 60000);
    smartwire_stream *s = smartwire_stream_open(c, "ROWS 3");
    assert(s);
    sleep_ms(100);
    s->q.timeout_at = 1;
    s->q.timeout_ms = 50;
    CHECK(smartwire_stream_next(s) == 1, "paused: row 1");
    CHECK(c->held == 1 && c->held_timeout == 1, "paused: the timeout holds its cancel");
    sleep_ms(700);                                  /* the caller does not read */
    CHECK(log_count("CANCEL late") == 1, "paused: the watcher sent the cancel at the wall-clock bound");
    int rows = 1, rc;
    while ((rc = smartwire_stream_next(s)) == 1) rows++;
    snprintf(v, sizeof v, "%s", smartwire_error(c));
    CHECK(rc == -1 && rows == 3, "paused: the stream fails at its end (rc %d, %d rows)", rc, rows);
    CHECK(strstr(v, "timed out after 50 ms") && strstr(v, "Query was cancelled") &&
          strstr(v, "after the complete answer") && !strstr(v, "connection closed"),
          "paused: the error names the timeout and the late cancel [%s]", v);
    CHECK(strcmp(smartwire_sqlstate(c), "57014") == 0, "paused: SQLSTATE 57014 (%s)", smartwire_sqlstate(c));
    CHECK(smartwire_transaction_status(c) == SMARTWIRE_TX_FAILED, "paused: the transaction is FAILED");
    smartwire_stream_close(s);
    smartwire_set_query_timeout(c, 0);
    one_value(c, "SELECT 5", v, sizeof v);
    CHECK(strstr(v, "25P02") != NULL, "paused: the next statement is refused with 25P02 [%s]", v);
    CHECK(smartwire_commit(c) == -1 && strcmp(smartwire_sqlstate(c), "40000") == 0,
          "paused: COMMIT is rolled back, 40000 [%s]", smartwire_error(c));
    CHECK(strcmp(one_value(c, "SELECT 42", v, sizeof v), "42") == 0,
          "paused: the connection is in step: the next query returns 42 (%s)", v);
    smartwire_close(c);
    CHECK(log_count("SQL SELECT 5") == 0, "paused: the refused statement was not sent");
    CHECK(fake_stop("CANCEL") == 1, "paused: one CancelRequest");
    reset_bounds();
}

/* Bring c to the state "a cancel crossed the complete answer of a statement
 * in a transaction, and the late 'E' has not come yet". */
static void cross_cancel(smartwire_conn *c)
{
    sw_late_cap_ms = 100;
    sw_late_wait_ms = 0;
    assert(smartwire_begin(c) == 0);
    smartwire_stream *s = smartwire_stream_open(c, "ROWS 3");
    assert(s);
    sleep_ms(100);
    assert(smartwire_cancel(c, NULL, 0) == 0);      /* held */
    sleep_ms(300);                                  /* the watcher sends it */
    int rc;
    while ((rc = smartwire_stream_next(s)) == 1) {}
    CHECK(rc == 0, "cross: the stream ends with 0: its answer was complete [%s]", smartwire_error(c));
    smartwire_stream_close(s);
    CHECK(c->late_possible == 1, "cross: the library expects a late answer");
}

/* The late 'E' arrives in the idle time: the next statement reads it first. */
static void test_late_e_before_next_statement(void)
{
    char v[600];
    late_delay_ms = 300;
    fake_start();
    smartwire_conn *c = open_conn();
    cross_cancel(c);
    sleep_ms(500);                                  /* the late 'E' is in the socket */
    one_value(c, "SELECT 5", v, sizeof v);
    CHECK(strstr(v, "25P02") && strstr(v, "a cancel reached the server"),
          "idle late E: the next statement fails with 25P02 [%s]", v);
    CHECK(smartwire_transaction_status(c) == SMARTWIRE_TX_FAILED, "idle late E: the transaction is FAILED");
    CHECK(smartwire_rollback(c) == 0, "idle late E: ROLLBACK works [%s]", smartwire_error(c));
    CHECK(strcmp(one_value(c, "SELECT 6", v, sizeof v), "6") == 0,
          "idle late E: the next query returns its own answer (%s)", v);
    smartwire_close(c);
    CHECK(log_count("SQL SELECT 5") == 0, "idle late E: the refused statement was not sent");
    fake_stop(NULL);
    reset_bounds();
}

/* The late 'E' and 'Z' are the first messages of the next answer. */
static void test_late_e_first_in_next_answer(void)
{
    char v[600];
    late_on_next = 1;
    fake_start();
    smartwire_conn *c = open_conn();
    cross_cancel(c);
    one_value(c, "SELECT 5", v, sizeof v);
    CHECK(strstr(v, "25P02") && strstr(v, "a cancel reached the server"),
          "late E first: the statement fails with 25P02, not with the answer of another "
          "statement [%s]", v);
    CHECK(smartwire_transaction_status(c) == SMARTWIRE_TX_FAILED, "late E first: the transaction is FAILED");
    CHECK(smartwire_rollback(c) == 0, "late E first: ROLLBACK works [%s]", smartwire_error(c));
    CHECK(strcmp(one_value(c, "SELECT 6", v, sizeof v), "6") == 0,
          "late E first: the next query returns its own answer (%s)", v);
    CHECK(strcmp(one_value(c, "SELECT 7", v, sizeof v), "7") == 0,
          "late E first: and the one after it (%s)", v);
    smartwire_close(c);
    fake_stop(NULL);
    reset_bounds();
}

/* COMMIT after the late abort: rolled back (40000), never committed. The
 * fake answers with a plain COMMIT tag, so only the late 'E' can tell. */
static void test_commit_after_late_abort(void)
{
    char v[600];
    late_on_next = 1;
    commit_quiet = 1;
    fake_start();
    smartwire_conn *c = open_conn();
    cross_cancel(c);
    int rc = smartwire_commit(c);
    CHECK(rc == -1 && strcmp(smartwire_sqlstate(c), "40000") == 0 &&
          strstr(smartwire_error(c), "rolled back, not committed"),
          "late COMMIT: reported as rolled back, 40000 (rc %d) [%s]", rc, smartwire_error(c));
    CHECK(smartwire_transaction_status(c) == SMARTWIRE_TX_IDLE, "late COMMIT: no transaction is open");
    CHECK(strcmp(one_value(c, "SELECT 6", v, sizeof v), "6") == 0,
          "late COMMIT: the next query returns its own answer (%s)", v);
    smartwire_close(c);
    fake_stop(NULL);
    reset_bounds();
}

/* ROLLBACK after the late abort runs with no error. */
static void test_rollback_after_late_abort(void)
{
    char v[600];
    late_on_next = 1;
    fake_start();
    smartwire_conn *c = open_conn();
    cross_cancel(c);
    CHECK(smartwire_rollback(c) == 0, "late ROLLBACK: works [%s]", smartwire_error(c));
    CHECK(smartwire_transaction_status(c) == SMARTWIRE_TX_IDLE, "late ROLLBACK: no transaction is open");
    CHECK(strcmp(one_value(c, "SELECT 6", v, sizeof v), "6") == 0,
          "late ROLLBACK: the next query returns its own answer (%s)", v);
    smartwire_close(c);
    fake_stop(NULL);
    reset_bounds();
}

/* A held cancel goes out when the reader finds no byte (the probe). */
static void test_probe_miss_sends(void)
{
    char v[600];
    fake_start();
    smartwire_conn *c = open_conn();
    smartwire_stream *s = smartwire_stream_open(c, "ROWSLOW");
    assert(s);
    CHECK(smartwire_stream_next(s) == 1, "probe: row 1");
    CHECK(smartwire_cancel(c, NULL, 0) == 0 && c->held == 1, "probe: the cancel is held while nobody reads");
    sleep_ms(50);
    CHECK(log_count("CANCEL") == 0, "probe: nothing sent yet");
    long long t0 = now_ms();
    int rc = smartwire_stream_next(s);
    long long dt = now_ms() - t0;
    snprintf(v, sizeof v, "%s", smartwire_error(c));
    CHECK(rc == -1 && strstr(v, "cancelled by smartwire_cancel()") && strstr(v, "Query was cancelled") &&
          !strstr(v, "connection closed"), "probe: the statement is cancelled (rc %d) [%s]", rc, v);
    CHECK(dt < 600, "probe: after %lld ms: the probe sent it, not the 1 s read bound", dt);
    smartwire_stream_close(s);
    CHECK(strcmp(one_value(c, "SELECT 42", v, sizeof v), "42") == 0, "probe: the next query returns 42 (%s)", v);
    smartwire_close(c);
    CHECK(fake_stop("CANCEL ok") == 1, "probe: one CancelRequest");
}

/* A server that never stops sending: the byte bound, then the time bound. */
static void flood(const char *name)
{
    char v[600];
    fake_start();
    smartwire_conn *c = open_conn();
    smartwire_stream *s = smartwire_stream_open(c, "FLOOD");
    assert(s);
    CHECK(smartwire_stream_next(s) == 1, "%s: row 1", name);
    CHECK(smartwire_cancel(c, NULL, 0) == 0 && c->held == 1, "%s: the cancel is held", name);
    long long t0 = now_ms(), rows = 0;
    int rc;
    while ((rc = smartwire_stream_next(s)) == 1 && rows < 50000000) rows++;
    long long dt = now_ms() - t0;
    snprintf(v, sizeof v, "%s", smartwire_error(c));
    CHECK(rc == -1 && strstr(v, "Query was cancelled") && !strstr(v, "connection closed"),
          "%s: the bound sent the held cancel after %lld rows, %lld ms [%s]", name, rows, dt, v);
    /* Without the bound, only the 30 s wall-clock bound sends the cancel. */
    CHECK(dt < 8000, "%s: sent by this bound, long before the wall-clock bound (%lld ms)", name, dt);
    smartwire_stream_close(s);
    CHECK(strcmp(one_value(c, "SELECT 42", v, sizeof v), "42") == 0, "%s: the next query returns 42 (%s)", name, v);
    smartwire_close(c);
    CHECK(fake_stop("CANCEL ok") == 1, "%s: one CancelRequest", name);
    reset_bounds();
}

static void test_byte_bound(void)
{
    sw_late_probe_ms = 8000;        /* the probe cannot be the sender */
    sw_late_read_ms = 1000000;
    sw_late_max_bytes = 256 * 1024;
    flood("byte bound");
}

static void test_time_bound(void)
{
    sw_late_probe_ms = 8000;
    sw_late_max_bytes = 1LL << 50;
    sw_late_read_ms = 200;
    flood("time bound");
}

/* smartwire_cancel_signal() from a signal handler. */
static smartwire_conn *sig_conn;
static void on_alarm(int sig) { (void)sig; smartwire_cancel_signal(sig_conn); }

static void test_signal_cancel(void)
{
    char v[600];
    fake_start();
    smartwire_conn *c = open_conn();
    sig_conn = c;
    struct sigaction sa; memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_alarm;
    sigaction(SIGALRM, &sa, NULL);
    struct itimerval it = { {0, 0}, {0, 150000} };
    setitimer(ITIMER_REAL, &it, NULL);
    long long t0 = now_ms();
    one_value(c, "SLOW 3000", v, sizeof v);
    long long dt = now_ms() - t0;
    CHECK(strstr(v, "cancelled") && strstr(v, "Query was cancelled") && dt < 1500 &&
          !strstr(v, "connection closed"),
          "signal: the statement is cancelled after %lld ms [%s]", dt, v);
    /* A flag that is set while nothing runs must not cancel the next statement. */
    smartwire_cancel_signal(c);
    CHECK(strcmp(one_value(c, "SLOW 100 42", v, sizeof v), "42") == 0,
          "signal: a flag from the idle time does not cancel the next statement (%s)", v);
    CHECK(smartwire_cancel_signal(NULL) == -1, "signal: NULL gives -1");
    signal(SIGALRM, SIG_DFL);
    smartwire_close(c);
    CHECK(fake_stop("CANCEL ok") == 1, "signal: one CancelRequest");
}

/* A timeout whose cancel cannot be sent: a WARNING, and the statement runs
 * on to its own end (session-settings 9.9.3). */
static void test_failed_send_runs_on(void)
{
    char v[600];
    fake_start();
    smartwire_conn *c = open_conn();
    struct sockaddr_storage keep = c->peer;
    int tfd = socket(AF_INET, SOCK_STREAM, 0);      /* a port where nobody listens */
    struct sockaddr_in a; memset(&a, 0, sizeof a);
    a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t al = sizeof a;
    assert(bind(tfd, (struct sockaddr *)&a, sizeof a) == 0 &&
           getsockname(tfd, (struct sockaddr *)&a, &al) == 0);
    close(tfd);
    memcpy(&c->peer, &a, sizeof a);
    smartwire_set_query_timeout(c, 100);
    /* stderr goes to a file for this call: the WARNING must come ONCE (the
     * timeout of a run fires one time, also when its cancel was not sent) */
    const char *wfile = "build/late_cancel_1065_stderr.log";
    fflush(stderr);
    int saved = dup(2), wfd = open(wfile, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    assert(saved >= 0 && wfd >= 0);
    dup2(wfd, 2); close(wfd);
    one_value(c, "SLOW 400 7", v, sizeof v);
    fflush(stderr);
    dup2(saved, 2); close(saved);
    char wbuf[4096] = "";
    FILE *wf = fopen(wfile, "r");
    if (wf) { size_t wn = fread(wbuf, 1, sizeof wbuf - 1, wf); wbuf[wn] = 0; fclose(wf); }
    int warnings = 0;
    for (char *w = wbuf; (w = strstr(w, "WARNING")); w++) warnings++;
    CHECK(warnings == 1 && strstr(wbuf, "was not sent"),
          "failed send: one WARNING with the cause (%d) [%.200s]", warnings, wbuf);
    CHECK(strcmp(v, "7") == 0, "failed send: the statement runs on and gives its result (%s)", v);
    c->peer = keep;
    smartwire_set_query_timeout(c, 0);
    CHECK(strcmp(one_value(c, "SELECT 42", v, sizeof v), "42") == 0, "failed send: the connection is usable (%s)", v);
    smartwire_close(c);
    CHECK(fake_stop("CANCEL") == 0, "failed send: no CancelRequest reached the server");
}

/* A drain that ends before its 'Z' sends a held cancel before the close,
 * also on the path that otherwise sends no cancel (the drain timeout). */
static void test_abandon_sends_held(void)
{
    fake_start();
    smartwire_conn *c = open_conn();
    smartwire_stream *s = smartwire_stream_open(c, "ROWSLOW");
    assert(s);
    CHECK(smartwire_stream_next(s) == 1, "abandon: row 1");
    CHECK(smartwire_cancel(c, NULL, 0) == 0 && c->held == 1, "abandon: the cancel is held");
    s->q.idle_expired = 1;                          /* the drain timeout passed */
    c->q = &s->q;
    sw_abandon(c);
    c->q = NULL;
    sleep_ms(100);
    CHECK(log_count("CANCEL ok") == 1, "abandon: the held cancel went out before the close");
    CHECK(c->held == 0, "abandon: the hold is cleared");
    smartwire_stream_close(s);
    smartwire_close(c);
    fake_stop(NULL);
}

/* After the reader has read the 'Z', smartwire_cancel() sends nothing. */
static void test_cancel_after_z(void)
{
    fake_start();
    smartwire_conn *c = open_conn();
    pthread_mutex_lock(&c->cancel_mu);
    c->stmt_no = 99; c->stmt_answered = 1;          /* between the 'Z' and the end of the call */
    pthread_mutex_unlock(&c->cancel_mu);
    CHECK(smartwire_cancel(c, NULL, 0) == 1, "after Z: smartwire_cancel returns 1 and sends nothing");
    c->stmt_no = 0; c->stmt_answered = 0;
    smartwire_close(c);
    CHECK(fake_stop("CANCEL") == 0, "after Z: no CancelRequest");
}

int main(void)
{
    signal(SIGPIPE, SIG_IGN);
    setvbuf(stdout, NULL, _IOLBF, 0);
    alarm(240);                     /* a lost bound must fail the test, not hang it */
    test_cancel_held_then_void();
    test_timeout_held_then_void();
    test_paused_consumer_wall_clock();
    test_late_e_before_next_statement();
    test_late_e_first_in_next_answer();
    test_commit_after_late_abort();
    test_rollback_after_late_abort();
    test_probe_miss_sends();
    test_byte_bound();
    test_time_bound();
    test_signal_cancel();
    test_failed_send_runs_on();
    test_abandon_sends_held();
    test_cancel_after_z();
    if (failures) { fprintf(stderr, "late_cancel_1065_test: %d FAILED\n", failures); return 1; }
    printf("late_cancel_1065_test: all ok\n");
    return 0;
}
