/*
 * Regression test for #287: when a load cannot read its client file, the
 * client sends the EXTAB_ERROR frame and waits for the server to close. When
 * that wait times out, or the write fails, the load statement may still run
 * on the server. NPS 7.2 restarts the whole system when a client closes its
 * socket under a running statement (#188). So the client must send the
 * CancelRequest BEFORE it closes its socket.
 *
 * Unity build (#include the .c), no TLS. The main socket is a socketpair
 * (the test holds the server end). A thread on a loopback TCP listener plays
 * the cancel port: when a CancelRequest arrives, it records whether the
 * client had already closed the main socket.
 *
 * Cases:
 *   1. the server stays silent after the ERROR frame: cancel, then close;
 *   2. the write of the ERROR frame fails: cancel, then close;
 *   3. the server closes after the ERROR frame: close, no cancel needed;
 *   4. the server sends a byte every 100 ms and never closes: the wait
 *      still ends at its deadline, then cancel, then close;
 *   5. the server sends with no pause, so every read finds data: the
 *      same (only a deadline check before each read ends this wait).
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

/* The wire input of a load ('l' body) for a file that does not exist, so
 * ext_load_file() takes the ext_load_error() path. */
static int do_load(int server_closes)
{
    const char *path = "/nonexistent-287/missing.dat";
    unsigned char z[4] = {0}, blk[4];
    srv_write(z, 4);                               /* pad */
    srv_write(path, strlen(path) + 1);             /* NUL-terminated name */
    srv_write(z, 4);                               /* host version */
    srv_write(z, 4);                               /* format */
    put_i32(blk, 4096); srv_write(blk, 4);         /* block size */
    if (server_closes) shutdown(g_fd, SHUT_WR);    /* the server ends the session */
    return ext_load_file(&C);
}

/* Read what the client wrote (client version + ERROR frame), so that only
 * an EOF can wait in the main socket afterwards. */
static size_t drain_client(unsigned char *buf, size_t cap)
{
    size_t n = 0;
    for (;;) {
        ssize_t r = recv(g_fd, buf + n, cap - n, MSG_DONTWAIT);
        if (r <= 0) break;
        n += (size_t)r;
        if (n == cap) break;
    }
    return n;
}

/* A thread that drains the client bytes while the client waits, so the
 * peek in cancel_port sees only an EOF. */
static unsigned char wire[1024];
static size_t wire_n;
static volatile int stop_drain;
static int trickle;                 /* the server sends a byte every 100 ms */
static void *drainer(void *arg)
{
    (void)arg;
    long long next = 0;
    while (!stop_drain) {
        wire_n += drain_client(wire + wire_n, sizeof wire - wire_n);
        /* Only after the ERROR frame came: before it, a byte would be read
         * as part of the load request. */
        if (trickle && wire_n > 8 && sw_now_ms() >= next) {
            (void)send(g_fd, "x", 1, MSG_DONTWAIT | MSG_NOSIGNAL);
            next = sw_now_ms() + 100;
        }
        struct timespec ts = {0, 5 * 1000000L};
        nanosleep(&ts, NULL);
    }
    return NULL;
}

/* (#287 review) A server that sends with no pause: every read finds
 * data, so only a deadline check before each read ends the wait. A slow
 * trickle does not prove that (poll() reaches the deadline between bytes). */
static volatile int flood;
static void *flooder(void *arg)
{
    (void)arg;
    static char chunk[65536];
    memset(chunk, 'f', sizeof chunk);
    while (!stop_drain && wire_n <= 8) {
        struct timespec ts = {0, 1000000L};
        nanosleep(&ts, NULL);
    }
    while (!stop_drain && send(g_fd, chunk, sizeof chunk, MSG_NOSIGNAL) > 0) {}
    return NULL;
}

static void run_case(const char *name, int fail_write, int server_closes, int want_cancel,
                     int trickling)
{
    trickle = trickling == 1;
    flood = trickling == 2;
    begin();
    C.in_tx = 1; C.tx_failed = 1;       /* (#307 N4) a close must reset these */
    wire_n = 0; stop_drain = 0;
    pthread_t dt;
    assert(pthread_create(&dt, NULL, drainer, NULL) == 0);
    pthread_t ft;
    if (flood) assert(pthread_create(&ft, NULL, flooder, NULL) == 0);
    long long t0 = sw_now_ms();
    int rc;
    if (fail_write) {
        /* The next raw_write (the ERROR frame) fails as on a dead socket.
         * ext_load_file writes the client version first, so call
         * ext_load_error directly, as ext_load_file does after a failed
         * open. */
        sw_test_fail_write = 1;
        nz_set_err(&C, "load: cannot open x: No such file or directory");
        ext_load_error(&C, "No such file or directory", "x");
        rc = -1;
    } else {
        rc = do_load(server_closes);
    }
    long long ms = sw_now_ms() - t0;
    stop_drain = 1;
    pthread_join(dt, NULL);
    if (flood) pthread_join(ft, NULL);   /* ends on EPIPE after the client close */
    wire_n += drain_client(wire + wire_n, sizeof wire - wire_n);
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
    CHECK(strstr(C.err, "; connection closed") != NULL, "%s: the error says the connection closed: [%s]", name, C.err);
    CHECK(strstr(C.err, "No such file") != NULL, "%s: the file error stays: [%s]", name, C.err);
    if (want_cancel) {
        CHECK(nc == 1 && ok, "%s: one valid CancelRequest went out (count %d, valid %d)", name, nc, ok);
        CHECK(nc == 1 && !before, "%s: the cancel came BEFORE the close of the main socket", name);
    } else {
        CHECK(nc == 0, "%s: no cancel after the server closed itself (count %d)", name, nc);
    }
    if (!fail_write)
        CHECK(ms < sw_ext_close_ms + 500, "%s: one bounded wait (%lld ms, deadline %d ms)",
              name, ms, sw_ext_close_ms);
    if (!fail_write) {
        /* The ERROR frame itself is unchanged (#292 decides its content). */
        unsigned char want[8];
        put_i32(want, 1); put_i32(want + 4, EXTAB_ERROR);
        CHECK(wire_n >= 8 && memcmp(wire, want, 8) == 0,
              "%s: client version + EXTAB_ERROR on the wire (%zu bytes)", name, wire_n);
    }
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
    signal(SIGPIPE, SIG_IGN);
    signal(SIGALRM, on_alarm);
    alarm(20);
    lfd = socket(AF_INET, SOCK_STREAM, 0);
    memset(&laddr, 0, sizeof laddr);
    laddr.sin_family = AF_INET;
    laddr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t al = sizeof laddr;
    assert(bind(lfd, (struct sockaddr *)&laddr, sizeof laddr) == 0 && listen(lfd, 8) == 0);
    assert(getsockname(lfd, (struct sockaddr *)&laddr, &al) == 0);
    pthread_t t;
    assert(pthread_create(&t, NULL, cancel_port, NULL) == 0);

    sw_ext_close_ms = 800;              /* the library default is 5000 */
    deadline_before_read();
    run_case("silent server", 0, 0, 1, 0);
    run_case("failed write", 1, 0, 1, 0);
    run_case("server closes", 0, 1, 0, 0);
    /* a server that keeps sending bytes must not hold the wait */
    run_case("trickling server", 0, 0, 1, 1);
    run_case("flooding server", 0, 0, 1, 2);

    if (failures) { fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    printf("ext_abandon_287_test: all passed\n");
    return 0;
}
