/*
 * Offline test for #862: a failed unload removes the file that this
 * statement created by an exclusive create, so the same unload can run
 * again. The name is removed only when it still points at the created file
 * (device and inode). A success keeps the file. Overwrite mode and a FIFO
 * are never removed. With and without local_data_dir. Unity build, a
 * socketpair as the fake server that answers a whole unload statement.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

#include <assert.h>
#include <sys/socket.h>

static smartwire_conn C;
static int g_fd;
static char ROOT[PATH_MAX];
static int failures;
#define CHECK(cond, ...) do { if (cond) { printf("ok   "); printf(__VA_ARGS__); printf("\n"); } \
    else { failures++; fprintf(stderr, "FAIL "); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

static void srv(const void *p, size_t n) { assert(write(g_fd, p, n) == (ssize_t)n); }
static void srv_i32(uint32_t v) { unsigned char b[4]; put_i32(b, v); srv(b, 4); }

static void begin(int with_root, int overwrite)
{
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    free(C.local_data_dir);
    ext_unl_forget(&C);
    memset(&C, 0, sizeof C);
    C.fd = sv[0];
    g_fd = sv[1];
    if (with_root) C.local_data_dir = strdup(ROOT);
    assert(smartwire_set_unload_overwrite(&C, overwrite) == 0);
}

/* 'u' frame: the unload file name. */
static void send_u(const char *path)
{
    unsigned char skip[26] = {0};
    srv("u", 1); srv_i32(0); srv(skip, 26);
    srv_i32((uint32_t)strlen(path)); srv(path, strlen(path));
}

/* 'U' frame with one data block, then DONE. */
static void send_data(const char *data)
{
    srv("U", 1); srv_i32(0); srv_i32(0);
    srv_i32(EXTAB_DATA); srv_i32((uint32_t)strlen(data)); srv(data, strlen(data));
    srv_i32(EXTAB_DONE);
}

/* The statement ends: 'Z' only (success), or 'E' + text + 'Z' (a server error). */
static void send_end(int server_error)
{
    if (server_error) {
        const char *t = "ERROR: a value holds the delimiter";
        srv("E", 1); srv_i32(0); srv_i32((uint32_t)strlen(t) + 1); srv(t, strlen(t) + 1);
    }
    srv("Z", 1); srv_i32(0); srv_i32(0);
}

static int run(void)
{
    sw_rd rd;
    memset(&rd, 0, sizeof rd);
    rd.sql = "insert into x select * from ext";
    int r = sw_read_answer(&C, &rd);
    close(g_fd);
    return r;
}

static int exists(const char *p) { struct stat st; return lstat(p, &st) == 0; }

static void scenario(int with_root)
{
    char target[PATH_MAX + 16], other[PATH_MAX + 16];
    snprintf(target, sizeof target, "%s/out%d.csv", ROOT, with_root);
    snprintf(other, sizeof other, "%s/other%d.csv", ROOT, with_root);
    const char *name = with_root ? target + strlen(ROOT) + 1 : target;

    /* 1. a failed unload removes the file it created; the same unload then works */
    begin(with_root, 0);
    send_u(name); send_data("a,b\n"); send_end(1);
    int r = run();
    CHECK(r == 0 || r == -1, "fail run ended");
    CHECK(!exists(target), "with_root=%d: the failed unload removed its file", with_root);
    CHECK(strstr(C.err, "delimiter") != NULL && !strstr(C.err, "could not"),
          "with_root=%d: the server error stays the error [%s]", with_root, C.err);
    begin(with_root, 0);
    send_u(name); send_data("a,b\n"); send_end(0);
    run();
    CHECK(exists(target), "with_root=%d: the retry of the same unload wrote the file", with_root);

    /* 2. a success keeps the file (checked above); a further failure keeps a file it did not create */
    begin(with_root, 0);
    send_u(name); send_data("x\n"); send_end(1);
    run();
    CHECK(exists(target), "with_root=%d: a refused unload (name exists) keeps the old file", with_root);
    unlink(target);

    /* 3. the name points at another file at the end: it stays */
    begin(with_root, 0);
    send_u(name);
    { char skip5[5]; assert(read(C.fd, skip5, 5) == 5); }   /* the answer reader takes 'u' and its marker */
    FILE *f = ext_unload_init(&C);
    assert(f);
    fputs("partial", f); fclose(f);
    /* Move the created file away, do not delete it: a freed inode can be reused for
     * the new file, and the identity check could not tell the two apart. */
    char orig[PATH_MAX + 16];
    snprintf(orig, sizeof orig, "%s.orig", target);
    assert(rename(target, orig) == 0);
    FILE *o = fopen(target, "wb"); assert(o); fputs("someone else", o); fclose(o);
    snprintf(C.err, sizeof C.err, "unload failed");
    ext_unl_finish(&C, 1);
    CHECK(exists(target), "with_root=%d: a swapped name is not removed", with_root);
    unlink(target);
    close(g_fd); close(C.fd);

    /* 4. overwrite mode does not remove */
    o = fopen(target, "wb"); assert(o); fputs("old", o); fclose(o);
    begin(with_root, 1);
    send_u(name); send_data("n\n"); send_end(1);
    run();
    CHECK(exists(target), "with_root=%d: with unload_overwrite a failed unload keeps the file", with_root);
    unlink(target);
    (void)other;
}


/* 'C' tag frame */
static void send_tag(const char *tag)
{
    srv("C", 1); srv_i32(0); srv_i32((uint32_t)strlen(tag) + 1); srv(tag, strlen(tag) + 1);
}

/* two statements: the first unloads fine and its tag arrives, the second fails */
static void later_statement(int with_root)
{
    char target[PATH_MAX + 16];
    snprintf(target, sizeof target, "%s/first%d.csv", ROOT, with_root);
    begin(with_root, 0);
    send_u(with_root ? target + strlen(ROOT) + 1 : target); send_data("a,b\n"); send_tag("INSERT 0 1"); send_end(1);
    run();
    CHECK(exists(target), "with_root=%d: an error of a later statement keeps the earlier unload", with_root);
    unlink(target);
}

/* the parent directory is swapped after the open: the removal goes to the directory
 * that held the file, never to the same name in the new directory */
static void swapped_parent(void)
{
    char sub[PATH_MAX + 8], moved[PATH_MAX + 16], tgt[PATH_MAX + 32], other[PATH_MAX + 32];
    snprintf(sub, sizeof sub, "%s/sub", ROOT);
    snprintf(moved, sizeof moved, "%s/sub_moved", ROOT);
    assert(mkdir(sub, 0777) == 0);
    snprintf(tgt, sizeof tgt, "%s/out.csv", sub);
    begin(0, 0);
    send_u(tgt);
    { char skip5[5]; assert(read(C.fd, skip5, 5) == 5); }
    FILE *f = ext_unload_init(&C);
    assert(f);
    fputs("partial", f); fclose(f);
    assert(rename(sub, moved) == 0);
    assert(mkdir(sub, 0777) == 0);
    FILE *o = fopen(tgt, "wb"); assert(o); fputs("someone else", o); fclose(o);
    snprintf(C.err, sizeof C.err, "unload failed");
    ext_unl_finish(&C, 1);
    CHECK(exists(tgt), "a file of the same name in a swapped parent directory stays");
    snprintf(other, sizeof other, "%s/out.csv", moved);
    CHECK(!exists(other), "the partial file in the old directory is removed");
    close(g_fd); close(C.fd);
}

int main(void)
{
    char tmpl[] = "/tmp/sw862_XXXXXX";
    assert(mkdtemp(tmpl));
    assert(realpath(tmpl, ROOT));
    signal(SIGPIPE, SIG_IGN);
    alarm(30);
    scenario(1);
    scenario(0);
    later_statement(1);
    later_statement(0);
    swapped_parent();
    if (failures) { fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    printf("unload_cleanup_862_test: all passed\n");
    return 0;
}
