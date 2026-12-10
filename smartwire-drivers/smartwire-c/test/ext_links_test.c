/*
 * Regression test for #51: with local_data_dir set, the final component of an
 * external-table path must not be a symlink, a regular file with more than
 * one hard link, or a path that resolves outside the root. The check is made
 * on the OPENED descriptor (O_NOFOLLOW + fstat), not on the name.
 *
 * Unity build with a socketpair as the fake server, like error_frame_test.c.
 * Each case builds a temp tree (root/ and outside/), drives ext_unload_init()
 * or ext_load_file() with the real wire bytes, and asserts that the outside
 * file was neither read nor written and that the refusal path fired:
 *   unload: c.ext_refused set (the statement fails at ReadyForQuery);
 *   load:   an EXTAB_ERROR frame goes to the server, never EXTAB_DONE.
 * Control cases (plain file, FIFO, unset local_data_dir) prove the guard does
 * not reject valid paths.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

#include <assert.h>
#include <string.h>
#include <sys/socket.h>

static smartwire_conn C;
static int g_fd;                   /* server end of the socketpair */
static char T[256], ROOT[PATH_MAX], OUT[300]; /* realpath() needs PATH_MAX */

static void begin(int with_root)
{
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    free(C.local_data_dir);
    memset(&C, 0, sizeof C);
    C.fd = sv[0];
    g_fd = sv[1];
    if (with_root) C.local_data_dir = strdup(ROOT);
    /* #656: overwrite on, so the #51/#98 guards (not the exists check) fire */
    C.unload_overwrite = 1;
}

static void srv_write(const void *p, size_t n) { assert(write(g_fd, p, n) == (ssize_t)n); }
static void srv_i32(int32_t v)
{
    unsigned char b[4]; put_i32(b, (uint32_t)v); srv_write(b, 4);
}

/* wire input of an unload ('u' body): 26 skipped bytes, int32 len, path */
static FILE *do_unload(const char *path)
{
    unsigned char skip[26] = {0};
    srv_write(skip, 26);
    srv_i32((int32_t)strlen(path));
    srv_write(path, strlen(path));
    return ext_unload_init(&C);
}

/* wire input of a load ('l' body); returns ext_load_file()'s result */
static int do_load(const char *path)
{
    unsigned char z[4] = {0};
    srv_write(z, 4);                               /* pad */
    srv_write(path, strlen(path) + 1);             /* NUL-terminated name */
    srv_write(z, 4);                               /* host version */
    srv_write(z, 4);                               /* format */
    srv_i32(4096);                                 /* block size */
    shutdown(g_fd, SHUT_WR);                       /* EOF after the input */
    return ext_load_file(&C);
}

/* Everything the client wrote back: [client version][frames...] */
static size_t client_bytes(unsigned char *buf, size_t cap)
{
    ssize_t n = recv(g_fd, buf, cap, MSG_DONTWAIT);
    return n < 0 ? 0 : (size_t)n;
}

static void put_file(const char *path, const char *text)
{
    FILE *f = fopen(path, "wb"); assert(f);
    fputs(text, f); fclose(f);
}

static void slurp(const char *path, char *out, size_t cap)
{
    FILE *f = fopen(path, "rb"); assert(f);
    size_t n = fread(out, 1, cap - 1, f); out[n] = 0; fclose(f);
}

/* Unload at `path` (inside root). Expect a refusal; the outside file at OUT
 * must keep its content "secret". */
static void expect_unload_refused(const char *name, const char *path)
{
    begin(1);
    FILE *f = do_unload(path);
    assert(f);                                     /* goes to /dev/null, protocol continues */
    fputs("INJECTED", f);
    fclose(f);
    char got[64]; slurp(OUT, got, sizeof got);
    if (!C.ext_refused || strcmp(got, "secret") != 0) {
        fprintf(stderr, "FAIL %s: refused=%d outside=[%s]\n", name, C.ext_refused, got);
        exit(1);
    }
    printf("ok %s: %s\n", name, C.ext_refused_err);
    close(g_fd); close(C.fd);
}

/* The exact bytes a refused load puts on the wire after the client version:
 * the fixed 12-byte frame (#292), int32 2, int16 2 "ER", int16 2 "OR". Never
 * DONE (3), never the path, the root or errno text (#51). ext_load_file()
 * returns 0 (the answer of the server is still to be read) and the local
 * reason is kept for the statement loop. */
static void expect_load_refused(const char *name, const char *path)
{
    begin(1);
    int r = do_load(path);
    unsigned char b[1024]; size_t n = client_bytes(b, sizeof b);
    unsigned char want[16]; size_t w = 0;
    put_i32(want + w, 1); w += 4;                              /* client version */
    put_i32(want + w, EXTAB_ERROR); w += 4;
    want[w++] = 0; want[w++] = 2; want[w++] = 'E'; want[w++] = 'R';
    want[w++] = 0; want[w++] = 2; want[w++] = 'O'; want[w++] = 'R';
    if (r != 0 || !C.ext_load_failed || n != w || memcmp(b, want, w) != 0 ||
        !strstr(C.ext_load_local, "refused")) {
        fprintf(stderr, "FAIL %s: rc=%d wire bytes differ (got %zu, want %zu) err=[%s]\n",
                name, r, n, w, C.err);
        exit(1);
    }
    printf("ok %s: %s\n", name, C.err);
    close(g_fd);
}

int main(void)
{
    snprintf(T, sizeof T, "/tmp/ext_links_test.XXXXXX");
    assert(mkdtemp(T));
    char root_raw[PATH_MAX + 64];
    snprintf(root_raw, sizeof root_raw, "%s/root", T);
    assert(mkdir(root_raw, 0700) == 0);
    assert(realpath(root_raw, ROOT));
    snprintf(OUT, sizeof OUT, "%s/outside_secret", T);
    put_file(OUT, "secret");

    char p[PATH_MAX + 64];

    /* symlink at the final component pointing outside: unload and load */
    snprintf(p, sizeof p, "%s/link", ROOT);
    assert(symlink(OUT, p) == 0);
    expect_unload_refused("unload_symlink_final", p);
    expect_load_refused("load_symlink_final", p);

    /* hard link inside root to the outside file: unload and load */
    snprintf(p, sizeof p, "%s/hard", ROOT);
    if (link(OUT, p) == 0) {
        expect_unload_refused("unload_hardlink_outside", p);
        expect_load_refused("load_hardlink_outside", p);
    } else {
        printf("SKIP hard link cases: link() not allowed here: %s\n", strerror(errno));
    }

    /* the older containment refusal: a path outside the root */
    expect_load_refused("load_outside_root", OUT);

    /* control: plain file inside root, unload then load */
    snprintf(p, sizeof p, "%s/plain.out", ROOT);
    begin(1);
    FILE *f = do_unload(p);
    assert(f && !C.ext_refused);
    fputs("hello", f); fclose(f);
    close(g_fd); close(C.fd);
    { char got[64]; slurp(p, got, sizeof got); assert(strcmp(got, "hello") == 0); }
    begin(1);
    assert(do_load(p) == 0 && !C.ext_refused);
    { unsigned char b[256]; size_t n = client_bytes(b, sizeof b);
      assert(n > 8 && memmem(b, n, "hello", 5)); }
    close(g_fd);
    printf("ok plain_file_unload_and_load\n");

    /* control: FIFO inside root still works for unload */
    snprintf(p, sizeof p, "%s/pipe", ROOT);
    assert(mkfifo(p, 0600) == 0);
    int rd = open(p, O_RDONLY | O_NONBLOCK);       /* reader first, so the writer open does not block */
    assert(rd >= 0);
    begin(1);
    f = do_unload(p);
    assert(f && !C.ext_refused);
    fputs("via-fifo", f); fclose(f);
    { char got[32] = {0}; assert(read(rd, got, sizeof got - 1) == 8); assert(strcmp(got, "via-fifo") == 0); }
    close(rd); close(g_fd); close(C.fd);
    printf("ok fifo_unload\n");

    /* control: local_data_dir unset follows a link only with unload_overwrite
     * set (#656: by default an existing name, a link too, is refused) */
    snprintf(p, sizeof p, "%s/link", ROOT);
    begin(0);
    C.unload_overwrite = 0;
    f = do_unload(p);
    assert(f && C.ext_refused);
    fclose(f);
    close(g_fd); close(C.fd);
    begin(0);
    C.unload_overwrite = 1;
    f = do_unload(p);
    assert(f && !C.ext_refused);
    fclose(f);
    close(g_fd); close(C.fd);
    printf("ok unset_local_data_dir_unchanged\n");

    printf("ALL OK\n");
    char cmd[300];
    snprintf(cmd, sizeof cmd, "rm -rf '%s'", T);
    return system(cmd) == 0 ? 0 : 1;
}
