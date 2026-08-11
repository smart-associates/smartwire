/* Live E2E against both appliance generations: connect+auth, typed
 * real-table decode (dbos), NULL, injection-safe params, external tables. */
#include "smartwire.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int fail_col(const char *host, int i, const char *want, const char *got)
{
    printf("[%s] [FAIL] col%d: want [%s] got [%s]\n", host, i + 1, want,
           got ? got : "<null>");
    return 1;
}

static int run(const char *host)
{
    char err[256];
    smartwire_conn *c = smartwire_connect(host, 5480, "DEVELOPMENT", "admin", "password",
                            0, err, sizeof err);
    if (!c) { printf("[%s] [FAIL] connect: %s\n", host, err); return 1; }

    smartwire_result *r = smartwire_query(c, "DROP TABLE smartwire_e2e_t");    /* may not exist */
    if (r) smartwire_result_free(r);

#define EXEC(sql) do { smartwire_result *_r = smartwire_query(c, sql); \
    if (!_r) { printf("[%s] [FAIL] %s\n  sql: %s\n", host, smartwire_error(c), sql); \
               smartwire_close(c); return 1; } smartwire_result_free(_r); } while (0)

    EXEC("CREATE TABLE smartwire_e2e_t (i1 byteint, i8 bigint, f8 double precision, "
         "num numeric(12,3), big numeric(30,5), b bool, d date, t time, "
         "ts timestamp, ch char(6), vc varchar(20), nvc nvarchar(20), nul int)");
    EXEC("INSERT INTO smartwire_e2e_t VALUES (7, 9000000000, 2.25, 1234.567, "
         "1234567890123456789.98765, true, '2026-07-22', '13:45:06', "
         "'2026-07-22 13:45:06.5', 'ab', 'café €', '数据 €', NULL)");
    if (smartwire_update_count(c) != 1) {
        printf("[%s] [FAIL] insert count %lld\n", host, smartwire_update_count(c));
        smartwire_close(c); return 1;
    }

    r = smartwire_query(c, "SELECT * FROM smartwire_e2e_t");
    if (!r || smartwire_nrows(r) != 1) {
        printf("[%s] [FAIL] select: %s\n", host, smartwire_error(c));
        smartwire_close(c); return 1;
    }
    const char *want[] = { "7", "9000000000", "2.25", "1234.567",
        "1234567890123456789.98765", "true", "2026-07-22", "13:45:06",
        "2026-07-22 13:45:06.5", "ab    ", "café €", "数据 €" };
    for (int i = 0; i < 12; i++) {
        const char *got = smartwire_value(r, 0, i);
        if (!got || strcmp(got, want[i]) != 0) {
            fail_col(host, i, want[i], got);
            smartwire_result_free(r); smartwire_close(c); return 1;
        }
    }
    if (smartwire_value(r, 0, 12) != NULL) {
        printf("[%s] [FAIL] col13 expected NULL\n", host);
        smartwire_result_free(r); smartwire_close(c); return 1;
    }
    smartwire_result_free(r);

    /* injection-safe params */
    const char *params[] = { "o'brien; DROP TABLE x--", "2026" };
    r = smartwire_query_params(c, "SELECT ?::varchar(40) AS a, ?::int AS b", 2, params);
    if (!r || strcmp(smartwire_value(r, 0, 0), "o'brien; DROP TABLE x--") != 0
           || strcmp(smartwire_value(r, 0, 1), "2026") != 0) {
        printf("[%s] [FAIL] params: %s\n", host, r ? "value mismatch" : smartwire_error(c));
        if (r) smartwire_result_free(r);
        smartwire_close(c); return 1;
    }
    smartwire_result_free(r);

    /* external tables round-trip */
    char f[128], sql[512];
    snprintf(f, sizeof f, "/tmp/smartwire_exttab_%s.dat", host);
    for (char *p = f; *p; p++) if (*p == '.') *p = '_';
    memcpy(f + strlen(f) - 4, ".dat", 4);   /* restore extension dot */
    remove(f);
    snprintf(sql, sizeof sql,
        "CREATE EXTERNAL TABLE '%s' USING (REMOTESOURCE 'odbc' DELIMITER '|' "
        "ENCODING 'internal') AS SELECT i8, nvc FROM smartwire_e2e_t", f);
    EXEC(sql);
    r = smartwire_query(c, "DROP TABLE smartwire_e2e_dst");
    if (r) smartwire_result_free(r);
    EXEC("CREATE TABLE smartwire_e2e_dst (i8 bigint, nvc nvarchar(20))");
    snprintf(sql, sizeof sql,
        "INSERT INTO smartwire_e2e_dst SELECT * FROM EXTERNAL '%s' "
        "(i8 bigint, nvc nvarchar(20)) USING (REMOTESOURCE 'odbc' "
        "DELIMITER '|' ENCODING 'internal')", f);
    EXEC(sql);
    r = smartwire_query(c, "SELECT i8, nvc FROM smartwire_e2e_dst");
    if (!r || strcmp(smartwire_value(r, 0, 0), "9000000000") != 0
           || strcmp(smartwire_value(r, 0, 1), "数据 €") != 0) {
        printf("[%s] [FAIL] exttab round-trip\n", host);
        if (r) smartwire_result_free(r);
        smartwire_close(c); return 1;
    }
    smartwire_result_free(r);
    remove(f);

    EXEC("DROP TABLE smartwire_e2e_t");
    EXEC("DROP TABLE smartwire_e2e_dst");
    smartwire_close(c);
    printf("[%s] [OK]\n", host);
    return 0;
#undef EXEC
}

int main(void)
{
    /* Hosts come from the environment so no lab address is committed.
     *   SMARTWIRE_TEST_HOSTS="hostA,hostB" ./live_e2e */
    const char *hosts_env = getenv("SMARTWIRE_TEST_HOSTS");
    if (!hosts_env || !*hosts_env) {
        fprintf(stderr, "set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances\n");
        return 2;
    }
    int rc = 0;
    char buf[1024];
    snprintf(buf, sizeof buf, "%s", hosts_env);
    char *tok = strtok(buf, ",");
    while (tok) {
        rc |= run(tok);
        tok = strtok(NULL, ",");
    }
    return rc;
}
