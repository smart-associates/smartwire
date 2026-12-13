/*
 * Live check of batch B2 (not part of `make check`): the parser abort and
 * the load guard against a real appliance. Hosts from SMARTWIRE_TEST_HOSTS
 * (one host per run on NPS 7.2); user, password and database from
 * SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB. Creates
 * ICX_C_B2_T and drops it. Run the NPS 11.2 host FIRST.
 * Build: cc -Iinclude -o build/live_load_guard_b2_e2e test/live_load_guard_b2_e2e.c src/smartwire.c -lssl -lcrypto -ldl -lpthread
 */
#include "smartwire.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>
#include <dirent.h>

static int fails;
static void ok(int c, const char *what, const char *info)
{ printf("%s %s %s\n", c ? "ok  " : "FAIL", what, c ? "" : info); if (!c) fails++; }
static int run(smartwire_conn *c, const char *sql)
{ smartwire_result *r = smartwire_query(c, sql); if (r) smartwire_result_free(r); return r ? 0 : -1; }
static long count(smartwire_conn *c)
{
    smartwire_result *r = smartwire_query(c, "SELECT COUNT(*) FROM ICX_C_B2_T");
    long n = r ? atol(smartwire_value(r, 0, 0)) : -1;
    if (r) smartwire_result_free(r);
    return n;
}
static int files(const char *dir, const char *suffix)
{
    int n = 0;
    DIR *d = opendir(dir);
    struct dirent *e;
    while (d && (e = readdir(d))) {
        size_t l = strlen(e->d_name), s = strlen(suffix);
        if (l >= s && !strcmp(e->d_name + l - s, suffix)) {
            char p[1024]; struct stat st;
            snprintf(p, sizeof p, "%s/%s", dir, e->d_name);
            if (stat(p, &st) == 0 && (st.st_mode & 0777) == 0600) n++;
        }
    }
    if (d) closedir(d);
    return n;
}

int main(void)
{
    char hosts[1024];
    snprintf(hosts, sizeof hosts, "%s", getenv("SMARTWIRE_TEST_HOSTS") ? getenv("SMARTWIRE_TEST_HOSTS") : "");
    if (!*hosts) { puts("SKIP: SMARTWIRE_TEST_HOSTS is not set"); return 2; }
    for (char *h = strtok(hosts, ","); h; h = strtok(NULL, ",")) {
        char work[] = "/tmp/icx_c_b2_XXXXXX";
        if (!mkdtemp(work)) return 1;
        smartwire_opts o; memset(&o, 0, sizeof o);
        o.host = h; o.port = 5480; o.database = getenv("SMARTWIRE_TEST_DB");
        o.user = getenv("SMARTWIRE_TEST_USER"); o.password = getenv("SMARTWIRE_TEST_PASSWORD");
        char err[512];
        smartwire_conn *c = smartwire_connect_opts(&o, err, sizeof err);
        if (!c) { printf("FAIL connect: %s\n", err); fails++; continue; }
        run(c, "DROP TABLE ICX_C_B2_T IF EXISTS");
        run(c, "CREATE TABLE ICX_C_B2_T (i INTEGER)");
        char file[600], sql[1600];
        snprintf(file, sizeof file, "%s/data.csv", work);
        FILE *f;
        const char *tail = "(i INTEGER) USING (REMOTESOURCE 'odbc' DELIMITER '|' MAXERRORS %d LOGDIR '%s')";
        char using_[400];

        /* 1. two good rows and a guard */
        f = fopen(file, "w"); fputs("1\n2\n", f); fclose(f);
        snprintf(using_, sizeof using_, tail, 1, work);
        snprintf(sql, sizeof sql, "INSERT INTO ICX_C_B2_T SELECT * FROM EXTERNAL '%s' %s", file, using_);
        ok(smartwire_load_guard_begin(c, file, work) == 0, "guard begin", smartwire_error(c));
        smartwire_result *r = smartwire_query(c, sql);
        ok(r != NULL, "good load", smartwire_error(c));
        if (r) { ok(smartwire_update_count(c) == 2, "INSERT count 2", ""); smartwire_result_free(r); }
        ok(smartwire_load_guard_end(c) == 1, "served flag 1", "");
        ok(count(c) == 2, "2 rows in the table", "");

        /* 2. parser abort: one bad row, MAXERRORS 1 */
        f = fopen(file, "w"); fputs("5\nbad\n6\n", f); fclose(f);
        snprintf(sql, sizeof sql, "INSERT INTO ICX_C_B2_T SELECT * FROM EXTERNAL '%s' %s", file, using_);
        ok(smartwire_load_guard_begin(c, file, work) == 0, "guard begin 2", smartwire_error(c));
        r = smartwire_query(c, sql);
        ok(r == NULL && !strstr(smartwire_error(c), "connection closed"), "parser abort: error, connection open", smartwire_error(c));
        printf("     (error: %.160s)\n", smartwire_error(c));
        ok(smartwire_load_guard_end(c) == 1, "served flag 1 after the abort", "");
        ok(files(work, ".nzlog") + files(work, ".nzbad") >= 1, "log and bad file in the work dir, mode 0600", "");
        ok(count(c) == 2, "the connection works and the table is unchanged", smartwire_error(c));

        /* 3. the guard: the server asks for another file */
        snprintf(sql, sizeof sql, "INSERT INTO ICX_C_B2_T SELECT * FROM EXTERNAL '/etc/hostname' %s", using_);
        ok(smartwire_load_guard_begin(c, file, work) == 0, "guard begin 3", smartwire_error(c));
        r = smartwire_query(c, sql);
        ok(r == NULL && strstr(smartwire_error(c), "load guard") && !strstr(smartwire_error(c), "connection closed"),
           "guard: another file is refused, connection open", smartwire_error(c));
        ok(smartwire_load_guard_end(c) == 0, "served flag 0", "");
        ok(count(c) == 2, "nothing loaded", "");

        run(c, "DROP TABLE ICX_C_B2_T IF EXISTS");
        smartwire_result *g = smartwire_query(c, "SELECT COUNT(*) FROM _V_TABLE WHERE TABLENAME = 'ICX_C_B2_T'");
        ok(g && !strcmp(smartwire_value(g, 0, 0), "0"), "table dropped", "");
        if (g) smartwire_result_free(g);
        smartwire_close(c);
        snprintf(sql, sizeof sql, "rm -rf %s", work);
        if (system(sql)) {}
    }
    printf(fails ? "FAILED\n" : "ALL OK\n");
    return fails ? 1 : 0;
}
