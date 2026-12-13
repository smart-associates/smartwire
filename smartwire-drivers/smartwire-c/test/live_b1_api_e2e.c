/*
 * Live proof of batch B1 (opt-in): smartwire_transaction commit and rollback,
 * the refused COMMIT inside the block, a nested comment with a bound value,
 * and smartwire_callproc. Objects ICX_C_*, dropped at the end.
 * Env: SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../include/smartwire.h"

static int fails;
#define CHECK(cond, ...) do { if (!(cond)) { fails++; printf("FAIL "); printf(__VA_ARGS__); printf("\n"); } \
                              else { printf("ok   "); printf(__VA_ARGS__); printf("\n"); } } while (0)

static void run(smartwire_conn *c, const char *sql)
{
    smartwire_result *r = smartwire_query(c, sql);
    if (!r) printf("note: [%s] failed: %s\n", sql, smartwire_error(c)); else smartwire_result_free(r);
}
static long count(smartwire_conn *c)
{
    smartwire_result *r = smartwire_query(c, "SELECT COUNT(*) FROM ICX_C_T");
    long n = r ? atol(smartwire_value(r, 0, 0)) : -1;
    if (r) smartwire_result_free(r);
    return n;
}
static int ins(smartwire_conn *c, void *a) { (void)a; smartwire_result *r = smartwire_query(c, "INSERT INTO ICX_C_T VALUES (1)"); if (!r) return 1; smartwire_result_free(r); return 0; }
static int ins_fail(smartwire_conn *c, void *a) { ins(c, a); return 5; }
static int ins_commit_sql(smartwire_conn *c, void *a)
{
    int *refused = a;
    ins(c, NULL);
    smartwire_result *r = smartwire_query(c, "/* x */ COMMIT");
    *refused = (r == NULL && smartwire_transaction_status(c) == SMARTWIRE_TX_ACTIVE);
    if (r) smartwire_result_free(r);
    return 0;
}

static int ins_stream_left_open(smartwire_conn *c, void *a)
{
    (void)a;
    ins(c, NULL);
    return smartwire_stream_open(c, "SELECT a FROM ICX_C_T") ? 0 : 1;   /* left open on purpose */
}

int main(void)
{
    if (!getenv("SMARTWIRE_TEST_HOSTS") || !getenv("SMARTWIRE_TEST_USER") ||
        !getenv("SMARTWIRE_TEST_PASSWORD") || !getenv("SMARTWIRE_TEST_DB")) { printf("skip: env not set\n"); return 0; }
    smartwire_opts o; memset(&o, 0, sizeof o); char err[512];
    o.host = getenv("SMARTWIRE_TEST_HOSTS"); o.port = 5480; o.database = getenv("SMARTWIRE_TEST_DB");
    o.user = getenv("SMARTWIRE_TEST_USER"); o.password = getenv("SMARTWIRE_TEST_PASSWORD");
    smartwire_conn *c = smartwire_connect_opts2(&o, sizeof o, 0, err, sizeof err);
    if (!c) { printf("connect failed: %s\n", err); return 1; }
    run(c, "DROP TABLE ICX_C_T IF EXISTS");
    run(c, "DROP PROCEDURE ICX_C_P(INTEGER)");
    run(c, "CREATE TABLE ICX_C_T (a INTEGER)");

    CHECK(smartwire_transaction(c, ins, NULL) == 0 && count(c) == 1, "transaction commit: one row (%s)", smartwire_error(c));
    CHECK(smartwire_transaction(c, ins_fail, NULL) == -1 && count(c) == 1, "transaction rollback: still one row (%s)", smartwire_error(c));
    int refused = 0;
    int rc = smartwire_transaction(c, ins_commit_sql, &refused);
    CHECK(refused == 1 && rc == 0 && count(c) == 2, "COMMIT in the block refused, transaction still active, block commits at its end (rows %ld)", count(c));

    long before = count(c);
    rc = smartwire_transaction(c, ins_stream_left_open, NULL);
    CHECK(rc == 0 && smartwire_transaction_status(c) == SMARTWIRE_TX_IDLE && count(c) == before + 1,
          "stream left open in the block: closed, COMMIT done, tx idle (rc %d, %s)", rc, smartwire_error(c));

    const char *v[] = { "42" };
    smartwire_result *r = smartwire_query_params(c, "SELECT /* a /* ? */ b */ ?", 1, v);
    CHECK(r && strcmp(smartwire_value(r, 0, 0), "42") == 0, "nested comment: one value bound, the '?' in the comment is not (%s)", r ? "" : smartwire_error(c));
    if (r) smartwire_result_free(r);

    run(c, "CREATE OR REPLACE PROCEDURE ICX_C_P(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS BEGIN_PROC "
           "BEGIN RETURN $1 + 1; END; END_PROC;");
    const char *pv[] = { "41" };
    r = smartwire_callproc(c, "ICX_C_P", 1, pv);
    CHECK(r && strcmp(smartwire_value(r, 0, 0), "42") == 0, "callproc: 41 + 1 = 42 (%s)", r ? "" : smartwire_error(c));
    if (r) smartwire_result_free(r);
    CHECK(smartwire_callproc(c, "ICX_C_P; DROP TABLE ICX_C_T", 0, NULL) == NULL && count(c) == 3, "callproc: a bad name is refused, the table is still there");

    run(c, "DROP PROCEDURE ICX_C_P(INTEGER)");
    run(c, "DROP TABLE ICX_C_T IF EXISTS");
    smartwire_close(c);
    printf(fails ? "FAILED\n" : "ALL OK\n");
    return fails ? 1 : 0;
}
