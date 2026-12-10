/*
 * Offline test for #656: an unload must not replace a file that exists
 * already, unless the caller sets unload_overwrite. The refusal leaves the
 * old content intact, and a new file is created normally. With and without
 * local_data_dir. Unity build with a socketpair as the fake server.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

#include <assert.h>
#include <sys/socket.h>

static smartwire_conn C;
static int g_fd;
static char ROOT[PATH_MAX];

static void begin(int with_root, int overwrite)
{
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    free(C.local_data_dir);
    memset(&C, 0, sizeof C);
    C.fd = sv[0];
    g_fd = sv[1];
    if (with_root) C.local_data_dir = strdup(ROOT);
    assert(smartwire_set_unload_overwrite(&C, overwrite) == 0);
}

/* Returns 1 when the unload was refused. Writes data to the opened stream. */
static int unload(const char *path, const char *data)
{
    unsigned char skip[26] = {0}, b[4];
    assert(write(g_fd, skip, 26) == 26);
    put_i32(b, (uint32_t)strlen(path));
    assert(write(g_fd, b, 4) == 4);
    assert(write(g_fd, path, strlen(path)) == (ssize_t)strlen(path));
    FILE *f = ext_unload_init(&C);
    if (!f) { fprintf(stderr, "FAIL no stream for %s: %s\n", path, C.err); exit(1); }
    fputs(data, f);
    fclose(f);
    close(g_fd); close(C.fd);
    return C.ext_refused;
}

static void expect_file(const char *path, const char *want, const char *what)
{
    char got[256] = {0};
    FILE *f = fopen(path, "rb");
    if (f) { size_t n = fread(got, 1, sizeof got - 1, f); got[n] = 0; fclose(f); }
    if (!f || strcmp(got, want) != 0) { fprintf(stderr, "FAIL %s: [%s]\n", what, got); exit(1); }
    printf("ok %s\n", what);
}

int main(void)
{
    char tmpl[] = "/tmp/sw656_XXXXXX", target[PATH_MAX + 16], fresh[PATH_MAX + 16];
    assert(mkdtemp(tmpl));
    assert(realpath(tmpl, ROOT));
    snprintf(target, sizeof target, "%s/keep.txt", ROOT);
    for (int with_root = 1; with_root >= 0; with_root--) {
        const char *tag = with_root ? "local_data_dir set" : "no local_data_dir";
        char what[160];
        FILE *f = fopen(target, "wb"); fputs("PRECIOUS\n", f); fclose(f);

        begin(with_root, 0);
        int refused = unload(target, "ROW\n");
        if (!refused || !strstr(C.ext_refused_err, target)
            || !strstr(C.ext_refused_err, "unload_overwrite")) {
            fprintf(stderr, "FAIL #656 %s: no refusal [%s]\n", tag, C.ext_refused_err);
            return 1;
        }
        snprintf(what, sizeof what, "#656 %s: existing file refused, content kept", tag);
        expect_file(target, "PRECIOUS\n", what);

        begin(with_root, 1);
        if (unload(target, "ROW\n")) { fprintf(stderr, "FAIL overwrite refused: %s\n", C.ext_refused_err); return 1; }
        snprintf(what, sizeof what, "#656 %s: unload_overwrite=1 replaces", tag);
        expect_file(target, "ROW\n", what);

        /* With unload_overwrite on, a symlink is still refused, and the
         * file behind it keeps its content. */
        {
            char lnk[PATH_MAX + 32];
            snprintf(lnk, sizeof lnk, "%s/lnk%d", ROOT, with_root);
            f = fopen(target, "wb"); fputs("BEHIND\n", f); fclose(f);
            assert(symlink(target, lnk) == 0);
            begin(with_root, 1);
            if (!unload(lnk, "EVIL\n")) { fprintf(stderr, "FAIL #656 %s: link followed\n", tag); return 1; }
            snprintf(what, sizeof what, "#656 %s: unload_overwrite=1 refuses a symlink", tag);
            expect_file(target, "BEHIND\n", what);
            unlink(lnk);
        }

        snprintf(fresh, sizeof fresh, "%s/new%d.txt", ROOT, with_root);
        begin(with_root, 0);
        if (unload(fresh, "NEW\n")) { fprintf(stderr, "FAIL new file refused: %s\n", C.ext_refused_err); return 1; }
        snprintf(what, sizeof what, "#656 %s: a new file is created", tag);
        expect_file(fresh, "NEW\n", what);
        unlink(fresh);
    }
    /* Log files: server-named too. Exclusive create, never follow a link; an
     * existing name gives a fresh name (.2) and a notice. Both modes. */
    for (int with_root = 1; with_root >= 0; with_root--) {
        char log[PATH_MAX + 64], out[PATH_MAX + 64], got[64] = "";
        snprintf(out, sizeof out, "%s/victim%d.txt", ROOT, with_root);
        FILE *o = fopen(out, "wb"); fputs("KEEP", o); fclose(o);
        for (int link = 1; link >= 0; link--) {
            snprintf(log, sizeof log, "%s/L%d%d.nzlog", ROOT, with_root, link);
            if (link) assert(symlink(out, log) == 0);
            else { o = fopen(log, "wb"); fputs("OLDLOG", o); fclose(o); }
            begin(with_root, 0);
            unsigned char b[4];
            int32_t dl = (int32_t)strlen(ROOT) + 1;
            put_i32(b, (uint32_t)dl); assert(write(g_fd, b, 4) == 4);
            assert(write(g_fd, ROOT, (size_t)dl) == dl);
            char nm[16]; snprintf(nm, sizeof nm, "L%d%d", with_root, link);
            assert(write(g_fd, nm, strlen(nm) + 1) == (ssize_t)strlen(nm) + 1);
            put_i32(b, 1); assert(write(g_fd, b, 4) == 4);
            put_i32(b, 4); assert(write(g_fd, b, 4) == 4);
            assert(write(g_fd, "EVIL", 4) == 4);
            put_i32(b, 0); assert(write(g_fd, b, 4) == 4);
            int r = ext_receive_log(&C);
            o = fopen(link ? out : log, "rb");
            size_t n = fread(got, 1, sizeof got - 1, o); got[n] = 0; fclose(o);
            const char *want = link ? "KEEP" : "OLDLOG";
            char fresh2[PATH_MAX + 80], got2[64] = "";
            snprintf(fresh2, sizeof fresh2, "%s.2", log);
            o = fopen(fresh2, "rb");
            if (o) { n = fread(got2, 1, sizeof got2 - 1, o); got2[n] = 0; fclose(o); }
            if (r != 0 || C.ext_refused || strcmp(got, want) || strcmp(got2, "EVIL")
                || C.nnotices != 1 || !strstr(C.notices[C.notice_start], fresh2)) {
                fprintf(stderr, "FAIL #656 log root=%d link=%d: [%s] [%s] r=%d\n",
                        with_root, link, got, got2, r);
                return 1;
            }
            printf("ok #656 log root=%d %s: kept; the log went to %s.2, a notice names it\n",
                   with_root, link ? "symlink" : "existing file", strrchr(log, '/') + 1);
            close(g_fd); close(C.fd);
            unlink(log); unlink(fresh2);
        }
        unlink(out);
    }
    /* A FIFO with no reader: refused at once, never a hang. Both modes and
     * both overwrite settings. alarm() turns a hang into a failure. */
    for (int with_root = 1; with_root >= 0; with_root--) {
        for (int ow = 0; ow <= 1; ow++) {
            char fifo[PATH_MAX + 32];
            snprintf(fifo, sizeof fifo, "%s/noreader%d%d", ROOT, with_root, ow);
            assert(mkfifo(fifo, 0600) == 0);
            begin(with_root, ow);
            alarm(5);
            int refused = unload(fifo, "ROW\n");
            alarm(0);
            if (!refused || !strstr(C.ext_refused_err, "no reader")) {
                fprintf(stderr, "FAIL #656 FIFO no reader root=%d ow=%d: [%s]\n",
                        with_root, ow, C.ext_refused_err);
                return 1;
            }
            printf("ok #656 FIFO with no reader refused (root=%d, overwrite=%d)\n", with_root, ow);
            unlink(fifo);
        }
    }
    /* unload_timestamp: a taken name goes to NAME.YYYYMMDD-HHMMSS, then
     * .2; the old file keeps its content; overwrite wins over timestamp. */
    for (int with_root = 1; with_root >= 0; with_root--) {
        char tsdir[] = "/tmp/sw656ts_XXXXXX", tgt[PATH_MAX + 32];
        assert(mkdtemp(tsdir));
        char real[PATH_MAX]; assert(realpath(tsdir, real));
        snprintf(tgt, sizeof tgt, "%s/t.csv", real);
        FILE *o = fopen(tgt, "wb"); fputs("OLD\n", o); fclose(o);
        for (int k = 0; k < 2; k++) {
            begin(0, 0);
            if (with_root) { free(C.local_data_dir); C.local_data_dir = strdup(real); }
            assert(smartwire_set_unload_timestamp(&C, 1) == 0);
            if (unload(tgt, k ? "B\n" : "A\n")) {
                fprintf(stderr, "FAIL #656 timestamp refused: %s\n", C.ext_refused_err); return 1;
            }
            if (C.nnotices != 1 || !strstr(C.notices[C.notice_start], "unload_timestamp")) {
                fprintf(stderr, "FAIL #656 timestamp: no notice\n"); return 1;
            }
        }
        expect_file(tgt, "OLD\n", "#656 timestamp: the taken file keeps its content");
        /* Expect exactly t.csv, t.csv.<stamp>, t.csv.<stamp>.2 (unless the
         * clock ticked between the two unloads: then two stamps). */
        char cmd[PATH_MAX + 128], out[256] = "";
        snprintf(cmd, sizeof cmd, "ls '%s' | grep -c '^t\\.csv\\.[0-9]\\{8\\}-[0-9]\\{6\\}'", real);
        FILE *pp = popen(cmd, "r"); if (!fgets(out, sizeof out, pp)) out[0] = 0; pclose(pp);
        if (atoi(out) != 2) { fprintf(stderr, "FAIL #656 timestamp names: %s", out); return 1; }
        printf("ok #656 timestamp (root=%d): two unloads to a taken name give two stamped files\n", with_root);
        /* overwrite wins */
        begin(0, 1);
        if (with_root) { free(C.local_data_dir); C.local_data_dir = strdup(real); }
        smartwire_set_unload_timestamp(&C, 1);
        if (unload(tgt, "OW\n")) { fprintf(stderr, "FAIL #656 overwrite+timestamp refused\n"); return 1; }
        expect_file(tgt, "OW\n", "#656 overwrite and timestamp together: overwrite wins");
        snprintf(cmd, sizeof cmd, "rm -rf '%s'", real); assert(system(cmd) == 0);
    }
    /* A FIFO at a log name counts as taken: the log goes to NAME.2, with a
     * reader on the FIFO and without one. The FIFO gets no byte. */
    for (int with_root = 1; with_root >= 0; with_root--) {
        for (int reader = 0; reader <= 1; reader++) {
            char log[PATH_MAX + 64], two[PATH_MAX + 80], got[64] = "", nm[16];
            snprintf(nm, sizeof nm, "F%d%d", with_root, reader);
            snprintf(log, sizeof log, "%s/%s.nzlog", ROOT, nm);
            snprintf(two, sizeof two, "%s.2", log);
            assert(mkfifo(log, 0600) == 0);
            int rd = reader ? open(log, O_RDONLY | O_NONBLOCK) : -1;
            begin(with_root, 0);
            unsigned char b[4];
            int32_t dl = (int32_t)strlen(ROOT) + 1;
            put_i32(b, (uint32_t)dl); assert(write(g_fd, b, 4) == 4);
            assert(write(g_fd, ROOT, (size_t)dl) == dl);
            assert(write(g_fd, nm, strlen(nm) + 1) == (ssize_t)strlen(nm) + 1);
            put_i32(b, 1); assert(write(g_fd, b, 4) == 4);
            put_i32(b, 6); assert(write(g_fd, b, 4) == 4);
            assert(write(g_fd, "LOGTXT", 6) == 6);
            put_i32(b, 0); assert(write(g_fd, b, 4) == 4);
            int r = ext_receive_log(&C);
            FILE *o = fopen(two, "rb");
            if (o) { size_t n = fread(got, 1, sizeof got - 1, o); got[n] = 0; fclose(o); }
            char pipe_bytes[16]; ssize_t pn = reader ? read(rd, pipe_bytes, sizeof pipe_bytes) : 0;
            if (r != 0 || strcmp(got, "LOGTXT") || pn > 0) {
                fprintf(stderr, "FAIL #656 FIFO log root=%d reader=%d: .2=[%s] fifo=%zd\n",
                        with_root, reader, got, pn);
                return 1;
            }
            printf("ok #656 FIFO at the log name (root=%d, reader=%d): the log went to .2\n",
                   with_root, reader);
            if (rd >= 0) close(rd);
            close(g_fd); close(C.fd);
            unlink(log); unlink(two);
        }
    }

    /* A log path that does not fit is skipped with a notice, never cut short. */
    {
        static char longdir[PATH_MAX + 200];
        memset(longdir, 'a', sizeof longdir - 1); longdir[0] = '/'; longdir[sizeof longdir - 1] = 0;
        begin(0, 0);
        unsigned char b[4];
        int32_t dl = (int32_t)strlen(longdir) + 1;
        put_i32(b, (uint32_t)dl); assert(write(g_fd, b, 4) == 4);
        assert(write(g_fd, longdir, (size_t)dl) == dl);
        assert(write(g_fd, "LONG", 5) == 5);
        put_i32(b, 1); assert(write(g_fd, b, 4) == 4);
        put_i32(b, 0); assert(write(g_fd, b, 4) == 4);
        int r = ext_receive_log(&C);
        if (r != 0 || C.nnotices != 1 || !strstr(C.notices[C.notice_start], "too long")) {
            fprintf(stderr, "FAIL #656 long log path: r=%d notices=%d\n", r, C.nnotices);
            return 1;
        }
        printf("ok #656 a log path that does not fit is skipped with a notice\n");
        close(g_fd); close(C.fd);
    }
    assert(smartwire_set_unload_overwrite(NULL, 1) == -1);
    unlink(target); rmdir(ROOT);
    return 0;
}
