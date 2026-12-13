/*
 * Batch B2 (bulk load): the parser abort and the load guard of the library.
 *
 *   1. PARSER ABORT: 'x', 'e', 'E', 'Z' ends the statement with the server
 *      error, the library reads on to 'Z' and keeps the connection.
 *   2. DRAIN: after a boundary failure the drain reads 'x', 'e' and a late
 *      'l' to 'Z' (it never closes the socket in the middle of an answer).
 *   3. FILE GUARD: with smartwire_load_guard_begin() the server reads only
 *      the load's own file; another file, a link or an unload is refused and
 *      nothing is served or written.
 *   4. LOG PLACE: the server logs go to the work directory (mode 0600), not
 *      to local_data_dir and not to the directory that the server names. A
 *      log that cannot be written never fails the load.
 *   5. SERVED: smartwire_load_guard_end() tells whether the file was read.
 *
 * Unity build with a socketpair fake server (test/fake_wire_981.h).
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"
#include "fake_wire_981.h"

#include <sys/stat.h>
#include <dirent.h>

static void raw_be32(int v) { unsigned char b[4]; put_be32(b, v); q_put(b, 4); }
static void raw_z4(void) { static const unsigned char z[4]; q_put(z, 4); }

/* 'l': marker, pad, name, host version, format, block size */
static void fr_l(const char *path)
{
    q_put("l", 1); raw_z4(); raw_z4();
    q_put(path, strlen(path) + 1);
    raw_be32(1); raw_be32(0); raw_be32(16384);
}
/* 'x': marker + 4 bytes */
static void fr_x(void) { q_put("x", 1); raw_z4(); raw_z4(); }
/* 'e': marker, dir, name, type 1, one block, end */
static void fr_e(const char *dir, const char *name, const char *data)
{
    q_put("e", 1); raw_z4();
    raw_be32((int)strlen(dir) + 1); q_put(dir, strlen(dir) + 1);
    q_put(name, strlen(name) + 1);
    raw_be32(1);
    raw_be32((int)strlen(data)); q_put(data, strlen(data));
    raw_be32(0);
}

static int count_files(const char *dir)
{
    int n = 0;
    DIR *d = opendir(dir);
    struct dirent *e;
    while (d && (e = readdir(d))) if (e->d_name[0] != '.') n++;
    if (d) closedir(d);
    return n;
}
static char *slurp(const char *path)
{
    static char buf[4096];
    buf[0] = 0;
    FILE *f = fopen(path, "r");
    if (f) { size_t n = fread(buf, 1, sizeof buf - 1, f); buf[n] = 0; fclose(f); }
    return buf;
}
/* what the client wrote to the server since the last call */
static char *client_bytes(void)
{
    static char raw[1 << 16];
    size_t n = 0;
    int fl = fcntl(g_fd, F_GETFL);
    fcntl(g_fd, F_SETFL, fl | O_NONBLOCK);
    ssize_t r;
    while (n < sizeof raw - 1 && (r = read(g_fd, raw + n, sizeof raw - 1 - n)) > 0) n += (size_t)r;
    fcntl(g_fd, F_SETFL, fl);
    for (size_t i = 0; i < n; i++) if (!raw[i]) raw[i] = '.';
    raw[n] = 0;
    return raw;
}

static void after_ok(const char *what)
{
    answer_select1();
    smartwire_result *r = smartwire_query(&C, "SELECT 1");
    CHECK(r != NULL && !C.closed, "%s: the next query works (%s)", what, smartwire_error(&C));
    if (r) smartwire_result_free(r);
}

int main(void)
{
    char T[] = "/tmp/load_guard_b2.XXXXXX";
    assert(mkdtemp(T));
    char work[PATH_MAX * 2], own[PATH_MAX * 2], secret[PATH_MAX * 2], other[PATH_MAX * 2], link[PATH_MAX * 2];
    snprintf(work, sizeof work, "%s/work", T);
    snprintf(other, sizeof other, "%s/other", T);
    assert(mkdir(work, 0700) == 0 && mkdir(other, 0700) == 0);
    snprintf(own, sizeof own, "%s/load.csv", work);
    snprintf(secret, sizeof secret, "%s/secret.txt", T);
    snprintf(link, sizeof link, "%s/link.csv", work);
    FILE *f = fopen(own, "w"); fputs("OWNROWS\n", f); fclose(f);
    f = fopen(secret, "w"); fputs("SECRET-B2\n", f); fclose(f);
    assert(symlink(secret, link) == 0);

    /* 1. PARSER ABORT: 'x', 'e', 'E', 'Z' */
    begin_conn();
    fr_x();
    fr_e("/nonexistent-dir", "ABORT.DB", "Found bad records\n");
    frame_E("ERROR:  External Table : count of bad input rows reached maxerrors limit\n");
    frame_Z();
    smartwire_result *r = smartwire_query(&C, "INSERT INTO T SELECT * FROM EXTERNAL 'x'");
    CHECK(r == NULL && strstr(smartwire_error(&C), "maxerrors limit") && !C.closed && C.fd >= 0,
          "parser abort: the server error is raised and the connection stays (%s)", smartwire_error(&C));
    CHECK(!strstr(smartwire_error(&C), "connection closed"), "parser abort: no close text");
    after_ok("parser abort");
    end_conn();

    /* 1b. 'x' and 'Z' with no 'E': still a failure */
    begin_conn();
    fr_x(); frame_Z();
    r = smartwire_query(&C, "INSERT INTO T SELECT * FROM EXTERNAL 'x'");
    CHECK(r == NULL && strstr(smartwire_error(&C), "parser abort") && !C.closed,
          "'x' without 'E': an error, never a success (%s)", smartwire_error(&C));
    end_conn();

    /* 2. DRAIN after a boundary failure ('K' has no place in an answer) */
    begin_conn();
    frame('K', "\0\0\0\0\0\0\0\0", 8);
    fr_x();
    fr_e("/nonexistent-dir", "DRAIN.DB", "log\n");
    fr_l(secret);
    frame_E("ERROR:  Query was cancelled\n");
    frame_Z();
    r = smartwire_query(&C, "SELECT 1");
    CHECK(r == NULL && !C.closed && C.fd >= 0,
          "drain: 'x', 'e' and a late 'l' are read to 'Z', the connection stays (%s)", smartwire_error(&C));
    CHECK(!strstr(client_bytes(), "SECRET-B2"), "drain: the late file request serves nothing");
    after_ok("drain");
    end_conn();

    /* 3a. FILE GUARD: the server asks for another file */
    begin_conn();
    CHECK(smartwire_load_guard_begin(&C, own, work) == 0, "guard begin (%s)", smartwire_error(&C));
    fr_l(secret); fr_x(); fr_e("/tmp", "G.DB", "bad\n");
    frame_E("ERROR:  External Table : file error\n"); frame_Z();
    r = smartwire_query(&C, "INSERT INTO T SELECT * FROM EXTERNAL 'x'");
    CHECK(r == NULL && strstr(smartwire_error(&C), "load guard") && !C.closed,
          "guard: a request for another file fails the load (%s)", smartwire_error(&C));
    CHECK(!strstr(client_bytes(), "SECRET-B2"), "guard: the other file is not served");
    CHECK(smartwire_load_guard_end(&C) == 0, "guard: served flag is 0");
    end_conn();

    /* 3b. FILE GUARD: a link to another file */
    begin_conn();
    CHECK(smartwire_load_guard_begin(&C, own, work) == 0, "guard begin");
    fr_l(link); fr_x(); frame_E("ERROR:  x\n"); frame_Z();
    r = smartwire_query(&C, "INSERT INTO T SELECT * FROM EXTERNAL 'x'");
    CHECK(r == NULL && strstr(smartwire_error(&C), "load guard"), "guard: a link is refused (%s)", smartwire_error(&C));
    CHECK(!strstr(client_bytes(), "SECRET-B2"), "guard: a link serves nothing");
    smartwire_load_guard_end(&C);
    end_conn();

    /* 3c. FILE GUARD: an unload */
    char unl[PATH_MAX * 2];
    snprintf(unl, sizeof unl, "%s/unloaded.txt", other);
    begin_conn();
    CHECK(smartwire_load_guard_begin(&C, own, work) == 0, "guard begin");
    q_put("u", 1); raw_z4();
    { unsigned char z26[26] = {0}; q_put(z26, 26); }
    raw_be32((int)strlen(unl)); q_put(unl, strlen(unl));
    q_put("U", 1); raw_z4(); raw_z4();
    raw_be32(EXTAB_DATA); raw_be32(4); q_put("DATA", 4); raw_be32(EXTAB_DONE);
    frame_C("INSERT 0 1"); frame_Z();
    r = smartwire_query(&C, "INSERT INTO T SELECT * FROM EXTERNAL 'x'");
    CHECK(r == NULL && strstr(smartwire_error(&C), "load guard") && !C.closed,
          "guard: an unload fails the load (%s)", smartwire_error(&C));
    CHECK(access(unl, F_OK) != 0, "guard: the unload file was not created");
    smartwire_load_guard_end(&C);
    end_conn();

    /* 6. DRAIN LOG: with no guard and no local_data_dir the drain writes no log */
    char dlog[PATH_MAX * 2];
    snprintf(dlog, sizeof dlog, "%s/other", T);
    begin_conn();
    frame('K', "\0\0\0\0\0\0\0\0", 8);
    fr_e(dlog, "DRAINLOG", "SHOULD-NOT-BE-WRITTEN\n");
    frame_E("ERROR:  Query was cancelled\n");
    frame_Z();
    r = smartwire_query(&C, "SELECT 1");
    CHECK(r == NULL && !C.closed, "drain log: the drain ends and the connection stays (%s)", smartwire_error(&C));
    snprintf(dlog, sizeof dlog, "%s/other/DRAINLOG.nzlog", T);
    CHECK(access(dlog, F_OK) != 0, "drain log: no file appears in the directory the server named");
    end_conn();

    /* 7. LOG BLOCK CAP: a 2^31-1 block length is an error, never a malloc */
    begin_conn();
    raw_be32(2); q_put("/", 2); q_put("N", 2); raw_be32(1);
    raw_be32(0x7fffffff);
    CHECK(ext_receive_log(&C) == -1 && strstr(C.err, "bad log block length"),
          "log cap: a block length of 2^31-1 is refused (%s)", C.err);
    end_conn();
    begin_conn();
    raw_be32(2); q_put("/", 2); q_put("N", 2); raw_be32(1);
    raw_be32(0x7fffffff);
    CHECK(ext_skip_log(&C) == -1 && strstr(C.err, "bad log block length"),
          "log cap (drain): a block length of 2^31-1 is refused (%s)", C.err);
    end_conn();

    /* 8. GUARDED LOAD with a bad block size: the server gets the ERROR frame */
    begin_conn();
    CHECK(smartwire_load_guard_begin(&C, own, work) == 0, "guard begin");
    q_put("l", 1); raw_z4(); raw_z4();
    q_put(own, strlen(own) + 1);
    raw_be32(1); raw_be32(0); raw_be32(0);              /* block size 0 */
    fr_x(); frame_E("ERROR:  External Table : file error\n"); frame_Z();
    r = smartwire_query(&C, "INSERT INTO T SELECT * FROM EXTERNAL 'x'");
    CHECK(r == NULL && strstr(smartwire_error(&C), "bad block size") && !C.closed,
          "guarded load: a bad block size fails the load, the connection stays (%s)", smartwire_error(&C));
    CHECK(strstr(client_bytes(), "ER.\x02OR") != NULL, "guarded load: the server got the ERROR frame");
    smartwire_load_guard_end(&C);
    end_conn();

    /* 4 and 5. The own file is served; the log goes to the work dir */
    char lg[PATH_MAX * 2];
    snprintf(lg, sizeof lg, "%s/OWN.DB.nzlog", work);
    char ldd[PATH_MAX * 2], lg2[PATH_MAX * 2];
    snprintf(ldd, sizeof ldd, "%s/ldd", T);
    assert(mkdir(ldd, 0700) == 0);
    int before_other = count_files(other);
    begin_conn();
    C.local_data_dir = strdup(ldd);
    CHECK(smartwire_load_guard_begin(&C, own, work) == 0, "guard begin");
    fr_l(own);
    fr_e("/tmp", "OWN.DB", "LOGTEXT\n");
    frame_C("INSERT 0 1"); frame_Z();
    r = smartwire_query(&C, "INSERT INTO T SELECT * FROM EXTERNAL 'x'");
    CHECK(r != NULL, "guard: the own file loads (%s)", smartwire_error(&C));
    if (r) smartwire_result_free(r);
    CHECK(strstr(client_bytes(), "OWNROWS") != NULL, "guard: the own file went to the server");
    struct stat st;
    CHECK(stat(lg, &st) == 0 && (st.st_mode & 0777) == 0600 && !strcmp(slurp(lg), "LOGTEXT\n"),
          "log: written in the work dir with mode 0600");
    CHECK(count_files(ldd) == 0, "log: nothing in local_data_dir");
    CHECK(count_files(other) == before_other, "log: nothing elsewhere");
    CHECK(smartwire_load_guard_end(&C) == 1, "served: the flag is 1");
    free(C.local_data_dir); C.local_data_dir = NULL;
    end_conn();

    /* 4b. A log name that exists is never replaced; a log that cannot be
     * written never fails the load */
    begin_conn();
    CHECK(smartwire_load_guard_begin(&C, own, work) == 0, "guard begin");
    fr_l(own);
    fr_e("/tmp", "OWN.DB", "SECOND\n");
    fr_e("/tmp", "", "NONAME\n");
    frame_C("INSERT 0 1"); frame_Z();
    r = smartwire_query(&C, "INSERT INTO T SELECT * FROM EXTERNAL 'x'");
    CHECK(r != NULL, "log: a log with no name is skipped, the load stays a success (%s)", smartwire_error(&C));
    if (r) smartwire_result_free(r);
    CHECK(!strcmp(slurp(lg), "LOGTEXT\n"), "log: the first log is not replaced");
    snprintf(lg2, sizeof lg2, "%s/OWN.DB.nzlog.2", work);
    CHECK(!strcmp(slurp(lg2), "SECOND\n"), "log: the second log goes to a new name");
    smartwire_load_guard_end(&C);
    end_conn();

    /* 5. SERVED: a statement that never reads the file */
    begin_conn();
    CHECK(smartwire_load_guard_begin(&C, own, work) == 0, "guard begin");
    frame_C("INSERT 0 1"); frame_Z();
    r = smartwire_query(&C, "INSERT INTO T SELECT * FROM EXTERNAL 'x'");
    if (r) smartwire_result_free(r);
    CHECK(smartwire_load_guard_end(&C) == 0, "served: a file the server never read gives 0");
    CHECK(smartwire_load_guard_end(&C) == -1, "guard end without a guard gives -1");
    CHECK(smartwire_load_guard_begin(&C, secret, "/nonexistent-dir") == -1, "guard begin: a missing work dir is refused");
    CHECK(smartwire_load_guard_begin(&C, link, work) == -1, "guard begin: a link as the load file is refused");
    end_conn();

    char cmd[PATH_MAX + 16];
    snprintf(cmd, sizeof cmd, "rm -rf %s", T);
    if (system(cmd)) {}
    printf(failures ? "FAILED\n" : "ALL OK\n");
    return failures ? 1 : 0;
}
