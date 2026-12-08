/*
 * Regression tests for run-5 findings, unity build, no network:
 *   #95  a NUL-terminated external-table name longer than 65536 bytes in a
 *        load ('l') or log-file ('e') message fails with a protocol error and
 *        closes the connection.
 *   #98  an intermediate directory swapped for a symlink between the
 *        containment check and the open is refused for a write and a load,
 *        and no file appears outside the root.
 *   #99  the GSSAPI candidate list has no bare leaf name on macOS.
 */
#define SMARTWIRE_NO_TLS
#define SMARTWIRE_TEST_HOOKS
#include "../src/smartwire.c"

#include <assert.h>
#include <sys/socket.h>

static smartwire_conn C;
static int g_fd;

static void begin(const char *root)
{
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    int big = 1 << 20;
    setsockopt(sv[1], SOL_SOCKET, SO_SNDBUF, &big, sizeof big);
    setsockopt(sv[0], SOL_SOCKET, SO_RCVBUF, &big, sizeof big);
    free(C.local_data_dir);
    memset(&C, 0, sizeof C);
    C.fd = sv[0];
    g_fd = sv[1];
    if (root) C.local_data_dir = strdup(root);
}

static void srv_write(const void *p, size_t n) { assert(write(g_fd, p, n) == (ssize_t)n); }

static void fail(const char *name, const char *why)
{
    fprintf(stderr, "FAIL %s: %s (err=[%s])\n", name, why, C.err);
    exit(1);
}

static void long_name_case(const char *name, int is_log)
{
    begin(NULL);
    unsigned char z[4] = {0};
    srv_write(z, 4);                       /* 'l': pad; 'e': log-dir length 0 */
    size_t n = EXT_MAX_NAME + 1;
    char *a = malloc(n); memset(a, 'A', n);
    srv_write(a, n);                       /* no NUL */
    free(a);
    int r = is_log ? ext_receive_log(&C) : ext_load_file(&C);
    if (r == 0) fail(name, "accepted an over-long name");
    /* (#264 review S2) The reader must not close the socket itself: the
     * caller's fail path cancels first, then closes (sw_abandon). */
    if (C.closed || C.fd < 0) fail(name, "closed the socket with no cancel");
    sw_abandon(&C);                        /* what sw_run_core's fail path does */
    if (!C.closed || C.fd != -1 || !strstr(C.err, "connection closed"))
        fail(name, "connection not closed");
    if (!strstr(C.err, "protocol error")) fail(name, "no protocol error");
    printf("ok %s: %s\n", name, C.err);
    close(g_fd);
}

static char g_sub[PATH_MAX + 64], g_subold[PATH_MAX + 64], g_out[PATH_MAX + 32];
static void swap_parent(void)
{
    assert(rename(g_sub, g_subold) == 0);
    assert(symlink(g_out, g_sub) == 0);
}

static int exists(const char *p) { struct stat st; return lstat(p, &st) == 0; }

int main(void)
{
    /* #95 */
    long_name_case("load_name_65537_refused", 0);
    long_name_case("log_name_65537_refused", 1);

    /* #98 */
    char T[] = "/tmp/ext_guard_test.XXXXXX";
    assert(mkdtemp(T));
    char root[PATH_MAX], rr[PATH_MAX + 32], sub[PATH_MAX + 64], subold[PATH_MAX + 64],
         out[PATH_MAX + 32], p[PATH_MAX + 128], q[PATH_MAX + 128];
    snprintf(rr, sizeof rr, "%s/root", T); assert(mkdir(rr, 0700) == 0);
    assert(realpath(rr, root));
    snprintf(out, sizeof out, "%s/outside", T); assert(mkdir(out, 0700) == 0);
    snprintf(sub, sizeof sub, "%s/sub", root); assert(mkdir(sub, 0700) == 0);
    snprintf(subold, sizeof subold, "%s/sub.old", root);

    /* control: a plain write inside sub works */
    begin(root);
    snprintf(p, sizeof p, "%s/ok.out", sub);
    int v;
    assert(ext_path_allowed(&C, p) == 0);
    FILE *f = ext_open_checked(&C, p, 0, &v);
    if (!f || v) fail("control_write", "plain write refused");
    fputs("x", f); fclose(f);
    printf("ok control_write_inside_subdir\n");
    close(g_fd); close(C.fd);

    /* write: check passes, then the parent becomes a symlink to outside */
    begin(root);
    snprintf(p, sizeof p, "%s/swap.out", sub);
    assert(ext_path_allowed(&C, p) == 0);
    assert(rename(sub, subold) == 0);
    assert(symlink(out, sub) == 0);
    f = ext_open_checked(&C, p, 0, &v);
    snprintf(q, sizeof q, "%s/swap.out", out);
    if (f || !v) fail("write_parent_swap", "not refused");
    if (exists(q)) fail("write_parent_swap", "file created outside root");
    printf("ok write_parent_swap_refused: %s\n", C.err);
    close(g_fd); close(C.fd);

    /* load: the same swap must not read the outside file */
    snprintf(q, sizeof q, "%s/secret.in", out);
    { FILE *w = fopen(q, "wb"); assert(w); fputs("secret", w); fclose(w); }
    assert(unlink(sub) == 0 && rename(subold, sub) == 0);
    begin(root);
    snprintf(p, sizeof p, "%s/secret.in", sub);
    { FILE *w = fopen(p, "wb"); assert(w); fputs("inside", w); fclose(w); }
    assert(ext_path_allowed(&C, p) == 0);
    assert(rename(sub, subold) == 0);
    assert(symlink(out, sub) == 0);
    f = ext_open_checked(&C, p, 1, &v);
    if (f || !v) fail("load_parent_swap", "not refused");
    printf("ok load_parent_swap_refused: %s\n", C.err);
    close(g_fd); close(C.fd);

    /* write: the swap lands AFTER ext_open_beneath() resolved the parent, so
     * only the O_NOFOLLOW walk from the root descriptor can catch it */
    assert(unlink(sub) == 0 && rename(subold, sub) == 0);
    snprintf(g_sub, sizeof g_sub, "%s", sub);
    snprintf(g_subold, sizeof g_subold, "%s", subold);
    snprintf(g_out, sizeof g_out, "%s", out);
    begin(root);
    snprintf(p, sizeof p, "%s/race.out", sub);
    assert(ext_path_allowed(&C, p) == 0);
    sw_test_after_realpath = swap_parent;
    f = ext_open_checked(&C, p, 0, &v);
    sw_test_after_realpath = NULL;
    snprintf(q, sizeof q, "%s/race.out", out);
    if (f || !v) fail("write_parent_swap_in_open", "not refused");
    if (exists(q)) fail("write_parent_swap_in_open", "file created outside root");
    printf("ok write_parent_swap_in_open_refused: %s\n", C.err);
    close(g_fd); close(C.fd);

    /* #99 */
    for (size_t i = 0; krb_candidates[i]; i++) {
#if defined(__APPLE__)
        if (krb_candidates[i][0] != '/') fail("krb_candidates", krb_candidates[i]);
#endif
        assert(strchr(krb_candidates[i], '/') || strstr(krb_candidates[i], ".so"));
    }
    assert(krb_candidates[0][0] == '/');
    printf("ok krb_candidates_absolute_first%s\n",
#if defined(__APPLE__)
           " (macOS: all absolute)"
#else
           " (Linux: sonames only after absolute paths)"
#endif
    );

    printf("ALL OK\n");
    char cmd[300];
    snprintf(cmd, sizeof cmd, "rm -rf '%s'", T);
    return system(cmd) == 0 ? 0 : 1;
}
