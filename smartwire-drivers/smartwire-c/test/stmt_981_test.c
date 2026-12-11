/*
 * Regression test for #981 (prepared statements, batches, stream with
 * parameters): smartwire_prepare, smartwire_stmt_execute,
 * smartwire_stmt_stream, smartwire_stream_open_params and
 * smartwire_execute_batch.
 *
 *   - prepare checks the text once and sends nothing; a bad text fails.
 *   - execute and stream bind as smartwire_query_params(), and a statement
 *     runs again with other values.
 *   - A batch with no transaction open runs in BEGIN ... COMMIT, sends many
 *     sets per message, and a failure at set k rolls back every set and
 *     names k. In the caller's transaction it sends no BEGIN, COMMIT or
 *     ROLLBACK. A FAILED transaction, a SELECT and two statements are
 *     refused before the send.
 *
 * Unity build (test/fake_wire_981.h).
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"
#include "fake_wire_981.h"

static int count_char(const char *s, char ch)
{
    int n = 0;
    for (; *s; s++) n += *s == ch;
    return n;
}

static void prepare_tests(void)
{
    begin_conn();
    smartwire_stmt *st = smartwire_prepare(&C, NULL);
    CHECK(!st && strstr(smartwire_error(&C), "NULL"), "prepare NULL: refused (%s)", smartwire_error(&C));
    st = smartwire_prepare(&C, "  ");
    CHECK(!st && strstr(smartwire_error(&C), "empty"), "prepare blank: refused");
    st = smartwire_prepare(&C, "SELECT 'x");
    CHECK(!st && strstr(smartwire_error(&C), "unterminated"), "prepare unterminated: refused");
    st = smartwire_prepare(&C, "SELECT ?, '?', \"?\" /* ? */, ? -- ?\n");
    CHECK(st && smartwire_stmt_nparams(st) == 2, "prepare: 2 placeholders outside literals and comments (%d)",
          smartwire_stmt_nparams(st));
    CHECK(strcmp(sent_sql(), "") == 0, "prepare sends nothing");

    /* execute twice with other values */
    const char *v1[] = {"a'b", NULL};
    answer_select1();
    smartwire_result *r = smartwire_stmt_execute(&C, st, 2, v1);
    CHECK(r != NULL, "execute 1 (%s)", r ? "" : smartwire_error(&C));
    smartwire_result_free(r);
    CHECK(strcmp(sent_sql(), "SELECT 'a''b', '?', \"?\" /* ? */, NULL -- ?\n|") == 0,
          "execute 1 sends the bound text [%s]", sent_buf);
    const char *v2[] = {"1", "2"};
    answer_select1();
    r = smartwire_stmt_execute(&C, st, 2, v2);
    smartwire_result_free(r);
    CHECK(strcmp(sent_sql(), "SELECT '1', '?', \"?\" /* ? */, '2' -- ?\n|") == 0,
          "execute 2 reuses the statement [%s]", sent_buf);
    /* the same text as smartwire_query_params() */
    answer_select1();
    r = smartwire_query_params(&C, "SELECT ?, '?', \"?\" /* ? */, ? -- ?\n", 2, v2);
    smartwire_result_free(r);
    CHECK(strcmp(sent_sql(), "SELECT '1', '?', \"?\" /* ? */, '2' -- ?\n|") == 0,
          "smartwire_query_params gives the same text [%s]", sent_buf);

    /* wrong parameter count, NULL array, NULL statement: nothing sent */
    r = smartwire_stmt_execute(&C, st, 1, v2);
    CHECK(!r && strstr(smartwire_error(&C), "not supplied"), "execute with 1 of 2 values refused");
    r = smartwire_stmt_execute(&C, st, 3, v2);
    CHECK(!r && strstr(smartwire_error(&C), "3 parameters supplied but 2"), "execute with 3 of 2 values refused");
    r = smartwire_stmt_execute(&C, st, 2, NULL);
    CHECK(!r && strstr(smartwire_error(&C), "array is NULL"), "execute with a NULL array refused");
    r = smartwire_stmt_execute(&C, NULL, 0, NULL);
    CHECK(!r && strstr(smartwire_error(&C), "statement is NULL"), "execute of a NULL statement refused");
    CHECK(strcmp(sent_sql(), "") == 0, "the refused calls send nothing");

    /* stream of the statement */
    {
        const char *n[] = {"V"}; const int t[] = {1043};
        const char *a[] = {"x"}, *b[] = {"y"};
        frame_T(1, n, t); frame_D(1, a); frame_D(1, b); frame_C("SELECT 2"); frame_Z();
    }
    smartwire_stream *s = smartwire_stmt_stream(&C, st, 2, v2);
    int rows = 0;
    if (s) { while (smartwire_stream_next(s) == 1) rows++; smartwire_stream_close(s); }
    CHECK(s && rows == 2 && strcmp(sent_sql(), "SELECT '1', '?', \"?\" /* ? */, '2' -- ?\n|") == 0,
          "stmt stream: 2 rows, bound text [%s]", sent_buf);
    smartwire_stmt_free(st);

    /* smartwire_stream_open_params */
    answer_select1();
    const char *one[] = {"it's"};
    s = smartwire_stream_open_params(&C, "SELECT ?", 1, one);
    rows = 0;
    if (s) { while (smartwire_stream_next(s) == 1) rows++; smartwire_stream_close(s); }
    CHECK(s && rows == 1 && strcmp(sent_sql(), "SELECT 'it''s'|") == 0,
          "stream_open_params: bound text [%s]", sent_buf);
    s = smartwire_stream_open_params(&C, "SELECT ?, ?", 1, one);
    CHECK(!s && strcmp(sent_sql(), "") == 0 && strstr(smartwire_error(&C), "not supplied"),
          "stream_open_params with too few values: refused, nothing sent");
    s = smartwire_stream_open_params(&C, "SELECT 'x", 0, NULL);
    CHECK(!s && strstr(smartwire_error(&C), "unterminated"), "stream_open_params unterminated: refused");
    smartwire_stmt_free(NULL);
    CHECK(smartwire_stmt_nparams(NULL) == -1, "nparams of NULL is -1");
    end_conn();
}

static void batch_tests(void)
{
    long long counts[3];
    int bad = -9;
    const char *sets[] = {"1", "2", "3"};

    /* a. no transaction open: BEGIN, one message, COMMIT */
    begin_conn();
    smartwire_stmt *st = smartwire_prepare(&C, "INSERT INTO T VALUES (?) -- note");
    answer_tag("BEGIN");
    frame_C("INSERT 0 1"); frame_C("INSERT 0 1"); frame_C("INSERT 0 1"); frame_Z();
    answer_tag("COMMIT");
    int rc = smartwire_execute_batch(&C, st, 3, sets, counts, &bad);
    CHECK(rc == 0 && bad == 0 && counts[0] == 1 && counts[1] == 1 && counts[2] == 1 &&
          smartwire_update_count(&C) == 3, "batch: 3 sets, counts 1 1 1, total 3 (rc %d: %s)",
          rc, smartwire_error(&C));
    CHECK(strcmp(sent_sql(), "BEGIN|INSERT INTO T VALUES ('1') -- note\n;INSERT INTO T VALUES ('2') -- note\n;"
                             "INSERT INTO T VALUES ('3') -- note\n;|COMMIT|") == 0,
          "batch: one message, each set ends with a line break and ';' [%s]", sent_buf);
    CHECK(smartwire_transaction_status(&C) == SMARTWIRE_TX_IDLE, "batch: no transaction is left open");

    /* b. set 2 fails: ROLLBACK, all counts -1, set 2 named */
    answer_tag("BEGIN");
    frame_C("INSERT 0 1"); frame_E("ERROR:  Cannot insert a duplicate key into unique index\n"); frame_Z();
    answer_tag("ROLLBACK");
    rc = smartwire_execute_batch(&C, st, 3, sets, counts, &bad);
    CHECK(rc == -1 && bad == 2 && counts[0] == -1 && counts[1] == -1 && counts[2] == -1,
          "batch failure: set 2, counts -1 (rc %d, bad %d)", rc, bad);
    CHECK(strncmp(smartwire_error(&C), "batch: parameter set 2 of 3 failed (all sets are rolled back", 60) == 0 &&
          strstr(smartwire_error(&C), "duplicate key"),
          "batch failure: the text names the set and the outcome: %s", smartwire_error(&C));
    CHECK(strcmp(smartwire_sqlstate(&C), "23505") == 0, "batch failure: SQLSTATE of the server error ([%s])",
          smartwire_sqlstate(&C));
    sent_sql();
    CHECK(strncmp(sent_buf, "BEGIN|", 6) == 0 && strstr(sent_buf, "|ROLLBACK|") &&
          !strstr(sent_buf, "COMMIT") && smartwire_transaction_status(&C) == SMARTWIRE_TX_IDLE,
          "batch failure: ROLLBACK sent, no COMMIT, status IDLE [%s]", sent_buf);

    /* c. the caller's transaction: no BEGIN, COMMIT or ROLLBACK */
    answer_tag("BEGIN");
    smartwire_begin(&C);
    sent_sql();
    frame_E("ERROR:  Cannot insert a duplicate key into unique index\n"); frame_Z();
    rc = smartwire_execute_batch(&C, st, 3, sets, counts, &bad);
    sent_sql();
    CHECK(rc == -1 && bad == 1 && !strstr(sent_buf, "BEGIN") && !strstr(sent_buf, "COMMIT") &&
          !strstr(sent_buf, "ROLLBACK") && smartwire_transaction_status(&C) == SMARTWIRE_TX_FAILED &&
          strstr(smartwire_error(&C), "roll it back"),
          "batch in the caller's transaction: set 1 fails, the transaction is FAILED (%s) [%s]",
          smartwire_error(&C), sent_buf);

    /* d. a FAILED transaction: refused, nothing sent */
    rc = smartwire_execute_batch(&C, st, 3, sets, counts, &bad);
    CHECK(rc == -1 && bad == 0 && strcmp(sent_sql(), "") == 0 &&
          strcmp(smartwire_sqlstate(&C), "25P02") == 0 &&
          strncmp(smartwire_error(&C), "batch: the transaction is aborted", 33) == 0,
          "batch in a FAILED transaction: 25P02, no set named, nothing sent (%s)", smartwire_error(&C));
    answer_tag("ROLLBACK");
    smartwire_rollback(&C);
    sent_sql();

    /* e. the caller's transaction, all sets succeed: it stays open */
    answer_tag("BEGIN");
    smartwire_begin(&C);
    frame_C("INSERT 0 1"); frame_C("INSERT 0 1"); frame_C("INSERT 0 1"); frame_Z();
    rc = smartwire_execute_batch(&C, st, 3, sets, NULL, NULL);
    sent_sql();
    CHECK(rc == 0 && smartwire_transaction_status(&C) == SMARTWIRE_TX_ACTIVE &&
          !strstr(sent_buf, "COMMIT"), "batch in the caller's transaction: it stays open [%s]", sent_buf);
    answer_tag("ROLLBACK");
    smartwire_rollback(&C);
    sent_sql();
    smartwire_stmt_free(st);

    /* f. refused statements: nothing sent */
    const char *refused[] = {"SELECT ?", "INSERT INTO T VALUES (?); INSERT INTO T VALUES (?)",
                             "INSERT INTO T VALUES (?); -- x", "BEGIN"};
    for (size_t i = 0; i < sizeof refused / sizeof refused[0]; i++) {
        st = smartwire_prepare(&C, refused[i]);
        rc = smartwire_execute_batch(&C, st, 1, sets, counts, &bad);
        CHECK(st && rc == -1 && strcmp(sent_sql(), "") == 0 && strstr(smartwire_error(&C), "ONE INSERT"),
              "batch of [%s] refused, nothing sent", refused[i]);
        smartwire_stmt_free(st);
    }
    /* a final ';' with blanks is one statement */
    st = smartwire_prepare(&C, "UPDATE T SET A = ? ;  \n");
    answer_tag("BEGIN"); frame_C("UPDATE 2"); frame_Z(); answer_tag("COMMIT");
    rc = smartwire_execute_batch(&C, st, 1, sets, counts, &bad);
    CHECK(rc == 0 && counts[0] == 2 && strcmp(sent_sql(), "BEGIN|UPDATE T SET A = '1' \n;|COMMIT|") == 0,
          "batch with a final ';': the ';' is dropped [%s]", sent_buf);
    /* nsets 0 and < 0 */
    CHECK(smartwire_execute_batch(&C, st, 0, NULL, NULL, &bad) == 0 && strcmp(sent_sql(), "") == 0,
          "batch of 0 sets: 0, nothing sent");
    CHECK(smartwire_execute_batch(&C, st, -1, sets, NULL, &bad) == -1 && strcmp(sent_sql(), "") == 0,
          "batch of -1 sets: refused");
    CHECK(smartwire_execute_batch(&C, NULL, 1, sets, NULL, &bad) == -1, "batch of a NULL statement: refused");
    CHECK(smartwire_execute_batch(&C, st, 1, NULL, NULL, &bad) == -1 && strcmp(sent_sql(), "") == 0,
          "batch with a NULL array: refused");

    /* g. COMMIT answered with ROLLBACK: 40000, no set named */
    answer_tag("BEGIN"); frame_C("UPDATE 1"); frame_Z(); answer_tag("ROLLBACK");
    rc = smartwire_execute_batch(&C, st, 1, sets, counts, &bad);
    CHECK(rc == -1 && bad == 0 && counts[0] == -1 && strcmp(smartwire_sqlstate(&C), "40000") == 0 &&
          strncmp(smartwire_error(&C), "batch: the COMMIT of the batch failed", 37) == 0,
          "batch COMMIT rolled back: 40000 (%s)", smartwire_error(&C));
    sent_sql();
    smartwire_stmt_free(st);
    end_conn();
}

/* h. 2500 sets go in 3 messages (1000 + 1000 + 500); a failure at set 1005
 *    names 1005. */
static void chunk_tests(void)
{
    enum { N = 2500 };
    static const char *v[N];
    static char txt[N][8];
    static long long counts[N];
    for (int i = 0; i < N; i++) { snprintf(txt[i], sizeof txt[i], "%d", i + 1); v[i] = txt[i]; }
    begin_conn();
    smartwire_stmt *st = smartwire_prepare(&C, "INSERT INTO T VALUES (?)");
    answer_tag("BEGIN");
    for (int m = 0; m < 3; m++) {
        int n = m < 2 ? 1000 : 500;
        for (int i = 0; i < n; i++) frame_C("INSERT 0 1");
        frame_Z();
    }
    answer_tag("COMMIT");
    int bad = -9;
    int rc = smartwire_execute_batch(&C, st, N, v, counts, &bad);
    sent_sql();
    CHECK(rc == 0 && count_char(sent_buf, '|') == 5 && count_char(sent_buf, ';') == N &&
          smartwire_update_count(&C) == N,
          "2500 sets: BEGIN + 3 messages + COMMIT (rc %d, %d messages, %s)", rc,
          count_char(sent_buf, '|'), smartwire_error(&C));

    answer_tag("BEGIN");
    for (int i = 0; i < 1000; i++) frame_C("INSERT 0 1");
    frame_Z();
    for (int i = 0; i < 4; i++) frame_C("INSERT 0 1");
    frame_E("ERROR:  Divide by 0\n"); frame_Z();
    answer_tag("ROLLBACK");
    rc = smartwire_execute_batch(&C, st, N, v, counts, &bad);
    sent_sql();
    CHECK(rc == -1 && bad == 1005 && counts[0] == -1 && counts[N - 1] == -1 &&
          strncmp(smartwire_error(&C), "batch: parameter set 1005 of 2500 failed", 40) == 0,
          "failure in message 2: set 1005 named (bad %d: %s)", bad, smartwire_error(&C));
    CHECK(count_char(sent_buf, '|') == 4 && strstr(sent_buf, "|ROLLBACK|"),
          "failure in message 2: message 3 is never sent [%d messages]", count_char(sent_buf, '|'));
    smartwire_stmt_free(st);
    end_conn();

    /* i. the byte limit: three 30 KiB values give two messages */
    static char big[3][30 * 1024 + 1];
    const char *bv[3];
    for (int i = 0; i < 3; i++) { memset(big[i], 'a' + i, 30 * 1024); big[i][30 * 1024] = 0; bv[i] = big[i]; }
    begin_conn();
    st = smartwire_prepare(&C, "INSERT INTO T VALUES (?)");
    answer_tag("BEGIN");
    frame_C("INSERT 0 1"); frame_C("INSERT 0 1"); frame_Z();
    frame_C("INSERT 0 1"); frame_Z();
    answer_tag("COMMIT");
    rc = smartwire_execute_batch(&C, st, 3, bv, NULL, &bad);
    sent_sql();
    CHECK(rc == 0 && count_char(sent_buf, '|') == 4, "64 KiB limit: 2 sets, then 1 set (%d messages, %s)",
          count_char(sent_buf, '|'), smartwire_error(&C));
    smartwire_stmt_free(st);
    end_conn();
}

/* (#1033 review) j. Every -1 return sets every counts[i] to -1, also a
 *    refusal before the send. The counts start at 7, so a count that was
 *    not written stays 7. */
static int all_minus1(const long long *counts, int n)
{
    for (int i = 0; i < n; i++) if (counts[i] != -1) return 0;
    return 1;
}

static void refuse_counts_tests(void)
{
    long long counts[3];
    int bad = -9;
    const char *sets[] = {"1", "2", "3"};
    begin_conn();
    smartwire_stmt *ins = smartwire_prepare(&C, "INSERT INTO T VALUES (?)");
    smartwire_stmt *sel = smartwire_prepare(&C, "SELECT ?");

#define PRESET() do { counts[0] = counts[1] = counts[2] = 7; } while (0)
    PRESET();
    CHECK(smartwire_execute_batch(NULL, ins, 3, sets, counts, &bad) == -1 && all_minus1(counts, 3),
          "refused batch, NULL connection: counts -1");
    PRESET();
    CHECK(smartwire_execute_batch(&C, NULL, 3, sets, counts, &bad) == -1 && all_minus1(counts, 3),
          "refused batch, NULL statement: counts -1");
    PRESET();
    CHECK(smartwire_execute_batch(&C, ins, 3, NULL, counts, &bad) == -1 && all_minus1(counts, 3),
          "refused batch, NULL parameter array: counts -1");
    PRESET();
    CHECK(smartwire_execute_batch(&C, sel, 3, sets, counts, &bad) == -1 && all_minus1(counts, 3),
          "refused batch, a SELECT: counts -1");
    PRESET();
    C.busy = 1;
    CHECK(smartwire_execute_batch(&C, ins, 3, sets, counts, &bad) == -1 && all_minus1(counts, 3),
          "refused batch, connection busy: counts -1");
    C.busy = 0;
    PRESET();
    C.tx_failed = 1;
    CHECK(smartwire_execute_batch(&C, ins, 3, sets, counts, &bad) == -1 && all_minus1(counts, 3) &&
          strcmp(smartwire_sqlstate(&C), "25P02") == 0,
          "refused batch, FAILED transaction: counts -1, 25P02");
    C.tx_failed = 0;
#undef PRESET
    CHECK(strcmp(sent_sql(), "") == 0, "the refused batches send nothing");
    smartwire_stmt_free(ins);
    smartwire_stmt_free(sel);
    end_conn();
}

/* (#1033 review) k. Fewer CommandComplete tags than sets, with no error:
 *    a protocol error. The batch must not report success with old counts.
 *    It rolls back its own transaction, sets every count to -1 and gives
 *    SQLSTATE 08P01. In the caller's transaction it sends no ROLLBACK. */
static void short_answer_tests(void)
{
    long long counts[3] = {7, 7, 7};
    int bad = -9;
    const char *sets[] = {"1", "2", "3"};
    begin_conn();
    smartwire_stmt *st = smartwire_prepare(&C, "INSERT INTO T VALUES (?)");
    answer_tag("BEGIN");
    frame_C("INSERT 0 1"); frame_Z();             /* 1 tag for 3 sets */
    answer_tag("ROLLBACK");
    int rc = smartwire_execute_batch(&C, st, 3, sets, counts, &bad);
    sent_sql();
    CHECK(rc == -1 && all_minus1(counts, 3) && bad == 0 &&
          strcmp(smartwire_sqlstate(&C), "08P01") == 0 && strstr(smartwire_error(&C), "1 of 3"),
          "short answer, own transaction: -1, counts -1, 08P01 (rc %d, bad %d: %s)",
          rc, bad, smartwire_error(&C));
    CHECK(strstr(sent_buf, "|ROLLBACK|") && !strstr(sent_buf, "COMMIT") &&
          smartwire_transaction_status(&C) == SMARTWIRE_TX_IDLE,
          "short answer, own transaction: ROLLBACK, no COMMIT [%s]", sent_buf);

    answer_tag("BEGIN");
    smartwire_begin(&C);
    sent_sql();
    counts[0] = counts[1] = counts[2] = 7;
    frame_C("INSERT 0 1"); frame_C("INSERT 0 1"); frame_Z();   /* 2 tags for 3 sets */
    rc = smartwire_execute_batch(&C, st, 3, sets, counts, &bad);
    sent_sql();
    CHECK(rc == -1 && all_minus1(counts, 3) && strcmp(smartwire_sqlstate(&C), "08P01") == 0 &&
          !strstr(sent_buf, "ROLLBACK") && !strstr(sent_buf, "COMMIT"),
          "short answer, caller's transaction: -1, no ROLLBACK sent (%s) [%s]",
          smartwire_error(&C), sent_buf);
    answer_tag("ROLLBACK");
    smartwire_rollback(&C);
    sent_sql();
    smartwire_stmt_free(st);
    end_conn();
}

/* (#1033 review) l. prepare sends nothing and must not clear the state of
 *    the last call: the unread results of a smartwire_query_multi() stay. */
static void prepare_keeps_state_tests(void)
{
    begin_conn();
    frame_C("INSERT 0 1"); frame_C("INSERT 0 2"); frame_Z();
    smartwire_result *r = smartwire_query_multi(&C, "INSERT INTO T VALUES (1); INSERT INTO T VALUES (2)");
    CHECK(r != NULL, "query_multi of two INSERTs (%s)", r ? "" : smartwire_error(&C));
    smartwire_result_free(r);
    smartwire_stmt *st = smartwire_prepare(&C, "INSERT INTO T VALUES (?)");
    CHECK(st != NULL, "prepare between the results");
    smartwire_result *r2 = smartwire_next_result(&C);
    CHECK(r2 && strcmp(smartwire_result_tag(r2), "INSERT 0 2") == 0,
          "prepare keeps the unread second result (%s)", r2 ? smartwire_result_tag(r2) : "NULL");
    smartwire_result_free(r2);
    smartwire_stmt_free(st);
    /* a refusal still reports its error */
    CHECK(!smartwire_prepare(&C, NULL) && strstr(smartwire_error(&C), "NULL"), "prepare NULL still refused");
    end_conn();
}

int main(void)
{
    prepare_tests();
    batch_tests();
    chunk_tests();
    refuse_counts_tests();
    short_answer_tests();
    prepare_keeps_state_tests();
    if (failures) { fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    printf("stmt_981_test: all passed\n");
    return 0;
}
