/*
 * Live proof of #1024 on one lab appliance. Opt-in: needs
 * SMARTWIRE_TEST_HOSTS (one host), _USER, _PASSWORD and _DB.
 *
 * The library sends SET CLIENT_VERSION = 'Release 12.0.5.0' as the first
 * session statement. Without it, NPS 11.2 refuses JSON, JSONB and JSONPATH
 * columns ("Client does not support JSON datatype").
 *   - Every server: the login works and SHOW CLIENT_VERSION gives the text.
 *   - A server with JSON (NPS 11.2): one table per type (three JSON columns
 *     in one table exceed the record size limit), I1033_J, I1033_JB and
 *     I1033_JP, two rows each, one of them NULL; SELECT * reads the value
 *     and the NULL. The tables are dropped at the end. Small data.
 *   - A server with no JSON type (NPS 7.2): CREATE TABLE fails with a
 *     server error, and the test reports the JSON part as not applicable.
 */
#include "smartwire.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int fails;
#define CHECK(cond, ...) do { int ok_ = (cond); printf(ok_ ? "ok   " : "FAIL "); printf(__VA_ARGS__); printf("\n"); if (!ok_) fails++; } while (0)

static void drop(smartwire_conn *c, const char *t)
{
    char sql[128];
    snprintf(sql, sizeof sql, "DROP TABLE %s IF EXISTS", t);
    smartwire_result_free(smartwire_query(c, sql));
}

int main(void)
{
    if (!getenv("SMARTWIRE_TEST_HOSTS") || !getenv("SMARTWIRE_TEST_USER") ||
        !getenv("SMARTWIRE_TEST_PASSWORD") || !getenv("SMARTWIRE_TEST_DB")) {
        fprintf(stderr, "set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD and _DB\n");
        return 2;
    }
    smartwire_opts o; memset(&o, 0, sizeof o);
    o.host = getenv("SMARTWIRE_TEST_HOSTS"); o.port = 5480; o.database = getenv("SMARTWIRE_TEST_DB");
    o.user = getenv("SMARTWIRE_TEST_USER"); o.password = getenv("SMARTWIRE_TEST_PASSWORD");
    char err[512];
    smartwire_conn *c = smartwire_connect_opts2(&o, sizeof o, 0, err, sizeof err);
    CHECK(c != NULL, "login (%s)", c ? "" : err);
    if (!c) return 1;
    smartwire_result *r = smartwire_query_multi(c, "SHOW CLIENT_VERSION");
    /* NPS answers SHOW with a NOTICE, not with a row. */
    int nn = smartwire_notice_count(c);
    const char *last = nn > 0 ? smartwire_notice(c, nn - 1) : "";
    CHECK(strstr(last, "Release 12.0.5.0") != NULL, "SHOW CLIENT_VERSION: [%s]", last);
    smartwire_result_free(r);

    static const struct { const char *table, *type, *value; } T[] = {
        { "I1033_J",  "JSON",     "{\"a\":1}" },
        { "I1033_JB", "JSONB",    "{\"a\": 1}" },
        { "I1033_JP", "JSONPATH", "$.\"a\"" },
    };
    for (size_t i = 0; i < 3; i++) {
        drop(c, T[i].table);
        char sql[256];
        snprintf(sql, sizeof sql, "CREATE TABLE %s (K INT, V %s) DISTRIBUTE ON RANDOM", T[i].table, T[i].type);
        r = smartwire_query(c, sql);
        if (!r) {
            printf("n/a  %s: this server has no %s type (%s)\n", T[i].table, T[i].type, smartwire_error(c));
            continue;
        }
        smartwire_result_free(r);
        snprintf(sql, sizeof sql, "INSERT INTO %s VALUES (1, '%s')", T[i].table, T[i].value);
        smartwire_result_free(smartwire_query(c, sql));
        snprintf(sql, sizeof sql, "INSERT INTO %s VALUES (2, NULL)", T[i].table);
        smartwire_result_free(smartwire_query(c, sql));
        snprintf(sql, sizeof sql, "SELECT * FROM %s ORDER BY K", T[i].table);
        r = smartwire_query(c, sql);
        CHECK(r && smartwire_nrows(r) == 2 && smartwire_value(r, 0, 1) &&
              strlen(smartwire_value(r, 0, 1)) > 0 && smartwire_value(r, 1, 1) == NULL,
              "%s: SELECT * gives 2 rows, value [%s] (oid %d), NULL (%s)", T[i].type,
              r && smartwire_nrows(r) > 0 ? smartwire_value(r, 0, 1) : "",
              r ? smartwire_col_oid(r, 1) : 0, r ? "" : smartwire_error(c));
        smartwire_result_free(r);
        drop(c, T[i].table);
    }
    r = smartwire_query(c, "SELECT 1");
    CHECK(r && strcmp(smartwire_value(r, 0, 0), "1") == 0, "the connection stays usable");
    smartwire_result_free(r);
    smartwire_close(c);
    printf(fails ? "live_1024_json_e2e: %d FAILED\n" : "live_1024_json_e2e: all passed\n", fails);
    return fails ? 1 : 0;
}
