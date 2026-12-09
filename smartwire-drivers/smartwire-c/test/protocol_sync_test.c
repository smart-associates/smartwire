/*
 * Regression test for #153: the query channel must stay in step with the
 * server, keep the transaction state, return every statement result, and keep
 * the notices.
 *
 * Unity build (#include the .c), no network. A forked fake server reads each
 * simple-query message and answers it by SQL text with the frames that NPS
 * 7.2 and 11.2 sent for the same SQL (raw capture, 2026-12-07). It logs every
 * SQL text it receives, so a test can prove that a refused statement was
 * never sent.
 *
 * The cases in old_api_cases() use only the pre-#153 API. To see the defects,
 * build this file with -DSW_TEST_OLD_API_ONLY against a pre-#153 smartwire.c.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

#include <assert.h>
#include <signal.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>

/* ---- frames -------------------------------------------------------------- */

typedef struct { unsigned char b[4096]; size_t n; } fbuf;

/* [type][4-byte marker][int32 body length][body] */
static void fr(fbuf *f, char type, const void *body, size_t n)
{
    unsigned char *p = f->b + f->n;
    p[0] = (unsigned char)type; memset(p + 1, 0xFF, 4);
    p[5] = (unsigned char)(n >> 24); p[6] = (unsigned char)(n >> 16);
    p[7] = (unsigned char)(n >> 8);  p[8] = (unsigned char)n;
    if (n) memcpy(p + 9, body, n);
    f->n += 9 + n;
}
static void fr_s(fbuf *f, char type, const char *s) { fr(f, type, s, strlen(s) + 1); }
static void fr_Z(fbuf *f) { fr(f, 'Z', NULL, 0); }

/* P "blank", T one column, D one value, C SELECT: one SELECT statement */
static void fr_select(fbuf *f, const char *col, const char *val)
{
    fr_s(f, 'P', "blank");
    unsigned char t[64]; size_t n = 0;
    t[n++] = 0; t[n++] = 1;
    n += (size_t)sprintf((char *)t + n, "%s", col) + 1;
    memset(t + n, 0, 11); t[n + 3] = 23; n += 11;            /* INT4 */
    fr(f, 'T', t, n);
    unsigned char d[32]; size_t vl = strlen(val);
    d[0] = 0x80; d[1] = 0; d[2] = 0; d[3] = 0; d[4] = (unsigned char)(vl + 4);
    memcpy(d + 5, val, vl);
    fr(f, 'D', d, 5 + vl);
    fr_s(f, 'C', "SELECT");
}

/* ---- fake server --------------------------------------------------------- */

typedef struct { const char *sql; fbuf ans; } script_row;

static script_row S[96];
static int NS;

static fbuf *answer(const char *sql)
{
    S[NS].sql = sql;
    S[NS].ans.n = 0;
    return &S[NS++].ans;
}

static void script_reset(void) { NS = 0; }

static void build_script(void)
{
    fbuf *f;
    script_reset();
    /* live: "" and "   " give I (length 1, one NUL) then Z */
    f = answer("");    fr(f, 'I', "", 1); fr_Z(f);
    f = answer("   "); fr(f, 'I', "", 1); fr_Z(f);
    /* live: comment-only SQL gives Z alone; a test variant also sends I */
    f = answer("-- c"); fr_Z(f);
    f = answer("-- i"); fr(f, 'I', "", 1); fr_Z(f);
    f = answer("SELECT 42"); fr_select(f, "?COLUMN?", "42"); fr_Z(f);
    f = answer("SELECT 43"); fr_select(f, "?COLUMN?", "43"); fr_Z(f);
    f = answer("SELECT 1 AS x; SELECT 2 AS y");
        fr_select(f, "X", "1"); fr_select(f, "Y", "2"); fr_Z(f);
    f = answer("SELECT 1; SELECT 1/0; SELECT 3");
        fr_select(f, "?COLUMN?", "1");
        fr_s(f, 'E', "ERROR:  Divide by 0\n"); fr_Z(f);
    f = answer("CREATE TABLE SWC_T (a int); INSERT INTO SWC_T VALUES (1)");
        fr_s(f, 'C', "CREATE TABLE"); fr_s(f, 'C', "INSERT 0 1"); fr_Z(f);
    f = answer("BEGIN"); fr_s(f, 'C', "BEGIN"); fr_Z(f);
    f = answer("SELECT 1/0"); fr_s(f, 'E', "ERROR:  Divide by 0\n"); fr_Z(f);
    f = answer("SELECT 5");
        fr_s(f, 'N', "NOTICE:  current transaction is aborted, queries ignored until end of transaction block\n");
        fr_s(f, 'C', "*ABORT STATE*"); fr_Z(f);
    f = answer("INSERT INTO SWC_T VALUES (4)");
        fr_s(f, 'N', "NOTICE:  current transaction is aborted, queries ignored until end of transaction block\n");
        fr_s(f, 'C', "*ABORT STATE*"); fr_Z(f);
    f = answer("COMMIT");
        fr_s(f, 'N', "NOTICE:  transaction is aborted, COMMIT ignored; now accepting queries\n");
        fr_s(f, 'C', "COMMIT"); fr_Z(f);
    f = answer("ROLLBACK"); fr_s(f, 'C', "ROLLBACK"); fr_Z(f);
    f = answer("/* x */ rollback"); fr_s(f, 'C', "ROLLBACK"); fr_Z(f);
    f = answer("/* note */ rollback"); fr_s(f, 'C', "ROLLBACK"); fr_Z(f);
    /* a failed transaction the client did not see: only the tag says so */
    f = answer("SELECT 6");
        fr_s(f, 'C', "*ABORT STATE*"); fr_Z(f);
    f = answer("EXPLAIN SELECT 1");
        fr_s(f, 'N', "NOTICE:  QUERY PLAN:\n\n\n\nQUERY PLANTEXT:\n\nResult (cost=0.0..0.0 rows=0 width=0 conf=0)\n\n\n\n");
        fr_s(f, 'C', "EXPLAIN"); fr_Z(f);
    f = answer("SHOW DATESTYLE");
        fr_s(f, 'N', "NOTICE:  Output style is ISO, substyle is US\n");
        fr_s(f, 'C', "SHOW VARIABLE"); fr_Z(f);
    f = answer("BEGIN; NOTICE THEN ERROR");
        fr_s(f, 'C', "BEGIN"); fr_s(f, 'N', "NOTICE:  before the error\n");
        fr_s(f, 'E', "ERROR:  Divide by 0\n"); fr_Z(f);
    /* rule F: a row that cannot be decoded, then the rest of the answer */
    f = answer("BAD ROW");
        fr_s(f, 'P', "blank");
        { unsigned char tt[] = {0, 1, 'A', 0, 0,0,0,23, 0,4, 0xff,0xff,0xff,0xff, 0};
          fr(f, 'T', tt, sizeof tt); }
        { unsigned char d[] = {0x80, 0, 0, 0, 2, 'x'}; fr(f, 'D', d, sizeof d); }
        fr_s(f, 'C', "SELECT"); fr_Z(f);
    /* rule F: a message type the protocol does not have */
    f = answer("UNKNOWN MSG");
        fr_s(f, 'q', "junk"); fr_s(f, 'C', "SELECT"); fr_Z(f);
    /* review finding 1: multi-statement strings with old smartwire_query.
     * Frames as captured live (2026-12-07): a SELECT is P T D.. C, a
     * zero-row SELECT is P T C, COMMIT outside a transaction is C COMMIT. */
    f = answer("SELECT 7 AS a; COMMIT");
        fr_select(f, "A", "7"); fr_s(f, 'C', "COMMIT"); fr_Z(f);
    f = answer("SELECT 7 AS a; DROP TABLE SWC_T");
        fr_select(f, "A", "7"); fr_s(f, 'C', "DROP TABLE"); fr_Z(f);
    f = answer("INSERT INTO SWC_T VALUES (1); SELECT 8 AS b");
        fr_s(f, 'C', "INSERT 0 1"); fr_select(f, "B", "8"); fr_Z(f);
    f = answer("INSERT INTO SWC_T VALUES (1); INSERT INTO SWC_T SELECT a FROM SWC_T");
        fr_s(f, 'C', "INSERT 0 1"); fr_s(f, 'C', "INSERT 0 2"); fr_Z(f);
    f = answer("INSERT INTO SWC_T VALUES (1); DROP TABLE SWC_T");
        fr_s(f, 'C', "INSERT 0 1"); fr_s(f, 'C', "DROP TABLE"); fr_Z(f);
    f = answer("INSERT INTO SWC_T SELECT 3; UPDATE SWC_T SET v=1; SELECT 6 AS d");
        fr_s(f, 'C', "INSERT 0 3"); fr_s(f, 'C', "UPDATE 2");
        fr_select(f, "D", "6"); fr_Z(f);
    f = answer("SELECT a FROM SWC_T WHERE a < 0; SELECT 9 AS c; COMMIT");
        fr_s(f, 'P', "blank");
        { unsigned char tt[] = {0, 1, 'A', 0, 0,0,0,23, 0,4, 0xff,0xff,0xff,0xff, 0};
          fr(f, 'T', tt, sizeof tt); }
        fr_s(f, 'C', "SELECT");
        fr_select(f, "C", "9"); fr_s(f, 'C', "COMMIT"); fr_Z(f);
    /* review finding 4: a data row with no row descriptor before it */
    f = answer("D BEFORE T");
        { unsigned char d[] = {0x80, 0, 0, 0, 5, 'x'}; fr(f, 'D', d, sizeof d); }
        fr_s(f, 'C', "SELECT"); fr_Z(f);
    f = answer("Y BEFORE T");
        { unsigned char x[72] = {0};
          x[35] = 1;                                    /* one field */
          x[39] = 3; x[43] = 4;                         /* T_INT, size 4 */
          x[51] = 2;                                    /* offset 2 */
          x[67] = 1;                                    /* fixed */
          fr(f, 'X', x, sizeof x); }
        { unsigned char y[] = {0, 0, 0, 8, 8, 0, 1, 0, 0, 0, 0, 0};
          fr(f, 'Y', y, sizeof y); }
        fr_s(f, 'C', "SELECT"); fr_Z(f);
    /* review finding 5: the server answers COMMIT itself with an error */
    f = answer("COMMIT WORK"); fr_s(f, 'E', "ERROR:  commit failed\n"); fr_Z(f);
    /* round 2: the failed COMMIT's own notice must survive the ROLLBACK */
    f = answer("COMMIT -- n");
        fr_s(f, 'N', "NOTICE:  commit notice\n");
        fr_s(f, 'E', "ERROR:  commit failed\n"); fr_Z(f);
    /* review finding 6: a leading ';' before ROLLBACK */
    f = answer("; ROLLBACK"); fr_s(f, 'C', "ROLLBACK"); fr_Z(f);
    /* (#251) a COMMIT that the server answers with the tag ROLLBACK (a
     * server-side abort the client did not see; offline only, see #243) */
    f = answer("COMMIT -- rb"); fr_s(f, 'C', "ROLLBACK"); fr_Z(f);
    f = answer("END -- rb"); fr_s(f, 'C', "ROLLBACK"); fr_Z(f);
    f = answer("SELECT 7 AS a; ROLLBACK");
        fr_select(f, "A", "7"); fr_s(f, 'C', "ROLLBACK"); fr_Z(f);
    /* (#282) NPS 7.2 and 11.2 answer the COMMIT of an aborted transaction
     * with this notice and the tag COMMIT, and roll back (live text) */
    f = answer("COMMIT -- ignored");
        fr_s(f, 'N', "NOTICE:  transaction is aborted, COMMIT ignored; now accepting queries\n");
        fr_s(f, 'C', "COMMIT"); fr_Z(f);
    f = answer("commit work -- lower");
        fr_s(f, 'N', "NOTICE:  transaction is aborted, commit IGNORED; now accepting queries\n");
        fr_s(f, 'C', "COMMIT"); fr_Z(f);
    f = answer("SELECT 7 AS a; COMMIT -- ignored");
        fr_select(f, "A", "7");
        fr_s(f, 'N', "NOTICE:  transaction is aborted, COMMIT ignored; now accepting queries\n");
        fr_s(f, 'C', "COMMIT"); fr_Z(f);
    /* the notice belongs to the statement before the COMMIT, not to it */
    f = answer("SELECT 8 AS b; COMMIT -- other notice");
        fr_s(f, 'N', "NOTICE:  COMMIT ignored by a test function\n");
        fr_select(f, "B", "8");
        fr_s(f, 'C', "COMMIT"); fr_Z(f);
    f = answer("NOTICE FLOOD");
        for (int i = 0; i < 105; i++) { char m[32]; sprintf(m, "NOTICE:  n%d\n", i); fr_s(f, 'N', m); }
        fr_s(f, 'C', "GROOM"); fr_Z(f);
}

static int read_full(int fd, void *buf, size_t n)
{
    while (n) {
        ssize_t r = read(fd, buf, n);
        if (r <= 0) return -1;
        buf = (char *)buf + r; n -= (size_t)r;
    }
    return 0;
}

static void serve(int fd, int logfd)
{
    for (;;) {
        unsigned char h[5];
        if (read_full(fd, h, 5)) _exit(0);              /* client closed */
        char sql[4096]; size_t n = 0;
        for (;;) {
            if (read_full(fd, sql + n, 1)) _exit(0);
            if (sql[n] == 0 || n == sizeof sql - 2) break;
            n++;
        }
        sql[n] = 0;
        dprintf(logfd, "%s\n", sql);
        /* (#251) the server ends the session after it reads COMMIT */
        if (strcmp(sql, "COMMIT -- drop") == 0) _exit(0);
        fbuf unknown = {0};
        fbuf *a = &unknown;
        for (int i = 0; i < NS; i++) if (strcmp(S[i].sql, sql) == 0) { a = &S[i].ans; break; }
        if (a == &unknown) { fr_s(a, 'E', "ERROR:  fake server: no answer scripted\n"); fr_Z(a); }
        if (write(fd, a->b, a->n) != (ssize_t)a->n) _exit(1);
    }
}

static smartwire_conn *C;
static pid_t child;
static int logr;
static char sentlog[8192];

static void start(void)
{
    int sv[2], lp[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    assert(pipe(lp) == 0);
    build_script();
    child = fork();
    assert(child >= 0);
    if (child == 0) {
        close(sv[0]); close(lp[0]);
        serve(sv[1], lp[1]);
        _exit(0);
    }
    close(sv[1]); close(lp[1]);
    logr = lp[0];
    /* A desynced client may wait for bytes that never come: let the read
     * fail after 3 s instead, so the test reports the case and goes on. */
    struct timeval tv = { 3, 0 };
    setsockopt(sv[0], SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    C = calloc(1, sizeof *C);
    C->fd = sv[0];
}

/* Close the connection and collect the SQL texts the server received. */
static void stop(void)
{
    smartwire_close(C);
    C = NULL;
    size_t n = 0;
    ssize_t r;
    while ((r = read(logr, sentlog + n, sizeof sentlog - 1 - n)) > 0) n += (size_t)r;
    sentlog[n] = 0;
    close(logr);
    waitpid(child, NULL, 0);
}

static int failures;
#define CHECK(cond, ...) do { if (cond) printf("ok   " __VA_ARGS__); \
    else { printf("FAIL " __VA_ARGS__); failures++; } printf("\n"); } while (0)

/* smartwire_query(sql) gives one row whose first value is want */
static int q_value(const char *sql, const char *want)
{
    smartwire_result *r = smartwire_query(C, sql);
    int ok = r && smartwire_nrows(r) == 1 && smartwire_ncols(r) >= 1 &&
             smartwire_value(r, 0, 0) && strcmp(smartwire_value(r, 0, 0), want) == 0;
    if (!ok) printf("     (%s: %s)\n", sql, r ? "wrong result" : smartwire_error(C));
    smartwire_result_free(r);
    return ok;
}

static int sent(const char *line)
{
    char want[256];
    snprintf(want, sizeof want, "%s\n", line);
    for (const char *p = sentlog; (p = strstr(p, want)); p++)
        if (p == sentlog || p[-1] == '\n') return 1;
    return 0;
}

static void old_api_cases(void)
{
    smartwire_result *r;

    /* A: empty SQL is refused and not sent; the connection stays in step */
    start();
    r = smartwire_query(C, "");
    CHECK(!r && strstr(smartwire_error(C), "empty SQL"), "A_empty_refused [%s]", smartwire_error(C));
    smartwire_result_free(r);
    r = smartwire_query(C, "   ");
    CHECK(!r && strstr(smartwire_error(C), "empty SQL"), "A_blank_refused");
    smartwire_result_free(r);
    CHECK(q_value("SELECT 42", "42"), "A_after_empty_SELECT_42");
    CHECK(q_value("SELECT 43", "43"), "A_after_empty_SELECT_43");
    stop();
    CHECK(!sent("") && !sent("   "), "A_empty_not_sent");

    /* A: an EmptyQueryResponse 'I' (comment-only SQL) is read to 'Z' */
    start();
    r = smartwire_query(C, "-- i");
    CHECK(r && smartwire_ncols(r) == 0, "A_I_frame_empty_result [%s]", smartwire_error(C));
    smartwire_result_free(r);
    CHECK(q_value("SELECT 42", "42"), "A_after_I_SELECT_42");
    CHECK(q_value("SELECT 43", "43"), "A_after_I_SELECT_43");
    r = smartwire_query(C, "-- c");
    CHECK(r && smartwire_ncols(r) == 0, "A_comment_only_empty_result");
    smartwire_result_free(r);
    CHECK(q_value("SELECT 42", "42"), "A_after_comment_SELECT_42");
    stop();

    /* D: two row-returning statements; the call gives the last, in step */
    start();
    CHECK(q_value("SELECT 1 AS x; SELECT 2 AS y", "2"), "D_multi_select_last");
    CHECK(q_value("SELECT 42", "42"), "D_after_multi_SELECT_42");
    CHECK(q_value("SELECT 43", "43"), "D_after_multi_SELECT_43");
    r = smartwire_query(C, "SELECT 1; SELECT 1/0; SELECT 3");
    CHECK(!r && strstr(smartwire_error(C), "Divide by 0"), "D_error_in_statement_2");
    smartwire_result_free(r);
    CHECK(q_value("SELECT 42", "42"), "D_after_error_SELECT_42");
    r = smartwire_query(C, "CREATE TABLE SWC_T (a int); INSERT INTO SWC_T VALUES (1)");
    CHECK(r && smartwire_update_count(C) == 1, "D_ddl_dml_last_count");
    smartwire_result_free(r);
    stop();

    /* review finding 1: old callers never lose rows or the count in silence */
    start();
    CHECK(q_value("SELECT 7 AS a; COMMIT", "7"), "R1_select_then_commit_keeps_rows");
    CHECK(q_value("SELECT 7 AS a; DROP TABLE SWC_T", "7"), "R1_select_then_ddl_keeps_rows");
    r = smartwire_query(C, "INSERT INTO SWC_T VALUES (1); SELECT 8 AS b");
    CHECK(r && smartwire_nrows(r) == 1 && strcmp(smartwire_value(r, 0, 0), "8") == 0 &&
          smartwire_update_count(C) == 1, "R1_insert_then_select_rows_and_count [%lld]",
          smartwire_update_count(C));
    smartwire_result_free(r);
    r = smartwire_query(C, "INSERT INTO SWC_T VALUES (1); INSERT INTO SWC_T SELECT a FROM SWC_T");
    CHECK(r && smartwire_update_count(C) == 3, "R1_two_inserts_total_635 [%lld]",
          smartwire_update_count(C));
    smartwire_result_free(r);
    r = smartwire_query(C, "INSERT INTO SWC_T VALUES (1); DROP TABLE SWC_T");
    CHECK(r && smartwire_update_count(C) == 1, "R1_insert_then_ddl_keeps_count");
    smartwire_result_free(r);
    /* (#635) the total of INSERT 3 + UPDATE 2, then a SELECT: 5, not 0 or 2 */
    r = smartwire_query(C, "INSERT INTO SWC_T SELECT 3; UPDATE SWC_T SET v=1; SELECT 6 AS d");
    CHECK(r && smartwire_nrows(r) == 1 && smartwire_update_count(C) == 5,
          "R635_insert_update_select_total [%lld]", smartwire_update_count(C));
    smartwire_result_free(r);
    CHECK(q_value("SELECT a FROM SWC_T WHERE a < 0; SELECT 9 AS c; COMMIT", "9"),
          "R1_last_row_returning_statement");
    stop();

    /* review finding 4: a 'D' or 'Y' before any 'T' is a protocol error */
    const char *notdesc[] = { "D BEFORE T", "Y BEFORE T" };
    for (int i = 0; i < 2; i++) {
        start();
        r = smartwire_query(C, notdesc[i]);
        CHECK(!r && strstr(smartwire_error(C), "before a row descriptor") &&
              strstr(smartwire_error(C), "connection closed"), "R4_%s [%s]", notdesc[i],
              smartwire_error(C));
        smartwire_result_free(r);
        stop();
    }

    /* F: a decode failure before 'Z' closes the connection; the next call
     * gets a clear closed error, never the rest of the broken answer */
    const char *broken[] = { "BAD ROW", "UNKNOWN MSG" };
    for (int i = 0; i < 2; i++) {
        start();
        r = smartwire_query(C, broken[i]);
        CHECK(!r && strstr(smartwire_error(C), "connection closed"), "F_%s_closes [%s]",
              broken[i], smartwire_error(C));
        r = smartwire_query(C, "SELECT 42");
        CHECK(!r && strcmp(smartwire_error(C), "connection closed") == 0,
              "F_%s_next_call_closed_error", broken[i]);
        smartwire_result_free(r);
        stop();
    }

    /* B: after an error in a transaction nothing reads as success */
    start();
    smartwire_result_free(smartwire_query(C, "BEGIN"));
    r = smartwire_query(C, "SELECT 1/0");
    CHECK(!r, "B_error_in_tx");
    r = smartwire_query(C, "SELECT 5");
    CHECK(!r && strstr(smartwire_error(C), "25P02"), "B_select_refused [%s]", smartwire_error(C));
    smartwire_result_free(r);
    r = smartwire_query(C, "INSERT INTO SWC_T VALUES (4)");
    CHECK(!r && strstr(smartwire_error(C), "25P02"), "B_insert_refused");
    smartwire_result_free(r);
    r = smartwire_query(C, "COMMIT");
    CHECK(!r && strstr(smartwire_error(C), "40000"), "B_commit_fails [%s]", smartwire_error(C));
    smartwire_result_free(r);
    CHECK(q_value("SELECT 42", "42"), "B_after_rollback_SELECT_42");
    stop();
    CHECK(!sent("SELECT 5") && !sent("INSERT INTO SWC_T VALUES (4)") && !sent("COMMIT")
          && sent("ROLLBACK"), "B_refused_not_sent_commit_became_rollback");

    /* B: an *ABORT STATE* tag is an error, never a result */
    start();
    r = smartwire_query(C, "SELECT 6");
    CHECK(!r && strstr(smartwire_error(C), "ignored"), "B_abort_state_tag_is_error");
    smartwire_result_free(r);
    smartwire_result_free(smartwire_query(C, "/* x */ rollback"));
    stop();
}

#ifndef SW_TEST_OLD_API_ONLY
static void notice_cb(void *arg, const char *m) { (void)m; (*(int *)arg)++; }

/* review finding 3: a callback that closes the connection */
static int closing_calls;
static void closing_cb(void *arg, const char *m)
{
    (void)arg; (void)m;
    closing_calls++;
    smartwire_close(C);
}

/* A callback that calls back into the connection (rule G): it must be
 * refused, and it must see the final transaction state of the outer call. */
static int reentry_refused, reentry_status;
static void reentrant_cb(void *arg, const char *m)
{
    (void)arg; (void)m;
    const char *before = smartwire_error(C);
    char saved[512];
    snprintf(saved, sizeof saved, "%s", before);
    smartwire_result *r = smartwire_query(C, "SELECT 43");
    reentry_refused = !r && strcmp(smartwire_error(C), saved) == 0 &&
                      !smartwire_next_result(C) && !smartwire_query_multi(C, "SELECT 43");
    smartwire_result_free(r);
    reentry_status = smartwire_transaction_status(C);
}

static void new_api_cases(void)
{
    smartwire_result *r;

    /* D: every result, in order, with its tag */
    start();
    r = smartwire_query_multi(C, "SELECT 1 AS x; SELECT 2 AS y");
    CHECK(r && strcmp(smartwire_value(r, 0, 0), "1") == 0 &&
          strcmp(smartwire_col_name(r, 0), "X") == 0 &&
          strcmp(smartwire_result_tag(r), "SELECT") == 0, "D_multi_first");
    smartwire_result_free(r);
    r = smartwire_next_result(C);
    CHECK(r && strcmp(smartwire_value(r, 0, 0), "2") == 0, "D_multi_second");
    smartwire_result_free(r);
    r = smartwire_next_result(C);
    CHECK(!r && !*smartwire_error(C), "D_multi_end");
    /* error in statement 2: statement 1 stays readable, then the error */
    r = smartwire_query_multi(C, "SELECT 1; SELECT 1/0; SELECT 3");
    CHECK(r && strcmp(smartwire_value(r, 0, 0), "1") == 0 && !*smartwire_error(C),
          "D_multi_error_first_readable");
    smartwire_result_free(r);
    r = smartwire_next_result(C);
    CHECK(!r && strstr(smartwire_error(C), "Divide by 0"), "D_multi_error_raised");
    /* DDL then DML: one result each, with the counts */
    r = smartwire_query_multi(C, "CREATE TABLE SWC_T (a int); INSERT INTO SWC_T VALUES (1)");
    CHECK(r && strcmp(smartwire_result_tag(r), "CREATE TABLE") == 0 &&
          smartwire_result_update_count(r) == -1, "D_multi_ddl");
    smartwire_result_free(r);
    r = smartwire_next_result(C);
    CHECK(r && smartwire_result_update_count(r) == 1 && smartwire_update_count(C) == 1,
          "D_multi_dml_count");
    smartwire_result_free(r);
    /* unread results are freed by the next call, which stays in step */
    smartwire_result_free(smartwire_query_multi(C, "SELECT 1 AS x; SELECT 2 AS y"));
    CHECK(q_value("SELECT 42", "42"), "D_unread_results_dropped_in_step");
    stop();

    /* B: the status follows the tags */
    start();
    CHECK(smartwire_transaction_status(C) == SMARTWIRE_TX_IDLE, "B_status_idle");
    smartwire_result_free(smartwire_query(C, "BEGIN"));
    CHECK(smartwire_transaction_status(C) == SMARTWIRE_TX_ACTIVE, "B_status_active");
    smartwire_query(C, "SELECT 1/0");
    CHECK(smartwire_transaction_status(C) == SMARTWIRE_TX_FAILED, "B_status_failed");
    r = smartwire_query(C, "/* note */ rollback");
    CHECK(r && smartwire_transaction_status(C) == SMARTWIRE_TX_IDLE, "B_rollback_ends_failed_tx");
    smartwire_result_free(r);
    /* a second and third transaction are real too */
    for (int i = 0; i < 2; i++) {
        smartwire_result_free(smartwire_query(C, "BEGIN"));
        smartwire_query(C, "SELECT 1/0");
        r = smartwire_query(C, "COMMIT");
        CHECK(!r && smartwire_transaction_status(C) == SMARTWIRE_TX_IDLE, "B_repeat_tx_%d", i + 2);
    }
    stop();

    /* C: notices of the last call, and the callback */
    start();
    int seen = 0;
    smartwire_set_notice_callback(C, notice_cb, &seen);
    r = smartwire_query(C, "EXPLAIN SELECT 1");
    CHECK(r && smartwire_notice_count(C) == 1 &&
          strstr(smartwire_notice(C, 0), "QUERY PLAN") && seen == 1 &&
          strcmp(smartwire_result_tag(r), "EXPLAIN") == 0, "C_explain_plan");
    smartwire_result_free(r);
    r = smartwire_query(C, "SHOW DATESTYLE");
    CHECK(r && smartwire_notice_count(C) == 1 &&
          strstr(smartwire_notice(C, 0), "Output style is ISO"), "C_show_answer");
    smartwire_result_free(r);
    CHECK(!smartwire_notice(C, 1) && !smartwire_notice(C, -1), "C_out_of_range_null");
    seen = 0;
    r = smartwire_query(C, "NOTICE FLOOD");
    CHECK(r && smartwire_notice_count(C) == 100 && seen == 100 &&
          strcmp(smartwire_notice(C, 0), "NOTICE:  n5\n") == 0 &&
          strcmp(smartwire_notice(C, 99), "NOTICE:  n104\n") == 0, "C_keep_newest_100");
    smartwire_result_free(r);
    /* re-entry from the callback is refused; the outer call keeps its answer */
    smartwire_set_notice_callback(C, reentrant_cb, NULL);
    r = smartwire_query(C, "SHOW DATESTYLE");
    CHECK(r && reentry_refused && smartwire_notice_count(C) == 1, "G_reentrant_callback_refused");
    smartwire_result_free(r);
    CHECK(q_value("SELECT 42", "42"), "G_after_reentry_in_step");
    /* The notice arrives BEFORE the error on the wire. A callback run at
     * the notice would see an active transaction; run after 'Z' it sees the
     * final, failed state. */
    reentry_status = -1;
    r = smartwire_query(C, "BEGIN; NOTICE THEN ERROR");
    CHECK(!r && reentry_status == SMARTWIRE_TX_FAILED && reentry_refused,
          "G_callback_sees_final_tx_state");
    smartwire_result_free(smartwire_query(C, "/* x */ rollback"));
    CHECK(q_value("SELECT 42", "42") && smartwire_transaction_status(C) == SMARTWIRE_TX_IDLE,
          "G_state_correct_after_callbacks");
    smartwire_set_notice_callback(C, NULL, NULL);
    smartwire_result_free(smartwire_query(C, "BEGIN"));
    smartwire_query(C, "SELECT 1/0");
    CHECK(smartwire_notice_count(C) == 0, "C_cleared_per_call");
    smartwire_result_free(smartwire_query(C, "/* x */ rollback"));

    /* review finding 8: notices not kept are counted */
    smartwire_result_free(smartwire_query(C, "NOTICE FLOOD"));
    CHECK(smartwire_notices_dropped(C) == 5, "R8_dropped_counted [%d]", smartwire_notices_dropped(C));
    CHECK(q_value("SELECT 42", "42") && smartwire_notices_dropped(C) == 0, "R8_dropped_reset");

    /* review finding 2: every public call clears the notices before any
     * refusal, also the refusals outside the query channel */
    smartwire_result_free(smartwire_query(C, "EXPLAIN SELECT 1"));
    r = smartwire_query_params(C, "SELECT ?", 0, NULL);          /* refused */
    CHECK(!r && smartwire_notice_count(C) == 0, "R2_params_refusal_clears_notices");
    smartwire_result_free(smartwire_query(C, "EXPLAIN SELECT 1"));
    r = smartwire_query(C, "   ");                                /* refused */
    CHECK(!r && smartwire_notice_count(C) == 0, "R2_blank_refusal_clears_notices");
    smartwire_result_free(smartwire_query(C, "EXPLAIN SELECT 1"));
    r = smartwire_query_multi(C, "");                             /* refused */
    CHECK(!r && smartwire_notice_count(C) == 0, "R2_multi_refusal_clears_notices");
    smartwire_result_free(smartwire_query(C, "EXPLAIN SELECT 1"));
    smartwire_result_free(smartwire_query(C, "BEGIN; NOTICE THEN ERROR"));
    CHECK(smartwire_notice_count(C) == 1, "R2_setup_notice_in_failed_tx");
    r = smartwire_query(C, "SELECT 42");                          /* 25P02 refusal */
    CHECK(!r && smartwire_notice_count(C) == 0, "R2_tx_refusal_clears_notices");

    /* review finding 6: a leading ';' does not hide the ROLLBACK */
    r = smartwire_query(C, "; ROLLBACK");
    CHECK(r && smartwire_transaction_status(C) == SMARTWIRE_TX_IDLE, "R6_semicolon_rollback [%s]",
          smartwire_error(C));
    smartwire_result_free(r);

    /* review finding 5: a COMMIT that the server answers with an error
     * ends the transaction: ROLLBACK is sent and the state is idle */
    smartwire_result_free(smartwire_query(C, "BEGIN"));
    r = smartwire_query(C, "COMMIT WORK");
    CHECK(!r && strstr(smartwire_error(C), "commit failed") &&
          smartwire_transaction_status(C) == SMARTWIRE_TX_IDLE, "R5_failed_commit_idle [%s]",
          smartwire_error(C));
    CHECK(q_value("SELECT 42", "42"), "R5_then_in_step");
    smartwire_result_free(smartwire_query(C, "BEGIN"));
    r = smartwire_query(C, "COMMIT -- n");
    CHECK(!r && smartwire_notice_count(C) == 1 &&
          strcmp(smartwire_notice(C, 0), "NOTICE:  commit notice\n") == 0 &&
          smartwire_transaction_status(C) == SMARTWIRE_TX_IDLE,
          "R5_failed_commit_keeps_its_notices [%d]", smartwire_notice_count(C));

    stop();
    CHECK(sent("COMMIT WORK") && strstr(sentlog, "COMMIT WORK\nROLLBACK\n"),
          "R5_rollback_sent_after_failed_commit");
    CHECK(sent("; ROLLBACK"), "R6_semicolon_rollback_sent");

    /* review finding 3, round 2: smartwire_close() from a notice callback
     * closes the socket but does NOT free the handle. The running call
     * returns its value, smartwire_error() stays readable, later calls fail
     * with "connection closed", and the caller's own smartwire_close() (in
     * stop()) frees it. Run this file under ASan: no use after free, no leak. */
    start();
    smartwire_set_notice_callback(C, closing_cb, NULL);
    r = smartwire_query(C, "EXPLAIN SELECT 1");
    CHECK(r && smartwire_result_tag(r) && strcmp(smartwire_result_tag(r), "EXPLAIN") == 0 &&
          closing_calls == 1 && smartwire_error(C)[0] == 0, "R3_close_in_callback_keeps_handle");
    smartwire_result_free(r);
    r = smartwire_query(C, "SELECT 42");
    CHECK(!r && strcmp(smartwire_error(C), "connection closed") == 0 &&
          smartwire_notice_count(C) == 0, "R3_later_call_connection_closed");
    stop();                                    /* the caller's close frees it */
    /* the same when the running call fails: its reason stays readable */
    start();
    closing_calls = 0;
    smartwire_set_notice_callback(C, closing_cb, NULL);
    r = smartwire_query(C, "BEGIN; NOTICE THEN ERROR");
    CHECK(!r && closing_calls == 1 && strstr(smartwire_error(C), "Divide by 0") &&
          smartwire_transaction_status(C) == SMARTWIRE_TX_IDLE, "R3_failed_call_reason_readable [%s]",
          smartwire_error(C));
    stop();

    /* (#251) A COMMIT answered with the tag ROLLBACK was not committed. */
    const char *rb[] = { "COMMIT -- rb", "END -- rb" };
    for (int i = 0; i < 2; i++) {
        start();
        smartwire_result_free(smartwire_query(C, "BEGIN"));
        r = smartwire_query(C, rb[i]);
        CHECK(!r && strstr(smartwire_error(C), "rolled back, not committed") &&
              strstr(smartwire_error(C), "SQLSTATE 40000") &&
              smartwire_transaction_status(C) == SMARTWIRE_TX_IDLE,
              "T251_%s_is_an_error [%s]", rb[i], smartwire_error(C));
        smartwire_result_free(r);
        CHECK(q_value("SELECT 42", "42"), "T251_%s_then_in_step", rb[i]);
        stop();
    }
    /* a ROLLBACK tag that answers a ROLLBACK statement is not an error */
    start();
    CHECK(q_value("SELECT 7 AS a; ROLLBACK", "7"), "T251_select_then_rollback_ok");
    stop();
    /* (#251) The server closes the socket after it reads COMMIT: the
     * outcome is unknown (08007), never "rolled back". */
    start();
    smartwire_result_free(smartwire_query(C, "BEGIN"));
    r = smartwire_query(C, "COMMIT -- drop");
    CHECK(!r && strstr(smartwire_error(C), "commit outcome unknown") &&
          strstr(smartwire_error(C), "SQLSTATE 08007") &&
          !strstr(smartwire_error(C), "rolled back"),
          "T251_lost_connection_outcome_unknown [%s]", smartwire_error(C));
    stop();

    /* (#282) The notice "COMMIT ignored" (any case) on the answer to a COMMIT
     * means the server rolled back: 40000, and the notice text is kept. */
    const char *ign[] = { "COMMIT -- ignored", "commit work -- lower" };
    for (int i = 0; i < 2; i++) {
        start();
        smartwire_result_free(smartwire_query(C, "BEGIN"));
        r = smartwire_query(C, ign[i]);
        CHECK(!r && strstr(smartwire_error(C), "rolled back, not committed") &&
              strstr(smartwire_error(C), "SQLSTATE 40000") &&
              strstr(smartwire_error(C), "now accepting queries") &&
              smartwire_transaction_status(C) == SMARTWIRE_TX_IDLE &&
              smartwire_notice_count(C) == 1,
              "T282_%s_is_an_error [%s]", ign[i], smartwire_error(C));
        smartwire_result_free(r);
        CHECK(q_value("SELECT 42", "42"), "T282_%s_then_in_step", ign[i]);
        stop();
    }
    start();
    r = smartwire_query(C, "SELECT 7 AS a; COMMIT -- ignored");
    CHECK(!r && strstr(smartwire_error(C), "SQLSTATE 40000"),
          "T282_multi_statement_commit_ignored [%s]", smartwire_error(C));
    smartwire_result_free(r);
    CHECK(q_value("SELECT 8 AS b; COMMIT -- other notice", "8"),
          "T282_notice_of_another_statement_is_not_the_commit_answer");
    stop();

    /* last: before the fix these calls dereference NULL and crash */
    start();
    /* review finding 7: NULL connection, SQL or parameter array */
    CHECK(!smartwire_query(NULL, "SELECT 1") && !smartwire_query_multi(NULL, "SELECT 1") &&
          !smartwire_query_params(NULL, "SELECT 1", 0, NULL) && !smartwire_next_result(NULL),
          "R7_null_connection");
    CHECK(!smartwire_query(C, NULL) && strstr(smartwire_error(C), "NULL"), "R7_null_sql");
    CHECK(!smartwire_query_multi(C, NULL) && strstr(smartwire_error(C), "NULL"), "R7_null_sql_multi");
    CHECK(!smartwire_query_params(C, NULL, 0, NULL) && strstr(smartwire_error(C), "NULL"),
          "R7_null_sql_params");
    CHECK(!smartwire_query_params(C, "SELECT ?", 1, NULL) && strstr(smartwire_error(C), "NULL"),
          "R7_null_params_array");
    CHECK(q_value("SELECT 42", "42"), "R7_then_in_step");
    stop();
}
#endif

int main(void)
{
    signal(SIGPIPE, SIG_IGN);
    setvbuf(stdout, NULL, _IOLBF, 0);  /* every line out before a crash */
    alarm(120);                        /* last guard against a hang */
    old_api_cases();
#ifndef SW_TEST_OLD_API_ONLY
    new_api_cases();
#endif
    if (failures) { printf("protocol_sync_test: %d FAILED\n", failures); return 1; }
    printf("protocol_sync_test: all ok\n");
    return 0;
}
