/*
 * Regression test for #516: with local_data_dir set, the log file of a load
 * names /tmp (the server default). The old driver refused that path after the
 * server had committed the rows. Now the log goes inside local_data_dir, and a
 * log that cannot be written is skipped with a notice. The load stays a
 * success. Unity build, fake server on a socketpair, no network.
 */
#define SMARTWIRE_NO_TLS
#define SMARTWIRE_TEST_HOOKS
#include "../src/smartwire.c"

#include <assert.h>
#include <sys/socket.h>

static smartwire_conn C;
static int g_fd;
static int failures;

static void begin(const char *root)
{
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    free(C.local_data_dir);
    memset(&C, 0, sizeof C);
    C.fd = sv[0]; g_fd = sv[1];
    if (root) C.local_data_dir = strdup(root);
}
static void w(const void *p, size_t n) { assert(write(g_fd, p, n) == (ssize_t)n); }
static void w32(int v) { unsigned char b[4] = {(unsigned char)(v >> 24), (unsigned char)(v >> 16), (unsigned char)(v >> 8), (unsigned char)v}; w(b, 4); }

/* One 'e' log message body: dir, name, type, one block, terminator. */
static void send_log(const char *dir, const char *name, const char *data)
{
    w32((int)strlen(dir) + 1); w(dir, strlen(dir) + 1);
    w(name, strlen(name) + 1);
    w32(1);
    w32((int)strlen(data)); w(data, strlen(data));
    w32(0);
}
static void check(int ok, const char *what)
{
    if (ok) printf("ok   %s\n", what);
    else { failures++; fprintf(stderr, "FAIL %s (err=[%s])\n", what, C.err); }
}

int main(void)
{
    char T[] = "/tmp/load_log_516.XXXXXX";
    assert(mkdtemp(T));
    char root[PATH_MAX], p[PATH_MAX + 64], buf[64] = "";
    assert(realpath(T, root));

    /* 1: the server asks for /tmp/..., the log lands inside the folder */
    begin(root);
    send_log("/tmp", "SW516.SWTEST", "LOGDATA");
    int r = ext_receive_log(&C);
    snprintf(p, sizeof p, "%s/SW516.SWTEST.nzlog", root);
    FILE *f = fopen(p, "r");
    if (f) { if (!fgets(buf, sizeof buf, f)) buf[0] = 0; fclose(f); }
    check(r == 0 && !C.ext_refused && !strcmp(buf, "LOGDATA"), "log written inside local_data_dir, no refusal");
    close(g_fd); close(C.fd);

    /* 2: the final component is a symlink to a file outside: skipped, no error */
    char out[PATH_MAX + 64];
    snprintf(out, sizeof out, "%s/outside.txt", T);
    { FILE *o = fopen(out, "w"); assert(o); fputs("KEEP", o); fclose(o); }
    snprintf(p, sizeof p, "%s/SW516B.SWTEST.nzlog", root);
    assert(symlink(out, p) == 0);
    begin(root);
    send_log("/tmp", "SW516B.SWTEST", "EVIL");
    r = ext_receive_log(&C);
    buf[0] = 0;
    f = fopen(out, "r");
    if (f) { if (!fgets(buf, sizeof buf, f)) buf[0] = 0; fclose(f); }
    check(r == 0 && !C.ext_refused && !strcmp(buf, "KEEP"), "a refused log is not an error, nothing written outside");
    /* #656: the symlink name exists, so the log goes to a fresh name. */
    check(C.nnotices == 1 && strstr(C.notices[C.notice_start], "SW516B.SWTEST.nzlog.2"), "a notice names the fresh log name");
    close(g_fd); close(C.fd);

    /* 3: local_data_dir unset: the server path is used unchanged */
    begin(NULL);
    snprintf(p, sizeof p, "%s", T);
    send_log(p, "PLAIN", "X");
    r = ext_receive_log(&C);
    snprintf(out, sizeof out, "%s/PLAIN.nzlog", T);
    check(r == 0 && access(out, F_OK) == 0, "unset local_data_dir: unchanged");
    close(g_fd); close(C.fd);

    if (failures) { fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    printf("load_log_516_test: all passed\n");
    return 0;
}
