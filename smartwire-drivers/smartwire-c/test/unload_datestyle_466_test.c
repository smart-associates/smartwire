/*
 * Offline test for #466 (an unload replaces the file; a relative name lands
 * in local_data_dir) and #488 (SET DATESTYLE is refused before the send).
 * Unity build with a socketpair as the fake server, like ext_links_test.c.
 * #450 needs no test here: tcp_keepalive is an int field, not a string.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

#include <assert.h>
#include <sys/socket.h>

static smartwire_conn C;
static int g_fd;
static char ROOT[PATH_MAX];

static void begin(int with_root)
{
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    free(C.local_data_dir);
    memset(&C, 0, sizeof C);
    C.fd = sv[0];
    g_fd = sv[1];
    if (with_root) C.local_data_dir = strdup(ROOT);
    C.unload_overwrite = 1;   /* #656: the #466 replace needs the option */
}

static void unload(const char *path, const char *data)
{
    unsigned char skip[26] = {0}, b[4];
    assert(write(g_fd, skip, 26) == 26);
    put_i32(b, (uint32_t)strlen(path));
    assert(write(g_fd, b, 4) == 4);
    assert(write(g_fd, path, strlen(path)) == (ssize_t)strlen(path));
    FILE *f = ext_unload_init(&C);
    if (!f || C.ext_refused) { fprintf(stderr, "FAIL unload %s: %s\n", path, C.err); exit(1); }
    fputs(data, f);
    fclose(f);
    close(g_fd); close(C.fd);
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
    char tmpl[] = "/tmp/sw466_XXXXXX", target[PATH_MAX + 16];
    assert(mkdtemp(tmpl));
    assert(realpath(tmpl, ROOT));
    snprintf(target, sizeof target, "%s/out.txt", ROOT);
    for (int with_root = 1; with_root >= 0; with_root--) {
        FILE *f = fopen(target, "wb"); fputs("OLD-ROW\nOLD-ROW\n", f); fclose(f);
        for (int i = 0; i < 2; i++) { begin(with_root); unload(target, "ROW\n"); }
        expect_file(target, "ROW\n", with_root ? "#466 two unloads, local_data_dir set: one copy"
                                               : "#466 two unloads, no local_data_dir: one copy");
    }
    begin(1);
    unload("rel466.txt", "ROW\n");
    char rel[PATH_MAX + 16];
    snprintf(rel, sizeof rel, "%s/rel466.txt", ROOT);
    expect_file(rel, "ROW\n", "#466 relative unload name resolves against local_data_dir");
    if (access("rel466.txt", F_OK) == 0) { unlink("rel466.txt"); fprintf(stderr, "FAIL wrote in the cwd\n"); return 1; }
    unlink(rel); unlink(target); rmdir(ROOT);

    const char *yes[] = {"SET DATESTYLE TO 'GERMAN'", "set datestyle='SQL, DMY'",
        "  /* c */ Set  DateStyle = ISO", "select 1; SET DATESTYLE TO SQL",
        "SET SESSION DATESTYLE TO 'SQL'", "-- x\nset datestyle to german", NULL};
    const char *no[] = {"select 'SET DATESTYLE TO SQL'", "-- SET DATESTYLE TO SQL\nselect 1",
        "SET TIME ZONE 'UTC'", "select datestyle from t", "select 1 as \"x;set datestyle\"",
        "SHOW DATESTYLE", "select ';'; select 'set datestyle'", NULL};
    for (int i = 0; yes[i]; i++) if (!sw_sets_datestyle(yes[i])) { fprintf(stderr, "FAIL not detected: %s\n", yes[i]); return 1; }
    for (int i = 0; no[i]; i++) if (sw_sets_datestyle(no[i])) { fprintf(stderr, "FAIL false refusal: %s\n", no[i]); return 1; }
    begin(0);
    const char *params[1] = {"x"};
    smartwire_result *r1 = smartwire_query(&C, "SET DATESTYLE TO 'GERMAN'");
    int ok1 = !r1 && strstr(C.err, "DATESTYLE") && strstr(C.err, "#488");
    smartwire_result *r2 = smartwire_query_multi(&C, "select 1; set datestyle to sql");
    smartwire_result *r3 = smartwire_query_params(&C, "set datestyle to ?", 1, params);
    unsigned char b[64];
    ssize_t n = recv(g_fd, b, sizeof b, MSG_DONTWAIT);
    if (!ok1 || r2 || r3 || n > 0) { fprintf(stderr, "FAIL #488 refusal: %s (sent %zd)\n", C.err, n); return 1; }
    printf("ok #488 SET DATESTYLE refused, nothing sent: %s\n", C.err);
    return 0;
}
