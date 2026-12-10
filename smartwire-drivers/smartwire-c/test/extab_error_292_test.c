/*
 * Regression test for #292: a failed local-file load must send the FIXED
 * 12-byte EXTAB_ERROR frame, read the answer to the end and keep the session.
 *
 * Live NPS 7.2 and 11.2 read exactly 8 bytes after the int32 status. A longer
 * frame (message + file name) left its tail in the stream: the server read it
 * as a new command, answered "Socket command type g unknown" and closed.
 *
 * Unity build, no TLS. A thread plays the server on a socketpair: it sends
 * the 'l' load request for a file that cannot be read, reads the client
 * version and the frame, and treats any byte after the 12 bytes as a stray
 * command. Then it answers 'x', 'E', 'Z' as NPS does. The main thread then
 * runs a second statement on the same connection.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

#include <assert.h>
#include <pthread.h>
#include <signal.h>

static int failures;
#define CHECK(cond, ...) do { if (cond) { printf("ok   "); printf(__VA_ARGS__); printf("\n"); } \
    else { failures++; fprintf(stderr, "FAIL "); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

static const unsigned char FRAME12[12] = { 0,0,0,2, 0,2,'E','R', 0,2,'O','R' };

typedef struct {
    int fd;
    int answer;                   /* 1: answer x, E, Z; 0: stay silent */
    unsigned char got[64];        /* the client bytes after the version */
    size_t ngot;
    int stray;                    /* bytes after the 12-byte frame */
} srv_t;

static int rd(int fd, void *b, size_t n)
{
    while (n) { ssize_t r = read(fd, b, n); if (r <= 0) return -1; b = (char *)b + r; n -= (size_t)r; }
    return 0;
}
static void wr(int fd, const void *b, size_t n) { assert(write(fd, b, n) == (ssize_t)n); }
static void frame(int fd, char type, const void *body, size_t n)
{
    unsigned char h[9] = { (unsigned char)type, 0xFF, 0xFF, 0xFF, 0xFF,
                           (unsigned char)(n >> 24), (unsigned char)(n >> 16),
                           (unsigned char)(n >> 8), (unsigned char)n };
    wr(fd, h, 9);
    if (n) wr(fd, body, n);
}

/* #889: the "missing" path lives in a fresh temporary directory, so no other
 * process on a shared host can have created it. */
static char g_tmpdir[64], g_missing[128], g_other[64];
static void rm_tmpdir(void) { rmdir(g_tmpdir); rmdir(g_other); }
static void make_missing(void)
{
    snprintf(g_tmpdir, sizeof g_tmpdir, "/tmp/sw%s_XXXXXX", "292");
    if (!mkdtemp(g_tmpdir)) { perror("mkdtemp"); exit(2); }
    snprintf(g_missing, sizeof g_missing, "%s/missing.dat", g_tmpdir);
    /* a second directory: the allowed local_data_dir, which does not hold g_missing */
    snprintf(g_other, sizeof g_other, "/tmp/sw292o_XXXXXX");
    if (!mkdtemp(g_other)) { perror("mkdtemp"); exit(2); }
    atexit(rm_tmpdir);
}

static void *server(void *arg)
{
    srv_t *s = arg;
    unsigned char h[5], ch;
    if (rd(s->fd, h, 5)) return NULL;                    /* the query */
    do { if (rd(s->fd, &ch, 1)) return NULL; } while (ch);
    /* 'l' + marker, then pad, name, host version, format, block size */
    unsigned char l[5] = { 'l', 0xFF, 0xFF, 0xFF, 0xFF };
    wr(s->fd, l, 5);
    unsigned char z4[4] = {0}, blk[4] = { 0, 0, 0x10, 0 };
    const char *name = g_missing;
    wr(s->fd, z4, 4);
    wr(s->fd, name, strlen(name) + 1);
    wr(s->fd, z4, 4); wr(s->fd, z4, 4); wr(s->fd, blk, 4);
    unsigned char ver[4];
    if (rd(s->fd, ver, 4)) return NULL;
    if (rd(s->fd, s->got, 12)) return NULL;
    s->ngot = 12;
    if (s->answer) {
        unsigned char x[4] = {0};
        wr(s->fd, "x\xff\xff\xff\xff", 5); wr(s->fd, x, 4);
        const char *e = "Transaction rolled back by client";
        frame(s->fd, 'E', e, strlen(e) + 1);
        frame(s->fd, 'Z', NULL, 0);
    }
    /* any later byte is a stray command (the server reads it as one) */
    usleep(300 * 1000);
    unsigned char b[64];
    ssize_t r = recv(s->fd, b, sizeof b, MSG_DONTWAIT);
    s->stray = r > 0 ? (int)r : 0;
    return NULL;
}

/* a second statement: the server answers with a bare ReadyForQuery */
static void *server2(void *arg)
{
    srv_t *s = arg;
    unsigned char h[5], ch;
    if (rd(s->fd, h, 5)) return NULL;
    do { if (rd(s->fd, &ch, 1)) return NULL; } while (ch);
    frame(s->fd, 'Z', NULL, 0);
    return NULL;
}

static void run(const char *name, int answer, const char *dir, int in_tx)
{
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    smartwire_conn C; memset(&C, 0, sizeof C);
    C.fd = sv[0];
    fcntl(C.fd, F_SETFL, fcntl(C.fd, F_GETFL, 0) | O_NONBLOCK);   /* as the library sets it */
    C.in_tx = in_tx;
    if (dir) C.local_data_dir = strdup(dir);
    srv_t s = { .fd = sv[1], .answer = answer };
    pthread_t t;
    assert(pthread_create(&t, NULL, server, &s) == 0);
    long long t0 = sw_now_ms();
    smartwire_result *r = smartwire_query(&C, "INSERT INTO t SELECT * FROM EXTERNAL 'x'");
    long long ms = sw_now_ms() - t0;
    pthread_join(t, NULL);
    CHECK(r == NULL, "%s: the load fails", name);
    CHECK(s.ngot == 12 && memcmp(s.got, FRAME12, 12) == 0,
          "%s: the client sent the fixed 12-byte frame", name);
    CHECK(s.stray == 0, "%s: no byte after the frame (%d)", name, s.stray);
    if (answer) {
        CHECK(!C.closed && C.fd >= 0, "%s: the connection stays open", name);
        CHECK(strstr(C.err, "server: Transaction rolled back by client") != NULL,
              "%s: the error holds the server text: [%s]", name, C.err);
        CHECK(strstr(C.err, dir ? "refused" : "No such file") != NULL,
              "%s: the error holds the local reason", name);
        CHECK(strstr(C.err, g_missing) != NULL || dir,
              "%s: the local error names the file", name);
        if (in_tx) CHECK(C.tx_failed == 1, "%s: the open transaction is failed", name);
        /* in a failed transaction the library refuses the next statement
         * (as for any server error): the next statement is the ROLLBACK */
        pthread_t t2;
        srv_t s2 = { .fd = sv[1] };
        assert(pthread_create(&t2, NULL, server2, &s2) == 0);
        smartwire_result *r2 = smartwire_query(&C, in_tx ? "ROLLBACK" : "SELECT 1");
        pthread_join(t2, NULL);
        CHECK(r2 != NULL, "%s: the next statement runs on the same session (err=[%s])", name, C.err);
        if (r2) smartwire_result_free(r2);
    } else {
        CHECK(C.closed && C.fd == -1, "%s: a silent server ends in a close", name);
        CHECK(strstr(C.err, "No such file") != NULL && strstr(C.err, "did not end") != NULL,
              "%s: the error holds the local reason and the timeout: [%s]", name, C.err);
        CHECK(ms < 3000, "%s: one bounded wait (%lld ms)", name, ms);
    }
    close(sv[1]);
    if (C.fd >= 0) close(C.fd);
    free(C.local_data_dir);
}

int main(void)
{
    make_missing();
    signal(SIGPIPE, SIG_IGN);
    alarm(30);
    setvbuf(stdout, NULL, _IONBF, 0);
    sw_drain_ms = 800;                   /* the library default is 10000 */
    run("missing file", 1, NULL, 0);
    run("missing file in a transaction", 1, NULL, 1);
    run("path refused by local_data_dir", 1, g_other, 0);
    run("silent server", 0, NULL, 0);
    printf(failures ? "FAILED\n" : "all ok\n");
    return failures != 0;
}
