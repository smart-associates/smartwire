/*
 * Live check for #663 (not part of `make check`): a query with no FROM gives
 * the same BOOLEAN and VARBINARY value as the table path. Hosts from
 * SMARTWIRE_TEST_HOSTS; user, password and database from SMARTWIRE_TEST_USER,
 * SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB. Creates SW663_C and drops it.
 * Build: cc -Iinclude -o build/live_663_e2e test/live_663_e2e.c src/smartwire.c -lssl -lcrypto -ldl -lpthread
 */
#include "smartwire.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int fails;
static void ok(int c, const char *host, const char *what) { printf("%s %s %s\n", c ? "ok  " : "FAIL", host, what); if (!c) fails++; }
static void run(smartwire_conn *c, const char *sql) { smartwire_result *r = smartwire_query(c, sql); if (r) smartwire_result_free(r); else fprintf(stderr, "%s: %s\n", sql, smartwire_error(c)); }

int main(void)
{
    char hosts[1024]; snprintf(hosts, sizeof hosts, "%s", getenv("SMARTWIRE_TEST_HOSTS") ? getenv("SMARTWIRE_TEST_HOSTS") : "");
    if (!*hosts) { puts("SKIP: SMARTWIRE_TEST_HOSTS is not set"); return 2; }
    int k = 0;
    for (char *h = strtok(hosts, ","); h; h = strtok(NULL, ","), k++) {
        char label[16]; snprintf(label, sizeof label, "host%d", k + 1);
        char err[512];
        smartwire_conn *c = smartwire_connect(h, 5480, getenv("SMARTWIRE_TEST_DB"), getenv("SMARTWIRE_TEST_USER"),
                                              getenv("SMARTWIRE_TEST_PASSWORD"), 0, err, sizeof err);
        if (!c) { printf("FAIL %s connect: %s\n", label, err); fails++; continue; }
        run(c, "DROP TABLE SW663_C IF EXISTS");
        run(c, "CREATE TABLE SW663_C (b boolean, vb varbinary(8)) DISTRIBUTE ON RANDOM");
        run(c, "INSERT INTO SW663_C VALUES (true, hex_to_binary('00ff')::varbinary(8))");
        run(c, "INSERT INTO SW663_C VALUES (false, hex_to_binary('0102')::varbinary(8))");
        smartwire_result *t = smartwire_query(c, "SELECT b, vb FROM SW663_C ORDER BY vb");
        smartwire_result *n = smartwire_query(c, "SELECT true, hex_to_binary('00ff')::varbinary(8)");
        smartwire_result *n2 = smartwire_query(c, "SELECT false, hex_to_binary('0102')::varbinary(8)");
        ok(t && n && n2 && smartwire_nrows(t) == 2, label, "queries ran");
        if (t && n && n2 && smartwire_nrows(t) == 2) {
            /* ORDER BY vb: 0102 first (false), then 00ff or the reverse. Match by value. */
            for (int i = 0; i < 2; i++) {
                smartwire_result *x = smartwire_value_len(t, i, 1) == 2 && smartwire_value(t, i, 1)[0] == 0 ? n : n2;
                ok(strcmp(smartwire_value(t, i, 0), smartwire_value(x, 0, 0)) == 0, label, "boolean equals table path");
                ok(smartwire_value_len(t, i, 1) == smartwire_value_len(x, 0, 1) &&
                   memcmp(smartwire_value(t, i, 1), smartwire_value(x, 0, 1), 2) == 0, label, "varbinary equals table path");
            }
        }
        if (t) smartwire_result_free(t);
        if (n) smartwire_result_free(n);
        if (n2) smartwire_result_free(n2);
        run(c, "DROP TABLE SW663_C IF EXISTS");
        smartwire_close(c);
    }
    puts(fails ? "FAILED" : "all ok");
    return fails ? 1 : 0;
}
