/*
 * Regression test for #287 (rules kept by #292): the library must never
 * close its socket under a statement that the server may still run, without
 * a CancelRequest first. NPS 7.2 restarts the whole system when a client
 * closes its socket under a running statement (#188).
 *
 * Since #292 a failed load sends the fixed 12-byte ERROR frame and reads the
 * server's answer in the statement loop. When that answer does not come
 * (silence, a server that never ends, a server that closes), or the write of
 * the frame fails, the cancel goes out BEFORE the close.
 *
 * Unity build (#include the .c), no TLS. The main socket is a socketpair
 * (the test holds the server end). A thread on a loopback TCP listener plays
 * the cancel port: when a CancelRequest arrives, it records whether the
 * client had already closed the main socket.
 *
 * Cases:
 *   1. the server stays silent after the ERROR frame: cancel, then close;
 *   2. the write of the ERROR frame fails: cancel, then close;
 *   3. the server closes after the ERROR frame: cancel, then close;
 *   4. the server sends with no pause and never ends the statement, so
 *      every read finds data: the same (only the deadline check before each
 *      read ends this wait).
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

#include <arpa/inet.h>
#include <assert.h>
#include <pthread.h>
#include <signal.h>

#define FAKE_PID 4287
#define FAKE_KEY 0x28700287

static int failures;
#define CHECK(cond, ...) do { if (cond) { printf("ok   "); printf(__VA_ARGS__); printf("\n"); } \
    else { failures++; fprintf(stderr, "FAIL "); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

static smartwire_conn C;
static int g_fd;                               /* server end of the main socket */
static int lfd;                                /* cancel listener */
static struct sockaddr_in laddr;

static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static int cancels, cancel_ok, closed_before_cancel;

/* 1 when the client has closed its end of the main socket. */
static int client_closed(int fd)
{
    char b;
    ssize_t r = recv(fd, &b, 1, MSG_PEEK | MSG_DONTWAIT);
    return r == 0 || (r < 0 && errno != EAGAIN && errno != EWOULDBLOCK);
}

static void *cancel_port(void *arg)
{
    (void)arg;
    for (;;) {
        int fd = accept(lfd, NULL, NULL);
        if (fd < 0) return NULL;
        unsigned char b[16]; size_t got = 0;
        while (got < sizeof b) {
            ssize_t r = read(fd, b + got, sizeof b - got);
            if (r <= 0) break;
            got += (size_t)r;
        }
        /* Look at the main socket BEFORE the cancel socket closes: the
         * client may close its main socket only after this close. The test
         * drained the main socket, so only an EOF can wait in it. */
        int was_closed = client_closed(g_fd);
        pthread_mutex_lock(&mu);
        cancels++;
        cancel_ok = got == 16 && be32(b) == 16 && be32(b + 4) == 80877102 &&
                    (uint32_t)be32(b + 8) == FAKE_PID && (uint32_t)be32(b + 12) == FAKE_KEY;
        closed_before_cancel = was_closed;
        pthread_mutex_unlock(&mu);
        close(fd);
    }
}

static void begin(void)
{
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    free(C.local_data_dir);
    memset(&C, 0, sizeof C);
    C.fd = sv[0];
    g_fd = sv[1];
    C.have_key = 1;
    C.be_pid = FAKE_PID;
    C.be_key = (uint32_t)FAKE_KEY;
    memcpy(&C.peer, &laddr, sizeof laddr);
    C.peerlen = sizeof laddr;
    pthread_mutex_lock(&mu);
    cancels = cancel_ok = closed_before_cancel = 0;
    pthread_mutex_unlock(&mu);
}

static void srv_write(const void *p, size_t n) { assert(write(g_fd, p, n) == (ssize_t)n); }

/* The server of a load statement: read the query, send the 'l' request for a
 * file that does not exist, read the client version and the 12-byte frame.
 * Then: mode 0 stays silent; mode 1 closes; mode 2 floods 'N' notices. */
static int srv_mode;
static volatile int stop_srv;
static int rd_all(int fd, void *b, size_t n)
{
    while (n) { ssize_t r = read(fd, b, n); if (r <= 0) return -1; b = (char *)b + r; n -= (size_t)r; }
    return 0;
}
/* #889: the "missing" path lives in a fresh temporary directory, so no other
 * process on a shared host can have created it. */
static char g_tmpdir[64], g_missing[128];
static void rm_tmpdir(void) { rmdir(g_tmpdir); }
static void make_missing(void)
{
    snprintf(g_tmpdir, sizeof g_tmpdir, "/tmp/sw%s_XXXXXX", "287");
    if (!mkdtemp(g_tmpdir)) { perror("mkdtemp"); exit(2); }
    snprintf(g_missing, sizeof g_missing, "%s/missing.dat", g_tmpdir);
    atexit(rm_tmpdir);
}

static void *server(void *arg)
{
    (void)arg;
    unsigned char h[5], ch;
    if (rd_all(g_fd, h, 5)) return NULL;
    do { if (rd_all(g_fd, &ch, 1)) return NULL; } while (ch);
    unsigned char l[5] = { 'l', 0xFF, 0xFF, 0xFF, 0xFF }, z4[4] = {0}, blk[4] = { 0, 0, 0x10, 0 };
    const char *name = g_missing;
    srv_write(l, 5); srv_write(z4, 4); srv_write(name, strlen(name) + 1);
    srv_write(z4, 4); srv_write(z4, 4); srv_write(blk, 4);
    unsigned char rest[16];
    if (rd_all(g_fd, rest, 16)) return NULL;       /* client version + 12-byte frame */
    if (srv_mode == 1) { shutdown(g_fd, SHUT_WR); return NULL; }
    if (srv_mode == 2) {
        /* 'N' notice frames, with no pause */
        unsigned char n[9 + 2] = { 'N', 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 2, 'n', 0 };
        while (!stop_srv && send(g_fd, n, sizeof n, MSG_NOSIGNAL) > 0) {}
    }
    return NULL;                                   /* mode 0: silent */
}

static void run_case(const char *name, int fail_write, int mode, int want_cancel)
{
    srv_mode = mode; stop_srv = 0;
    begin();
    fcntl(C.fd, F_SETFL, fcntl(C.fd, F_GETFL, 0) | O_NONBLOCK);   /* as the library sets it */
    C.in_tx = 1; C.tx_failed = fail_write;   /* (#307 N4) a close must reset these */
    pthread_t st;
    long long t0 = sw_now_ms();
    int rc;
    if (fail_write) {
        /* The next raw_write (the ERROR frame) fails as on a dead socket. */
        sw_test_fail_write = 1;
        nz_set_err(&C, "load: cannot open x: No such file or directory");
        rc = ext_load_error(&C);
    } else {
        assert(pthread_create(&st, NULL, server, NULL) == 0);
        rc = smartwire_query(&C, "INSERT INTO t SELECT * FROM EXTERNAL 'x'") ? 0 : -1;
    }
    long long ms = sw_now_ms() - t0;
    stop_srv = 1;
    if (!fail_write) pthread_join(st, NULL);
    /* give a cancel that went out a moment to be logged */
    struct timespec ts = {0, 100 * 1000000L};
    nanosleep(&ts, NULL);
    pthread_mutex_lock(&mu);
    int nc = cancels, ok = cancel_ok, before = closed_before_cancel;
    pthread_mutex_unlock(&mu);

    CHECK(rc == -1, "%s: the load fails (rc=%d)", name, rc);
    CHECK(C.closed && C.fd == -1, "%s: the connection is closed", name);
    CHECK(client_closed(g_fd), "%s: the client socket is closed", name);
    CHECK(!C.in_tx && !C.tx_failed, "%s: the transaction flags are reset", name);
    CHECK(strstr(C.err, "; connection closed") != NULL &&
          strstr(C.err, "; connection closed; connection closed") == NULL,
          "%s: the error says once that the connection closed: [%s]", name, C.err);
    CHECK(strstr(C.err, "No such file") != NULL, "%s: the file error stays: [%s]", name, C.err);
    if (want_cancel) {
        CHECK(nc >= 1 && ok, "%s: a valid CancelRequest went out (count %d, valid %d)", name, nc, ok);
        CHECK(nc >= 1 && !before, "%s: the cancel came BEFORE the close of the main socket", name);
    }
    if (!fail_write)
        CHECK(ms < 3 * sw_drain_ms, "%s: one bounded wait (%lld ms, drain deadline %d ms)",
              name, ms, sw_drain_ms);
    close(g_fd);
}

/* (#287 review) The deadline is checked BEFORE each read. Data waits in
 * the socket and the deadline has passed: sw_read_until must return -1 and
 * read nothing. Without the check it returns the data, and a server that
 * always has data ready holds a caller loop for ever. The trickle and
 * flood cases do not prove this on a fast host: poll() reaches the
 * deadline whenever the socket runs empty. */
static void deadline_before_read(void)
{
    begin();
    srv_write("0123456789", 10);
    unsigned char b[4];
    ssize_t r = sw_read_until(&C, b, sizeof b, sw_now_ms() - 1);
    char rest[16];
    ssize_t left = recv(C.fd, rest, sizeof rest, MSG_DONTWAIT);
    CHECK(r == -1, "deadline passed, data ready: sw_read_until returns -1 (got %zd)", r);
    CHECK(left == 10, "deadline passed: no byte was read (%zd left)", left);
    close(C.fd); close(g_fd);
}

/* A wait with no end fails the test instead of hanging it. */
static void on_alarm(int sig)
{
    (void)sig;
    static const char m[] = "FAIL the wait did not end: no deadline\n";
    (void)write(2, m, sizeof m - 1);
    _exit(1);
}

int main(void)
{
    make_missing();
    signal(SIGPIPE, SIG_IGN);
    signal(SIGALRM, on_alarm);
    alarm(20);
    setvbuf(stdout, NULL, _IONBF, 0);
    lfd = socket(AF_INET, SOCK_STREAM, 0);
    memset(&laddr, 0, sizeof laddr);
    laddr.sin_family = AF_INET;
    laddr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t al = sizeof laddr;
    assert(bind(lfd, (struct sockaddr *)&laddr, sizeof laddr) == 0 && listen(lfd, 8) == 0);
    assert(getsockname(lfd, (struct sockaddr *)&laddr, &al) == 0);
    pthread_t t;
    assert(pthread_create(&t, NULL, cancel_port, NULL) == 0);

    sw_drain_ms = 800;                  /* the library default is 10000 */
    deadline_before_read();
    run_case("silent server", 0, 0, 1);
    run_case("failed write", 1, 0, 1);
    run_case("server closes", 0, 1, 1);
    /* a server that keeps sending must not hold the wait */
    run_case("flooding server", 0, 2, 1);

    if (failures) { fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    printf("ext_abandon_287_test: all passed\n");
    return 0;
}
