/*
 * Live check for #635 (not part of `make check`): smartwire_update_count()
 * after one smartwire_query() of "INSERT 3 rows; UPDATE 2 rows; SELECT 1" is
 * the total, 5. Hosts from SMARTWIRE_TEST_HOSTS; user, password and database
 * from SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB.
 * Creates SW635_C and drops it.
 * Build: cc -Iinclude -o build/live_635_e2e test/live_635_e2e.c src/smartwire.c -lssl -lcrypto -ldl -lpthread
 */
#include "smartwire.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int fails;
static void ok(int c, const char *host, const char *what, long long v)
{ printf("%s %s %s [%lld]\n", c ? "ok  " : "FAIL", host, what, v); if (!c) fails++; }
static long long run(smartwire_conn *c, const char *sql)
{
    smartwire_result *r = smartwire_query(c, sql);
    long long n = smartwire_update_count(c);
    if (r) smartwire_result_free(r); else fprintf(stderr, "%s: %s\n", sql, smartwire_error(c));
    return n;
}

int main(void)
{
    char hosts[1024]; snprintf(hosts, sizeof hosts, "%s", getenv("SMARTWIRE_TEST_HOSTS") ? getenv("SMARTWIRE_TEST_HOSTS") : "");
    if (!*hosts) { puts("SKIP: SMARTWIRE_TEST_HOSTS is not set"); return 2; }
    int k = 0;
    for (char *h = strtok(hosts, ","); h; h = strtok(NULL, ","), k++) {
        char label[16]; snprintf(label, sizeof label, "host%d", k + 1);
        smartwire_opts o; memset(&o, 0, sizeof o);
        o.host = h; o.port = 5480; o.database = getenv("SMARTWIRE_TEST_DB");
        o.user = getenv("SMARTWIRE_TEST_USER"); o.password = getenv("SMARTWIRE_TEST_PASSWORD");
        char err[512];
        smartwire_conn *c = smartwire_connect_opts(&o, err, sizeof err);
        if (!c) { printf("FAIL %s connect: %s\n", label, err); fails++; continue; }
        run(c, "DROP TABLE SW635_C IF EXISTS");
        run(c, "CREATE TABLE SW635_C (id INT, v INT) DISTRIBUTE ON (id)");
        long long n = run(c, "INSERT INTO SW635_C SELECT 1,0 UNION ALL SELECT 2,0 UNION ALL SELECT 3,0; UPDATE SW635_C SET v=9 WHERE id<3; SELECT 1");
        ok(n == 5, label, "insert 3 + update 2 + select 1 gives the total 5", n);
        n = run(c, "SELECT 1; SELECT 2");
        ok(n == -1, label, "selects only keep -1", n);
        run(c, "DROP TABLE SW635_C IF EXISTS");
        smartwire_close(c);
    }
    return fails ? 1 : 0;
}
