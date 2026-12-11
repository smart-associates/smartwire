/*
 * Live proof of #1065 (docs/session-settings.md 9.10.1) on NPS 11.2 ONLY.
 * Never run it on NPS 7.2: it sends cancels. Opt-in: needs
 * SMARTWIRE_TEST_HOSTS (one host), _USER, _PASSWORD, _DB and
 * SMARTWIRE_TEST_ALLOW_CANCEL=1.
 *
 * Unity build (#include the .c): the test shortens the wall-clock bound of a
 * held cancel. The procedure I1065_SPIN is dropped at the end. Small
 * queries only.
 *   1. In a transaction, a timeout on a statement that runs: the cancel
 *      goes out at once (the reader waits on the server).
 *   2. In a transaction, smartwire_cancel() while the complete answer is in
 *      the socket: nothing is sent; the result is complete; COMMIT works.
 *   3. The held cancel goes out at its wall-clock bound, after the answer
 *      is complete: the server aborts the transaction and sends a late
 *      error. The call fails (57014), the transaction is FAILED, the next
 *      statement gives 25P02, COMMIT gives 40000, and the connection is in
 *      step afterwards.
 *   4. The same, but the library does not wait for the late error: the
 *      COMMIT that follows at once is still 40000, never a success.
 *   5. smartwire_cancel_signal() stops a statement that runs.
 */
#include "../src/smartwire.c"

static int fails;
#define CHECK(cond, ...) do { int ok_ = (cond); printf(ok_ ? "ok   " : "FAIL "); printf(__VA_ARGS__); printf("\n"); if (!ok_) fails++; } while (0)

static const char *CREATE =
    "CREATE OR REPLACE PROCEDURE I1065_SPIN() RETURNS INTEGER LANGUAGE NZPLSQL AS\n"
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
static const char *THREE = "SELECT 1 AS V UNION ALL SELECT 2 UNION ALL SELECT 3";

static void sleep_ms(int ms)
{
    struct timespec ts = { ms / 1000, (long)(ms % 1000) * 1000000L };
    nanosleep(&ts, NULL);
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
    smartwire_result_free(r);
    return ok;
}

/* BEGIN, a stream of 3 rows whose answer is complete in the socket, then a
 * held smartwire_cancel(). With pause_ms the caller waits before it reads.
 * Returns the last smartwire_stream_next() result. */
static int held_cancel(smartwire_conn *c, int pause_ms, int *rows)
{
    *rows = 0;
    if (smartwire_begin(c)) { CHECK(0, "BEGIN: %s", smartwire_error(c)); return -9; }
    smartwire_stream *s = smartwire_stream_open(c, THREE);
    if (!s) { CHECK(0, "stream: %s", smartwire_error(c)); return -9; }
    sleep_ms(500);                              /* the whole answer is here */
    char err[256] = "";
    int crc = smartwire_cancel(c, err, sizeof err);
    CHECK(crc == 0 && c->held == 1, "smartwire_cancel is held (rc %d) %s", crc, err);
    sleep_ms(pause_ms);
    int rc;
    while ((rc = smartwire_stream_next(s)) == 1) (*rows)++;
    smartwire_stream_close(s);
    return rc;
}

static void *signal_thread(void *arg)
{
    sleep_ms(1000);
    smartwire_cancel_signal(arg);
    return NULL;
}

int main(void)
{
    if (!getenv("SMARTWIRE_TEST_HOSTS") || !getenv("SMARTWIRE_TEST_USER") ||
        !getenv("SMARTWIRE_TEST_PASSWORD") || !getenv("SMARTWIRE_TEST_DB") ||
        !getenv("SMARTWIRE_TEST_ALLOW_CANCEL")) {
        fprintf(stderr, "set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD, _DB and "
                        "SMARTWIRE_TEST_ALLOW_CANCEL=1 (NPS 11.2 only: the test sends cancels)\n");
        return 2;
    }
    char err[512];
    int rows, rc;
    smartwire_conn *c = smartwire_connect(getenv("SMARTWIRE_TEST_HOSTS"), 5480, getenv("SMARTWIRE_TEST_DB"),
                                          getenv("SMARTWIRE_TEST_USER"), getenv("SMARTWIRE_TEST_PASSWORD"),
                                          0, err, sizeof err);
    CHECK(c != NULL, "login (%s)", c ? "" : err);
    if (!c) return 1;
    CHECK(exec_ok(c, CREATE), "create I1065_SPIN (%s)", smartwire_error(c));

    /* 1. a statement that runs: the timeout cancels at once */
    CHECK(smartwire_begin(c) == 0, "1: BEGIN");
    smartwire_set_query_timeout(c, 1000);
    long long t0 = sw_now_ms();
    int ok = exec_ok(c, "CALL I1065_SPIN()");
    long long dt = sw_now_ms() - t0;
    CHECK(!ok && strstr(smartwire_error(c), "timed out after 1000 ms") && dt < 4500 && !c->closed,
          "1: the running statement is cancelled after %lld ms: %s", dt, smartwire_error(c));
    smartwire_set_query_timeout(c, 0);
    CHECK(smartwire_transaction_status(c) == SMARTWIRE_TX_FAILED, "1: the transaction is FAILED");
    CHECK(smartwire_rollback(c) == 0 && select42(c), "1: ROLLBACK, then SELECT 42 = 42 (%s)", smartwire_error(c));

    /* 2. the complete answer is buffered: the cancel is void */
    rc = held_cancel(c, 0, &rows);
    CHECK(rc == 0 && rows == 3, "2: the stream is complete, 3 rows (rc %d, %d rows) %s", rc, rows,
          smartwire_error(c));
    CHECK(smartwire_transaction_status(c) == SMARTWIRE_TX_ACTIVE && select42(c),
          "2: the transaction is ACTIVE and SELECT 42 = 42 (%s)", smartwire_error(c));
    CHECK(smartwire_commit(c) == 0, "2: COMMIT works (%s)", smartwire_error(c));

    /* 3. the held cancel crosses the complete answer at its bound */
    sw_late_cap_ms = 300;
    rc = held_cancel(c, 1500, &rows);
    snprintf(err, sizeof err, "%s", smartwire_error(c));
    CHECK(rc == -1 && rows == 3 && strstr(err, "after the complete answer") && !c->closed,
          "3: the late error is read at the end of the call (rc %d, %d rows): %s", rc, rows, err);
    CHECK(strcmp(smartwire_sqlstate(c), "57014") == 0, "3: SQLSTATE 57014 (%s)", smartwire_sqlstate(c));
    CHECK(smartwire_transaction_status(c) == SMARTWIRE_TX_FAILED, "3: the transaction is FAILED");
    CHECK(!select42(c) && strstr(smartwire_error(c), "25P02"), "3: the next statement gives 25P02: %s",
          smartwire_error(c));
    CHECK(smartwire_commit(c) == -1 && strcmp(smartwire_sqlstate(c), "40000") == 0,
          "3: COMMIT gives 40000: %s", smartwire_error(c));
    CHECK(select42(c) && select42(c), "3: the connection is in step: SELECT 42 = 42 twice (%s)",
          smartwire_error(c));

    /* 4. no wait for the late error: the COMMIT that follows is still 40000 */
    sw_late_wait_ms = 0;
    rc = held_cancel(c, 1500, &rows);
    CHECK(rows == 3, "4: 3 rows (rc %d) %s", rc, smartwire_error(c));
    rc = smartwire_commit(c);
    CHECK(rc == -1 && strcmp(smartwire_sqlstate(c), "40000") == 0,
          "4: COMMIT after the late abort gives 40000, never success (rc %d): %s", rc, smartwire_error(c));
    CHECK(smartwire_transaction_status(c) == SMARTWIRE_TX_IDLE, "4: no transaction is open");
    CHECK(select42(c) && select42(c), "4: the connection is in step: SELECT 42 = 42 twice (%s)",
          smartwire_error(c));
    sw_late_wait_ms = 500;
    sw_late_cap_ms = 30000;

    /* 5. the signal form */
    pthread_t t;
    pthread_create(&t, NULL, signal_thread, c);
    t0 = sw_now_ms();
    ok = exec_ok(c, "CALL I1065_SPIN()");
    dt = sw_now_ms() - t0;
    pthread_join(t, NULL);
    CHECK(!ok && strstr(smartwire_error(c), "cancelled") && dt < 4500 && !c->closed,
          "5: smartwire_cancel_signal: cancelled after %lld ms: %s", dt, smartwire_error(c));
    CHECK(select42(c), "5: SELECT 42 = 42 (%s)", smartwire_error(c));

    CHECK(exec_ok(c, "DROP PROCEDURE I1065_SPIN()"), "drop I1065_SPIN (%s)", smartwire_error(c));
    smartwire_close(c);
    printf(fails ? "live_1065_e2e: %d FAILED\n" : "live_1065_e2e: all passed\n", fails);
    return fails ? 1 : 0;
}
