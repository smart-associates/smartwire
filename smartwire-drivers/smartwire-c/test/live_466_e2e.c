/*
 * Live check for #488 and #466 (not part of `make check`): SET DATESTYLE is
 * refused and a date stays ISO; two unloads to a relative and an absolute
 * name give the rows once. Hosts from SMARTWIRE_TEST_HOSTS; user, password
 * and database from SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
 * SMARTWIRE_TEST_DB. Creates SW466_C and drops it.
 * Build: cc -Iinclude -o build/live_466_e2e test/live_466_e2e.c src/smartwire.c -lssl -lcrypto -ldl -lpthread
 */
#include "smartwire.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int fails;
static void ok(int c, const char *host, const char *what) { printf("%s %s %s\n", c ? "ok  " : "FAIL", host, what); if (!c) fails++; }
static void run(smartwire_conn *c, const char *sql) { smartwire_result *r = smartwire_query(c, sql); if (r) smartwire_result_free(r); else fprintf(stderr, "%s: %s\n", sql, smartwire_error(c)); }

static int lines(const char *p) { FILE *f = fopen(p, "r"); int n = 0, ch; if (!f) return -1; while ((ch = fgetc(f)) != EOF) n += ch == '\n'; fclose(f); return n; }

int main(void)
{
    char hosts[1024]; snprintf(hosts, sizeof hosts, "%s", getenv("SMARTWIRE_TEST_HOSTS") ? getenv("SMARTWIRE_TEST_HOSTS") : "");
    if (!*hosts) { puts("SKIP: SMARTWIRE_TEST_HOSTS is not set"); return 2; }
    int k = 0;
    for (char *h = strtok(hosts, ","); h; h = strtok(NULL, ","), k++) {
        char label[16]; snprintf(label, sizeof label, "host%d", k + 1);
        char dir[] = "/tmp/c466_XXXXXX"; if (!mkdtemp(dir)) return 1;
        smartwire_opts o; memset(&o, 0, sizeof o);
        o.host = h; o.port = 5480; o.database = getenv("SMARTWIRE_TEST_DB");
        o.user = getenv("SMARTWIRE_TEST_USER"); o.password = getenv("SMARTWIRE_TEST_PASSWORD");
        o.local_data_dir = dir;
        char err[512];
        smartwire_conn *c = smartwire_connect_opts(&o, err, sizeof err);
        if (!c) { printf("FAIL %s connect: %s\n", label, err); fails++; continue; }
        smartwire_result *r = smartwire_query(c, "SET DATESTYLE TO 'GERMAN'");
        ok(!r && strstr(smartwire_error(c), "#488"), label, "SET DATESTYLE refused");
        r = smartwire_query(c, "SELECT DATE '2024-03-04'");
        ok(r && strcmp(smartwire_value(r, 0, 0), "2024-03-04") == 0, label, "date still ISO");
        if (r) smartwire_result_free(r);
        run(c, "DROP TABLE SW466_C IF EXISTS");
        run(c, "CREATE TABLE SW466_C (i INTEGER, v VARCHAR(20))");
        run(c, "INSERT INTO SW466_C VALUES (1,'a')"); run(c, "INSERT INTO SW466_C VALUES (2,NULL)"); run(c, "INSERT INTO SW466_C VALUES (3,'c,d')");
        char abs[256], sql[512], p[300];
        snprintf(abs, sizeof abs, "%s/abs.txt", dir);
        const char *names[2] = {"rel.txt", abs};
        for (int i = 0; i < 2; i++) {
            for (int j = 0; j < 2; j++) {
                snprintf(sql, sizeof sql, "CREATE EXTERNAL TABLE '%s' USING (REMOTESOURCE 'odbc' DELIMITER '|' NULLVALUE 'NULL') AS SELECT * FROM SW466_C", names[i]);
                run(c, sql);
            }
            snprintf(p, sizeof p, "%s/%s", dir, i ? "abs.txt" : "rel.txt");
            ok(lines(p) == 3, label, i ? "two unloads to abs.txt give 3 lines" : "two unloads to rel.txt give 3 lines");
            unlink(p);
        }
        run(c, "DROP TABLE SW466_C IF EXISTS");
        smartwire_close(c);
        rmdir(dir);
    }
    return fails ? 1 : 0;
}
