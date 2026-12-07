/*
 * Live test for #188: timeout and cancel stop a running statement with the
 * NPS CancelRequest, and the connection stays usable.
 *
 *   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
 *   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... ./build/cancel_e2e
 *
 * Light on purpose (NPS 7.2 restarts when a client closes its socket while a
 * query runs): an NZPLSQL WHILE loop of about 5 s, with no table data, is
 * cancelled after about 1 s. The procedure SW188_C_SPIN is dropped at the
 * end. The password is never printed.
 */
#include "smartwire.h"
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static int rc;

/* cond is evaluated ONCE: it may run SQL */
#define CHECK(host, cond, ...) do { int ok_ = (cond); \
    printf("[%s] %s ", host, ok_ ? "ok  " : "FAIL"); \
    printf(__VA_ARGS__); printf("\n"); if (!ok_) rc = 1; } while (0)

static const char *CREATE =
    "CREATE OR REPLACE PROCEDURE SW188_C_SPIN() RETURNS INTEGER LANGUAGE NZPLSQL AS\n"
    "BEGIN_PROC\n"
    "DECLARE\n"
    "  t0 TIMESTAMP;\n"
    "  n INTEGER := 0;\n"
    "BEGIN\n"
    "  t0 := timeofday()::timestamp;\n"
    "  WHILE timeofday()::timestamp < t0 + interval '5 seconds' AND n < 50000000 LOOP\n"
    "    n := n + 1;\n"
    "  END LOOP;\n"
    "  RETURN n;\n"
    "END;\n"
    "END_PROC;";

static long long now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static int exec_ok(smartwire_conn *c, const char *sql)
{
    smartwire_result *r = smartwire_query(c, sql);
    if (r) smartwire_result_free(r);
    return r != NULL;
}

static int select42(smartwire_conn *c)
{
    smartwire_result *r = smartwire_query(c, "SELECT 42");
    int ok = r && smartwire_nrows(r) == 1 && strcmp(smartwire_value(r, 0, 0), "42") == 0;
    if (r) smartwire_result_free(r);
    return ok;
}

static int cancelled_text(const char *e)
{
    return strstr(e, "Query was cancelled") || strstr(e, "Current transaction block is aborted");
}

typedef struct { smartwire_conn *c; int rc; char err[256]; } carg;

static void *canceller(void *p)
{
    carg *a = p;
    struct timespec ts = { 1, 0 };
    nanosleep(&ts, NULL);
    a->rc = smartwire_cancel(a->c, a->err, sizeof a->err);
    return NULL;
}

int main(void)
{
    const char *hosts_env = getenv("SMARTWIRE_TEST_HOSTS");
    const char *user = getenv("SMARTWIRE_TEST_USER");
    const char *pass = getenv("SMARTWIRE_TEST_PASSWORD");
    const char *db = getenv("SMARTWIRE_TEST_DB");
    if (!hosts_env || !*hosts_env || !user || !pass || !db) {
        fprintf(stderr, "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, "
                        "SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB\n");
        return 2;
    }
    char buf[1024];
    snprintf(buf, sizeof buf, "%s", hosts_env);
    for (char *host = strtok(buf, ","); host; host = strtok(NULL, ",")) {
        char err[512] = "";
        smartwire_conn *c = smartwire_connect(host, 5480, db, user, pass, 0, err, sizeof err);
        if (!c) { CHECK(host, 0, "connect: %s", err); continue; }
        if (!exec_ok(c, CREATE)) {
            CHECK(host, 0, "create SW188_C_SPIN: %s", smartwire_error(c));
            smartwire_close(c);
            continue;
        }

        /* 1. timeout after 1 s */
        smartwire_set_query_timeout(c, 1000);
        long long t0 = now_ms();
        int ok = exec_ok(c, "CALL SW188_C_SPIN()");
        long long dt = now_ms() - t0;
        CHECK(host, !ok && strstr(smartwire_error(c), "timed out after 1000 ms") &&
                    cancelled_text(smartwire_error(c)) && dt < 4500,
              "timeout: cancelled after %lld ms: %s", dt, smartwire_error(c));
        smartwire_set_query_timeout(c, 0);
        CHECK(host, select42(c), "after the timeout, SELECT 42 = 42 (%s)", smartwire_error(c));
        CHECK(host, smartwire_transaction_status(c) == SMARTWIRE_TX_IDLE, "transaction status idle");

        /* 2. smartwire_cancel from another thread after 1 s */
        carg a = { c, -9, "" };
        pthread_t t;
        pthread_create(&t, NULL, canceller, &a);
        t0 = now_ms();
        ok = exec_ok(c, "CALL SW188_C_SPIN()");
        dt = now_ms() - t0;
        pthread_join(t, NULL);
        CHECK(host, a.rc == 0 && !ok && cancelled_text(smartwire_error(c)) && dt < 4500,
              "smartwire_cancel (rc %d %s): cancelled after %lld ms: %s",
              a.rc, a.err, dt, smartwire_error(c));
        CHECK(host, select42(c), "after smartwire_cancel, SELECT 42 = 42 (%s)", smartwire_error(c));

        /* clean up */
        CHECK(host, exec_ok(c, "DROP PROCEDURE SW188_C_SPIN()"), "drop SW188_C_SPIN (%s)",
              smartwire_error(c));
        smartwire_result *r = smartwire_query(c,
            "SELECT COUNT(*) FROM _v_object_data WHERE objname LIKE 'SW188_C%'");
        CHECK(host, r && smartwire_nrows(r) == 1 && strcmp(smartwire_value(r, 0, 0), "0") == 0,
              "no SW188_C objects remain (%s)", r ? smartwire_value(r, 0, 0) : smartwire_error(c));
        if (r) smartwire_result_free(r);
        smartwire_close(c);
    }
    printf(rc ? "cancel_e2e: FAILED\n" : "cancel_e2e: all ok\n");
    return rc;
}
