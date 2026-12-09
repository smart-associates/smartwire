/*
 * Live proof of #816 and #817 on one lab appliance. Opt-in: needs
 * SMARTWIRE_TEST_HOSTS (one host), _USER, _PASSWORD and _DB.
 *   live_816_e2e early   20-row table t816c_small: stream, close after 10
 *                        rows, then the connection runs a query; SQLSTATE of
 *                        a missing table. Small objects: safe on NPS 7.2.
 *   live_816_e2e stream  1,000,000 one-column rows through a stream; peak RSS
 *   live_816_e2e whole   the same rows through smartwire_query(); peak RSS
 *   live_816_e2e bigclose  stream of the 1M rows, close after 10 rows
 * Objects: t816c_* in the test database, dropped at the end.
 */
#include "smartwire.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static long hwm_kb(void)
{
    FILE *f = fopen("/proc/self/status", "r");
    char l[256]; long v = -1;
    while (f && fgets(l, sizeof l, f)) if (!strncmp(l, "VmHWM:", 6)) v = atol(l + 6);
    if (f) fclose(f);
    return v;
}
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static int fails;
static void run(smartwire_conn *c, const char *sql)
{
    smartwire_result *r = smartwire_query(c, sql);
    if (!r) { printf("FAIL %s: %s\n", sql, smartwire_error(c)); fails++; }
    smartwire_result_free(r);
}
#define CHECK(cond, ...) do { printf((cond) ? "ok   " : "FAIL "); printf(__VA_ARGS__); printf("\n"); if (!(cond)) fails++; } while (0)

static const char *BIG = "select a.x*1000+b.x from t816c_n a cross join t816c_n b";

static void make_n(smartwire_conn *c)
{
    run(c, "drop table t816c_d if exists"); run(c, "drop table t816c_n if exists");
    run(c, "create table t816c_d (x int)");
    for (int i = 0; i < 10; i++) {
        char q[64]; snprintf(q, sizeof q, "insert into t816c_d values (%d)", i); run(c, q);
    }
    run(c, "create table t816c_n as select a.x*100+b.x*10+d.x as x from t816c_d a, t816c_d b, t816c_d d");
}

int main(int argc, char **argv)
{
    const char *mode = argc > 1 ? argv[1] : "early";
    smartwire_opts o; memset(&o, 0, sizeof o);
    o.host = getenv("SMARTWIRE_TEST_HOSTS"); o.port = 5480; o.database = getenv("SMARTWIRE_TEST_DB");
    o.user = getenv("SMARTWIRE_TEST_USER"); o.password = getenv("SMARTWIRE_TEST_PASSWORD");
    char err[512];
    smartwire_conn *c = smartwire_connect_opts(&o, err, sizeof err);
    if (!c) { printf("FAIL connect: %s\n", err); return 1; }
    printf("start VmHWM %ld kB\n", hwm_kb());

    if (!strcmp(mode, "early")) {
        run(c, "drop table t816c_small if exists");
        run(c, "create table t816c_small as select 1 as x");
        for (int i = 0; i < 4; i++) run(c, "insert into t816c_small select x + (select max(x) from t816c_small) from t816c_small");
        run(c, "insert into t816c_small select x + 16 from t816c_small where x <= 4");
        smartwire_stream *s = smartwire_stream_open(c, "select x from t816c_small order by x");
        int n = 0;
        while (s && n < 10 && smartwire_stream_next(s) == 1) n++;
        CHECK(n == 10, "early: 10 rows read (%s)", n == 10 ? "" : smartwire_error(c));
        int rc = smartwire_stream_close(s);
        CHECK(rc == 0, "early: close gives 0 (%d: %s)", rc, smartwire_error(c));
        smartwire_result *r = smartwire_query(c, "select count(*) from t816c_small");
        CHECK(r && !strcmp(smartwire_value(r, 0, 0), "20"), "early: the connection is in step (count %s)",
              r ? smartwire_value(r, 0, 0) : smartwire_error(c));
        smartwire_result_free(r);
        /* the whole stream */
        s = smartwire_stream_open(c, "select x from t816c_small order by x");
        n = 0; long sum = 0;
        while (s && smartwire_stream_next(s) == 1) { n++; sum += atol(smartwire_value(smartwire_stream_result(s), 0, 0)); }
        CHECK(n == 20 && sum == 210, "full stream: 20 rows, sum 210 (%d, %ld)", n, sum);
        smartwire_stream_close(s);
        r = smartwire_query(c, "select * from t816c_no_such_tab");
        CHECK(!r && !strcmp(smartwire_sqlstate(c), "42P01"), "#817 missing table: SQLSTATE %s, text: %s",
              smartwire_sqlstate(c), smartwire_error(c));
        r = smartwire_query(c, "select 1/0");
        CHECK(!r && !strcmp(smartwire_sqlstate(c), "22012"), "#817 divide by zero: SQLSTATE %s, text: %s",
              smartwire_sqlstate(c), smartwire_error(c));
        run(c, "drop table t816c_small");
    } else {
        make_n(c);
        double t0 = now(); long n = 0, h0 = hwm_kb();
        if (!strcmp(mode, "whole")) {
            smartwire_result *r = smartwire_query(c, BIG);
            n = r ? smartwire_nrows(r) : -1;
            if (!r) printf("error: %s\n", smartwire_error(c));
            smartwire_result_free(r);
        } else {
            smartwire_stream *s = smartwire_stream_open(c, BIG);
            int lim = !strcmp(mode, "bigclose") ? 10 : -1;
            while (s && n != lim && smartwire_stream_next(s) == 1) n++;
            if (lim > 0) { double tc = now(); int rc = smartwire_stream_close(s);
                CHECK(rc == 0, "bigclose: close gives 0 after %.2f s (%s)", now() - tc, smartwire_error(c)); }
            else smartwire_stream_close(s);
            smartwire_result *r = smartwire_query(c, "select count(*) from t816c_n");
            CHECK(r && !strcmp(smartwire_value(r, 0, 0), "1000"), "in step after the stream");
            smartwire_result_free(r);
        }
        printf("%s: %ld rows in %.1f s, VmHWM before %ld kB, peak %ld kB\n", mode, n, now() - t0, h0, hwm_kb());
        run(c, "drop table t816c_n"); run(c, "drop table t816c_d");
    }
    smartwire_close(c);
    printf(fails ? "live_816_e2e: %d FAILED\n" : "live_816_e2e: all passed\n", fails);
    return fails != 0;
}
