/*
 * Live proof of #981 on one lab appliance. Opt-in: needs
 * SMARTWIRE_TEST_HOSTS (one host), _USER, _PASSWORD and _DB.
 *
 * Table I981_T in the test database, dropped at the end. Small data.
 *   - transactions: begin/commit/rollback, the 25001 and 25P01 refusals,
 *     commit of a FAILED transaction (40000);
 *   - batch: 1200 sets in BEGIN ... COMMIT (2 messages), a failed set rolls
 *     back every set, a batch in the caller's transaction;
 *   - prepared statement reuse, a stream with parameters;
 *   - typed accessors on table rows and text rows.
 */
#include "smartwire.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static int fails;
/* cond is evaluated once: it may hold a call with a side effect */
#define CHECK(cond, ...) do { int ok_ = (cond); printf(ok_ ? "ok   " : "FAIL "); printf(__VA_ARGS__); printf("\n"); if (!ok_) fails++; } while (0)

static smartwire_conn *c;

static long long count_rows(void)
{
    smartwire_result *r = smartwire_query(c, "SELECT COUNT(*) FROM I981_T");
    long long n = -1;
    if (!r || smartwire_get_int64(r, 0, 0, &n) != SMARTWIRE_OK) n = -1;
    smartwire_result_free(r);
    return n;
}

static double now_s(void)
{
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + t.tv_nsec / 1e9;
}

int main(void)
{
    if (!getenv("SMARTWIRE_TEST_HOSTS") || !getenv("SMARTWIRE_TEST_USER") ||
        !getenv("SMARTWIRE_TEST_PASSWORD") || !getenv("SMARTWIRE_TEST_DB")) {
        fprintf(stderr, "set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD and _DB\n");
        return 2;
    }
    char err[512];
    smartwire_opts o; memset(&o, 0, sizeof o);
    o.host = getenv("SMARTWIRE_TEST_HOSTS"); o.port = 5480; o.database = getenv("SMARTWIRE_TEST_DB");
    o.user = getenv("SMARTWIRE_TEST_USER"); o.password = getenv("SMARTWIRE_TEST_PASSWORD");
    c = smartwire_connect_opts2(&o, sizeof o, 0, err, sizeof err);
    if (!c) { printf("FAIL connect: %s\n", err); return 1; }
    smartwire_result_free(smartwire_query(c, "DROP TABLE I981_T IF EXISTS"));
    smartwire_result *r = smartwire_query(c, "CREATE TABLE I981_T (K INT, V VARCHAR(20), D DOUBLE PRECISION, "
                                             "N NUMERIC(10,2), B BOOLEAN, DT DATE, TS TIMESTAMP, TM TIME) "
                                             "DISTRIBUTE ON RANDOM");
    CHECK(r != NULL, "create I981_T (%s)", r ? "" : smartwire_error(c));
    smartwire_result_free(r);

    /* ---- transactions ---- */
    CHECK(smartwire_commit(c) == -1 && strcmp(smartwire_sqlstate(c), "25P01") == 0,
          "commit with no transaction: 25P01 (%s)", smartwire_error(c));
    CHECK(smartwire_begin(c) == 0 && smartwire_transaction_status(c) == SMARTWIRE_TX_ACTIVE, "begin");
    CHECK(smartwire_begin(c) == -1 && strcmp(smartwire_sqlstate(c), "25001") == 0, "second begin: 25001");
    smartwire_result_free(smartwire_query(c, "INSERT INTO I981_T (K) VALUES (-1)"));
    CHECK(smartwire_rollback(c) == 0 && smartwire_transaction_status(c) == SMARTWIRE_TX_IDLE, "rollback");
    CHECK(count_rows() == 0, "the rolled-back row is gone");
    CHECK(smartwire_begin(c) == 0, "begin 2");
    smartwire_result_free(smartwire_query(c, "INSERT INTO I981_T (K) VALUES (-2)"));
    CHECK(smartwire_commit(c) == 0 && count_rows() == 1, "commit keeps the row");
    CHECK(smartwire_begin(c) == 0, "begin 3");
    r = smartwire_query(c, "SELECT 1/0");
    CHECK(!r && smartwire_transaction_status(c) == SMARTWIRE_TX_FAILED, "a server error fails the transaction");
    CHECK(smartwire_commit(c) == -1 && strcmp(smartwire_sqlstate(c), "40000") == 0 &&
          smartwire_transaction_status(c) == SMARTWIRE_TX_IDLE,
          "commit of a FAILED transaction: 40000, rolled back (%s)", smartwire_error(c));
    CHECK(smartwire_rollback(c) == 0, "rollback with no transaction: 0");
    smartwire_result_free(smartwire_query(c, "DELETE FROM I981_T"));

    /* ---- batch: 1200 sets, 2 messages ---- */
    enum { N = 1200 };
    static char kv[N][12], vv[N][16];
    static const char *sets[N * 2];
    for (int i = 0; i < N; i++) {
        snprintf(kv[i], sizeof kv[i], "%d", i + 1);
        snprintf(vv[i], sizeof vv[i], "v'%d", i + 1);   /* a quote in every value */
        sets[2 * i] = kv[i]; sets[2 * i + 1] = vv[i];
    }
    smartwire_stmt *st = smartwire_prepare(c, "INSERT INTO I981_T (K, V) VALUES (?, ?)");
    CHECK(st && smartwire_stmt_nparams(st) == 2, "prepare the INSERT");
    static long long counts[N];
    int bad = -9;
    double t0 = now_s();
    int rc = smartwire_execute_batch(c, st, N, sets, counts, &bad);
    double dt = now_s() - t0;
    CHECK(rc == 0 && bad == 0 && counts[0] == 1 && counts[N - 1] == 1 && smartwire_update_count(c) == N,
          "batch of %d sets in %.2f s (%s)", N, dt, rc ? smartwire_error(c) : "");
    CHECK(count_rows() == N && smartwire_transaction_status(c) == SMARTWIRE_TX_IDLE,
          "the %d rows are committed", N);
    r = smartwire_query(c, "SELECT V FROM I981_T WHERE K = 7");
    CHECK(r && strcmp(smartwire_value(r, 0, 0), "v'7") == 0, "a bound quote is stored as data");
    smartwire_result_free(r);

    /* a failed set rolls back every set */
    const char *bad_sets[] = {"5001", "a", "5002", "b", "not a number", "c", "5004", "d"};
    rc = smartwire_execute_batch(c, st, 4, bad_sets, counts, &bad);
    CHECK(rc == -1 && bad == 3 && counts[0] == -1 &&
          strncmp(smartwire_error(c), "batch: parameter set 3 of 4 failed (all sets are rolled back", 60) == 0,
          "a bad set 3: named, all rolled back (%s) [SQLSTATE %s]", smartwire_error(c), smartwire_sqlstate(c));
    CHECK(count_rows() == N && smartwire_transaction_status(c) == SMARTWIRE_TX_IDLE,
          "no row of the failed batch is stored");

    /* a batch in the caller's transaction, rolled back by the caller */
    const char *t_sets[] = {"6001", "x", "6002", "y"};
    CHECK(smartwire_begin(c) == 0, "begin for the batch");
    rc = smartwire_execute_batch(c, st, 2, t_sets, NULL, &bad);
    CHECK(rc == 0 && smartwire_transaction_status(c) == SMARTWIRE_TX_ACTIVE,
          "batch in the caller's transaction leaves it open");
    CHECK(smartwire_rollback(c) == 0 && count_rows() == N, "the caller's rollback removes the batch rows");
    smartwire_stmt_free(st);

    /* ---- prepared statement reuse and a stream with parameters ---- */
    st = smartwire_prepare(c, "SELECT V FROM I981_T WHERE K = ?");
    const char *k1[] = {"10"}, *k2[] = {"20"};
    r = smartwire_stmt_execute(c, st, 1, k1);
    CHECK(r && strcmp(smartwire_value(r, 0, 0), "v'10") == 0, "execute 1 of the prepared SELECT");
    smartwire_result_free(r);
    r = smartwire_stmt_execute(c, st, 1, k2);
    CHECK(r && strcmp(smartwire_value(r, 0, 0), "v'20") == 0, "execute 2 of the same statement");
    smartwire_result_free(r);
    smartwire_stmt_free(st);
    const char *lim[] = {"1190"};
    smartwire_stream *s = smartwire_stream_open_params(c, "SELECT K FROM I981_T WHERE K > ? ORDER BY K", 1, lim);
    int n = 0, sum_ok = 1;
    if (s) {
        const smartwire_result *row = smartwire_stream_result(s);
        while ((rc = smartwire_stream_next(s)) == 1) {
            long long k;
            if (smartwire_get_int64(row, 0, 0, &k) != SMARTWIRE_OK || k != 1191 + n) sum_ok = 0;
            n++;
        }
        smartwire_stream_close(s);
    }
    CHECK(s && n == 10 && sum_ok, "stream with a parameter: 10 rows 1191..1200 (%d)", n);

    /* ---- typed accessors, table row ---- */
    smartwire_result_free(smartwire_query(c, "INSERT INTO I981_T VALUES (9000000, 'x', 0.1, -12.50, true, "
                                             "'2026-12-11', '2026-12-11 12:34:56.000001', '23:59:59.5')"));
    r = smartwire_query(c, "SELECT K, D, N, B, DT, TS, TM, V FROM I981_T WHERE K = 9000000");
    long long k = 0; double d = 0; const char *num = NULL; int b = -1;
    smartwire_datetime x;
    CHECK(r && smartwire_get_int64(r, 0, 0, &k) == SMARTWIRE_OK && k == 9000000, "table INT -> %lld", k);
    CHECK(smartwire_get_double(r, 0, 1, &d) == SMARTWIRE_OK && d == 0.1, "table DOUBLE 0.1 exact");
    CHECK(smartwire_get_numeric(r, 0, 2, &num) == SMARTWIRE_OK && strcmp(num, "-12.50") == 0,
          "table NUMERIC -12.50 [%s]", num ? num : "");
    CHECK(smartwire_get_int64(r, 0, 2, &k) == SMARTWIRE_ECONVERT, "table NUMERIC -12.50 is not an integer");
    CHECK(smartwire_get_bool(r, 0, 3, &b) == SMARTWIRE_OK && b == 1, "table BOOLEAN true");
    CHECK(smartwire_get_datetime(r, 0, 4, &x, sizeof x) == SMARTWIRE_OK && x.year == 2026 && x.month == 12 &&
          x.day == 11, "table DATE");
    CHECK(smartwire_get_datetime(r, 0, 5, &x, sizeof x) == SMARTWIRE_OK && x.hour == 12 && x.second == 56 &&
          x.microsecond == 1, "table TIMESTAMP with 1 us [%s]", smartwire_value(r, 0, 5));
    CHECK(smartwire_get_datetime(r, 0, 6, &x, sizeof x) == SMARTWIRE_OK && x.hour == 23 &&
          x.microsecond == 500000, "table TIME 23:59:59.5 [%s]", smartwire_value(r, 0, 6));
    CHECK(smartwire_get_int64(r, 0, 7, &k) == SMARTWIRE_ECONVERT, "table VARCHAR 'x' is not an integer");
    smartwire_result_free(r);

    /* ---- typed accessors, text row (no FROM) ---- */
    r = smartwire_query(c, "SELECT 9223372036854775807::BIGINT, 1e300::DOUBLE PRECISION, false, "
                           "'12:34:56+05:30'::TIMETZ, '2000-02-29'::DATE, NULL::INT");
    CHECK(r != NULL, "text row (%s)", r ? "" : smartwire_error(c));
    if (r) {
        CHECK(smartwire_get_int64(r, 0, 0, &k) == SMARTWIRE_OK && k == 9223372036854775807LL, "text BIGINT max");
        CHECK(smartwire_get_double(r, 0, 1, &d) == SMARTWIRE_OK && d == 1e300, "text DOUBLE 1e300 [%s]",
              smartwire_value(r, 0, 1));
        CHECK(smartwire_get_bool(r, 0, 2, &b) == SMARTWIRE_OK && b == 0, "text BOOLEAN false");
        int dr = smartwire_get_datetime(r, 0, 3, &x, sizeof x);
        CHECK(dr == SMARTWIRE_OK && x.has_offset && x.offset_seconds == 19800 && x.hour == 12,
              "text TIMETZ +05:30 [%s] (rc %d)", smartwire_value(r, 0, 3), dr);
        CHECK(smartwire_get_datetime(r, 0, 4, &x, sizeof x) == SMARTWIRE_OK && x.month == 2 && x.day == 29,
              "text DATE 2000-02-29");
        k = 77;
        CHECK(smartwire_get_int64(r, 0, 5, &k) == SMARTWIRE_NULL && k == 77, "text NULL INT: SMARTWIRE_NULL");
    }
    smartwire_result_free(r);

    r = smartwire_query(c, "DROP TABLE I981_T");
    CHECK(r != NULL, "drop I981_T");
    smartwire_result_free(r);
    smartwire_close(c);
    printf(fails ? "live_981_e2e: %d FAILED\n" : "live_981_e2e: all passed\n", fails);
    return fails ? 1 : 0;
}
