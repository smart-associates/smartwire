/*
 * Regression test for #273: the reason of a refused login.
 *
 * NPS sends the text after a handshake 'E' in three forms (live evidence in
 * #238):
 *   bare:        text up to a NUL (a bad password);
 *   framed:      marker 0x00000000 or 0xFFFFFFFF, int32 length, text (a
 *                wrong database name, after AUTH_OK);
 *   length-only: int32 length, text.
 * The old post-login reader read the framed form as bare text and gave an
 * EMPTY reason for a wrong database. The old step reader read a length, so
 * bare text gave a garbage length and a read that blocked.
 *
 * Part A drives sw_read_handshake_error() over a socketpair: every form, no
 * read past the frame, and one bounded deadline when the server is silent.
 * Part B drives smartwire_connect(), the entry point, against a forked fake
 * appliance on loopback that stays open after its 'E' (as a real server
 * may), so a reader that waits for more bytes is caught by the time check.
 *
 * Unity build (#include the .c), no TLS.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

#include <arpa/inet.h>
#include <assert.h>
#include <signal.h>
#include <sys/wait.h>

static int failures;
#define CHECK(cond, ...) do { if (cond) { printf("ok   "); printf(__VA_ARGS__); printf("\n"); } \
    else { failures++; fprintf(stderr, "FAIL "); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

#define WRONG_DB "FATAL 1:  Database \"NOSUCH\" does not exist.\n"
#define WRONG_DB_LINE "FATAL 1:  Database \"NOSUCH\" does not exist."
#define BAD_PW "Password authentication failed for user 'testuser'"
#define DEADLINE_MS 600

/* ---- Part A: the reader --------------------------------------------------- */

static smartwire_conn C;
static int g_fd;

static void begin(void)
{
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    memset(&C, 0, sizeof C);
    C.fd = sv[0];
    g_fd = sv[1];
}

static void srv(const void *p, size_t n) { assert(write(g_fd, p, n) == (ssize_t)n); }
static void srv_i32(uint32_t v) { unsigned char b[4]; put_i32(b, v); srv(b, 4); }

/* Read the reason; then check the text, the time, and that exactly
 * `left` bytes stay unread in the socket. */
static void expect(const char *name, const char *want, int want_timeout, size_t left)
{
    char out[2048];
    long long t0 = sw_now_ms();
    sw_read_handshake_error(&C, out, sizeof out);
    long long ms = sw_now_ms() - t0;
    CHECK(strstr(out, want) != NULL, "%s: reason [%s] holds [%s]", name, out, want);
    if (want_timeout) {
        CHECK(strstr(out, "sent no more within") != NULL, "%s: the timeout is reported", name);
        CHECK(ms < DEADLINE_MS + 400, "%s: one bounded wait (%lld ms)", name, ms);
    } else {
        CHECK(ms < 200, "%s: no wait (%lld ms)", name, ms);
    }
    char rest[64];
    ssize_t n = recv(C.fd, rest, sizeof rest, MSG_DONTWAIT);
    size_t got = n > 0 ? (size_t)n : 0;
    CHECK(got == left, "%s: %zu byte(s) after the frame stay unread (want %zu)", name, got, left);
    close(C.fd); close(g_fd);
}

static void part_a(void)
{
    sw_hs_error_ms = DEADLINE_MS;            /* the library default is 5000 */

    begin();                                 /* bare text with NUL */
    srv(BAD_PW, sizeof BAD_PW); srv("XYZ", 3);
    expect("A1 bare", BAD_PW, 0, 3);

    begin();                                 /* framed, zero marker */
    srv_i32(0); srv_i32(sizeof WRONG_DB); srv(WRONG_DB, sizeof WRONG_DB); srv("XYZ", 3);
    expect("A2 framed zero marker", WRONG_DB_LINE, 0, 3);

    begin();                                 /* framed, 0xFFFFFFFF marker */
    srv_i32(0xFFFFFFFFu); srv_i32(sizeof WRONG_DB); srv(WRONG_DB, sizeof WRONG_DB); srv("XYZ", 3);
    expect("A3 framed FF marker", WRONG_DB_LINE, 0, 3);

    begin();                                 /* length-only */
    srv_i32(sizeof WRONG_DB); srv(WRONG_DB, sizeof WRONG_DB); srv("XYZ", 3);
    expect("A4 length-only", WRONG_DB_LINE, 0, 3);

    begin();                                 /* length-only, length 0, then close */
    srv_i32(0); shutdown(g_fd, SHUT_WR);
    expect("A5 length 0 then close", "the server gave no reason", 0, 0);

    begin();                                 /* nothing after 'E', then close */
    shutdown(g_fd, SHUT_WR);
    expect("A6 close at once", "the server gave no reason", 0, 0);

    begin();                                 /* bare, no NUL, then close */
    srv(BAD_PW, sizeof BAD_PW - 1); shutdown(g_fd, SHUT_WR);
    expect("A7 bare then close", BAD_PW, 0, 0);

    begin();                                 /* bare, no NUL, socket stays open */
    srv(BAD_PW, sizeof BAD_PW - 1);
    expect("A8 bare then silent", BAD_PW, 1, 0);

    begin();                                 /* marker, then silence */
    srv_i32(0);
    expect("A9 marker then silent", "the server gave no reason", 1, 0);

    begin();                                 /* framed, the text is cut short */
    srv_i32(0); srv_i32(200); srv("Database", 8);
    expect("A10 short text then silent", "Database", 1, 0);

    begin();                                 /* an absurd length */
    srv_i32(0); srv_i32(0x7FFFFFFF);
    expect("A11 length out of range", "length is out of range", 0, 0);
}

/* ---- Part B: smartwire_connect() against a fake appliance ----------------- */

enum { B_BAD_PASSWORD, B_WRONG_DB, B_BARE_AT_STEP };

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

/* One login. The socket stays open after the 'E' until the client closes:
 * a reader that waits for more bytes than the frame holds blocks. */
static void serve(int fd, int mode)
{
    unsigned char h[4], p[512];
    for (int msg = 1; ; msg++) {
        if (rd(fd, h, 4)) return;
        uint32_t total = be32(h);
        if (total < 6 || total - 4 > sizeof p || rd(fd, p, total - 4)) return;
        unsigned op = (p[0] << 8) | p[1];
        if (op == HSV2_CLIENT_DONE) break;
        if (mode == B_BARE_AT_STEP && op == HSV2_DB) {
            if (wr(fd, "EIncorrect request type", 24)) return;   /* with its NUL */
            goto wait_close;
        }
        if (wr(fd, "N", 1)) return;
    }
    if (mode == B_BAD_PASSWORD) {
        unsigned char r3[5] = { 'R', 0, 0, 0, 3 };            /* AUTH_PASSWORD */
        if (wr(fd, r3, 5) || rd(fd, h, 4)) return;
        uint32_t total = be32(h);
        if (total < 5 || total - 4 > sizeof p || rd(fd, p, total - 4)) return;
        if (wr(fd, "E", 1) || wr(fd, BAD_PW, sizeof BAD_PW)) return;
    } else {
        unsigned char ok[5] = { 'R', 0, 0, 0, 0 };            /* AUTH_OK */
        unsigned char m[8];
        put_i32(m, 0); put_i32(m + 4, sizeof WRONG_DB);
        if (wr(fd, ok, 5) || wr(fd, "E", 1) || wr(fd, m, 8) ||
            wr(fd, WRONG_DB, sizeof WRONG_DB)) return;
    }
wait_close:
    {
        char b[64];
        while (read(fd, b, sizeof b) > 0) {}
    }
}

static void connect_case(const char *name, int mode, const char *want)
{
    int lfd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a; memset(&a, 0, sizeof a);
    a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    assert(bind(lfd, (struct sockaddr *)&a, sizeof a) == 0 && listen(lfd, 4) == 0);
    socklen_t al = sizeof a;
    assert(getsockname(lfd, (struct sockaddr *)&a, &al) == 0);
    pid_t pid = fork();
    assert(pid >= 0);
    if (pid == 0) {
        alarm(20);
        int fd = accept(lfd, NULL, NULL);
        if (fd >= 0) { serve(fd, mode); close(fd); }
        _exit(0);
    }
    close(lfd);
    char err[1024] = "";
    long long t0 = sw_now_ms();
    smartwire_conn *c = smartwire_connect("127.0.0.1", ntohs(a.sin_port), "NOSUCH", "testuser",
                                          "not-the-password", 0, err, sizeof err);
    long long ms = sw_now_ms() - t0;
    CHECK(c == NULL, "%s: the connect fails", name);
    if (c) smartwire_close(c);
    CHECK(strstr(err, want) != NULL, "%s: error [%s] holds [%s]", name, err, want);
    CHECK(ms < 2000, "%s: no wait for bytes that never come (%lld ms)", name, ms);
    kill(pid, SIGKILL);
    waitpid(pid, NULL, 0);
}

/* A read with no end fails the test instead of hanging it. */
static void on_alarm(int sig)
{
    (void)sig;
    static const char m[] = "FAIL a handshake error read did not end: no deadline\n";
    (void)write(2, m, sizeof m - 1);
    _exit(1);
}

int main(void)
{
    signal(SIGPIPE, SIG_IGN);
    signal(SIGALRM, on_alarm);
    alarm(30);
    part_a();
    /* The library deadline (5000 ms) for the entry point: a wait shows. */
    sw_hs_error_ms = 5000;
    connect_case("B1 bad password (bare)", B_BAD_PASSWORD, "authentication failed: " BAD_PW);
    connect_case("B2 wrong database (framed)", B_WRONG_DB,
                 "authentication failed: " WRONG_DB_LINE);
    connect_case("B3 bare text at a handshake step", B_BARE_AT_STEP,
                 "send_database: authentication failed: Incorrect request type");
    if (failures) { fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    printf("auth_error_273_test: all passed\n");
    return 0;
}
