/*
 * Batch B1 (CATALOG-AND-LOAD.md section 6 and the scanner rules):
 *   a. NPS block comments NEST. Every scanner counts the depth: the
 *      placeholder scan, the first-keyword scan, the DATESTYLE guard, the
 *      transaction-end scan and the DDL fragment check.
 *   b. smartwire_transaction(): commit on success, rollback when the block
 *      fails, a nested block and an open transaction are refused, COMMIT or
 *      ROLLBACK inside the block is refused with nothing sent, a caught
 *      statement error ends in a rollback and never in a commit.
 *   c. smartwire_callproc(): the name check and the bound values.
 * Unity build, socketpair fake server.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"
#include "fake_wire_981.h"

static int ddl_refused(const char *text)
{
    sw_ddl_ctx x;
    memset(&x, 0, sizeof x);
    x.c = &C;
    x.object = "table";
    C.err[0] = 0;
    return sw_ddl_raw_check(&x, "f", text, 0, 0) != 0;
}

static int blk_ok(smartwire_conn *c, void *arg) { (void)arg; smartwire_result_free(smartwire_query(c, "INSERT INTO t VALUES (1)")); return 0; }
static int blk_fail(smartwire_conn *c, void *arg) { (void)c; (void)arg; return 7; }
static int blk_calls(smartwire_conn *c, void *arg)
{
    int *rcs = arg;                      /* begin, commit, rollback: all refused */
    rcs[0] = smartwire_begin(c); rcs[1] = smartwire_commit(c); rcs[2] = smartwire_rollback(c);
    return 0;
}
static int blk_sql_commit(smartwire_conn *c, void *arg)
{
    int *seen = arg;
    smartwire_result *r = smartwire_query(c, "/* x */ COMMIT");
    *seen = r == NULL;
    r = smartwire_query(c, "SELECT 1; rollback");
    *seen += r == NULL;
    r = smartwire_query(c, "SELECT 'commit'");   /* text, not a statement */
    if (r) { *seen += 10; smartwire_result_free(r); }
    return 0;
}
static int blk_nested(smartwire_conn *c, void *arg) { int *rc = arg; *rc = smartwire_transaction(c, blk_ok, NULL); return 0; }
static int blk_caught(smartwire_conn *c, void *arg)
{
    (void)arg;
    smartwire_result_free(smartwire_query(c, "SELECT 1/0"));   /* error ignored by the block */
    return 0;
}

static smartwire_stream *leaked_stream;
static int blk_stream_open(smartwire_conn *c, void *arg)
{
    (void)arg;
    leaked_stream = smartwire_stream_open(c, "SELECT x");   /* left open on purpose */
    return leaked_stream ? 0 : 5;
}
static int blk_stream_open_fail(smartwire_conn *c, void *arg) { blk_stream_open(c, arg); return 9; }
static void answer_rows3(void)
{
    const char *n[] = {"X"}; const int t[] = {23}; const char *v1[] = {"1"}, *v2[] = {"2"}, *v3[] = {"3"};
    frame_T(1, n, t); frame_D(1, v1); frame_D(1, v2); frame_D(1, v3); frame_C("SELECT 3"); frame_Z();
}

int main(void)
{
    begin_conn();
    sw_scan sc;

    /* a. nested block comments */
    C.err[0] = 0;
    CHECK(sw_scan_sql(&C, "SELECT /* a /* b ? */ ? */ ?", &sc) == 0 && sc.n == 1,
          "placeholder: a nested comment hides the '?' inside it (n=%d)", sc.n);
    sw_scan_free(&sc);
    CHECK(sw_scan_sql(&C, "SELECT /* a /* b */ ?", &sc) != 0, "placeholder: the inner end does not close the outer comment");
    CHECK(sw_scan_sql(&C, "SELECT /* a /* b */ c */ ?; ?", &sc) == 0 && sc.n == 2 && sc.nsemi == 1,
          "placeholder: text after the outer end is SQL again (n=%d)", sc.n);
    sw_scan_free(&sc);
    CHECK(!sw_first_keyword_is("/* a /* b */ ROLLBACK */ SELECT 1", "ROLLBACK"),
          "first keyword: ROLLBACK inside a nested comment is not a keyword");
    CHECK(sw_first_keyword_is("/* a /* b */ c */ ROLLBACK", "ROLLBACK"), "first keyword: ROLLBACK after a nested comment");
    CHECK(!sw_sets_datestyle("/* a /* b */ SET DATESTYLE TO 'SQL' */ SELECT 1"), "datestyle: not inside a nested comment");
    CHECK(sw_sets_datestyle("/* a /* b */ c */ SET DATESTYLE TO 'SQL'"), "datestyle: after a nested comment");
    CHECK(ddl_refused("x /* a /* b */ c */ ; DROP TABLE t"), "fragment: ';' after a nested comment is refused");
    CHECK(!ddl_refused("x /* a /* b */ ; c */ y"), "fragment: ';' inside a nested comment is not a statement end");

    /* b. transaction */
    answer_tag("BEGIN"); answer_tag("INSERT 0 1"); answer_tag("COMMIT");
    int rc = smartwire_transaction(&C, blk_ok, NULL);
    CHECK(rc == 0 && strcmp(sent_sql(), "BEGIN|INSERT INTO t VALUES (1)|COMMIT|") == 0 &&
          smartwire_transaction_status(&C) == SMARTWIRE_TX_IDLE,
          "transaction: BEGIN, the block, COMMIT (rc %d, [%s])", rc, sent_buf);

    answer_tag("BEGIN"); answer_tag("ROLLBACK");
    rc = smartwire_transaction(&C, blk_fail, NULL);
    CHECK(rc == -1 && strcmp(sent_sql(), "BEGIN|ROLLBACK|") == 0 && strstr(smartwire_error(&C), "returned 7"),
          "transaction: a failing block rolls back and says why (rc %d, [%s], %s)", rc, sent_buf, smartwire_error(&C));

    answer_tag("BEGIN");
    rc = smartwire_begin(&C);
    sent_sql();
    CHECK(rc == 0, "setup: a transaction of the caller is open");
    rc = smartwire_transaction(&C, blk_ok, NULL);
    CHECK(rc == -1 && strcmp(sent_sql(), "") == 0 && strstr(smartwire_error(&C), "25001"),
          "transaction: refused inside an open transaction, nothing sent (%s)", smartwire_error(&C));
    answer_tag("ROLLBACK");
    smartwire_rollback(&C);
    sent_sql();

    {
        int rcs[3] = { 0, 0, 0 };
        answer_tag("BEGIN"); answer_tag("COMMIT");
        rc = smartwire_transaction(&C, blk_calls, rcs);
        CHECK(rc == 0 && rcs[0] == -1 && rcs[1] == -1 && rcs[2] == -1 && strcmp(sent_sql(), "BEGIN|COMMIT|") == 0,
              "transaction: begin, commit and rollback calls inside the block are refused, only the block's own COMMIT goes "
              "(rc %d, %d %d %d, [%s])", rc, rcs[0], rcs[1], rcs[2], sent_buf);
    }

    {
        int seen = 0;
        answer_tag("BEGIN"); answer_select1(); answer_tag("COMMIT");
        rc = smartwire_transaction(&C, blk_sql_commit, &seen);
        const char *sent = sent_sql();
        CHECK(rc == 0 && seen == 12 && strcmp(sent, "BEGIN|SELECT 'commit'|COMMIT|") == 0,
              "transaction: COMMIT and ROLLBACK as SQL text are refused, nothing sent (rc %d, seen %d, [%s])",
              rc, seen, sent);
    }

    {
        int inner = 0;
        answer_tag("BEGIN"); answer_tag("COMMIT");
        rc = smartwire_transaction(&C, blk_nested, &inner);
        CHECK(inner == -1 && strcmp(sent_sql(), "BEGIN|COMMIT|") == 0,
              "transaction: a nested block is refused, nothing sent for it (inner %d, [%s])", inner, sent_buf);
    }

    answer_tag("BEGIN"); frame_E("ERROR:  Divide by 0\n"); frame_Z(); answer_tag("ROLLBACK");
    rc = smartwire_transaction(&C, blk_caught, NULL);
    CHECK(rc == -1 && strcmp(sent_sql(), "BEGIN|SELECT 1/0|ROLLBACK|") == 0 && strstr(smartwire_error(&C), "40000") &&
          smartwire_transaction_status(&C) == SMARTWIRE_TX_IDLE,
          "transaction: a caught statement error ends in ROLLBACK, never COMMIT (rc %d, [%s], %s)",
          rc, sent_buf, smartwire_error(&C));

    /* b2. a stream that the block leaves open: the transaction still ends */
    answer_tag("BEGIN"); answer_rows3(); answer_tag("COMMIT");
    rc = smartwire_transaction(&C, blk_stream_open, NULL);
    CHECK(rc == 0 && strcmp(sent_sql(), "BEGIN|SELECT x|COMMIT|") == 0 && C.stream == NULL &&
          smartwire_transaction_status(&C) == SMARTWIRE_TX_IDLE && C.in_tx == 0,
          "transaction: an open stream is closed, then COMMIT (rc %d, [%s], %s)", rc, sent_buf, smartwire_error(&C));
    answer_tag("BEGIN"); answer_rows3(); answer_tag("ROLLBACK");
    rc = smartwire_transaction(&C, blk_stream_open_fail, NULL);
    CHECK(rc == -1 && strcmp(sent_sql(), "BEGIN|SELECT x|ROLLBACK|") == 0 && C.stream == NULL && C.in_tx == 0 &&
          smartwire_transaction_status(&C) == SMARTWIRE_TX_IDLE,
          "transaction: a failed block with an open stream closes it, then ROLLBACK (rc %d, [%s])", rc, sent_buf);

    CHECK(smartwire_transaction(&C, NULL, NULL) == -1 && strcmp(sent_sql(), "") == 0, "transaction: a NULL block is refused");
    CHECK(smartwire_transaction(NULL, blk_ok, NULL) == -1, "transaction: a NULL connection fails");

    /* c. callproc */
    const char *v[] = { "a'b", NULL };
    answer_tag("CALL");
    smartwire_result *r = smartwire_callproc(&C, "ADMIN.P1", 2, v);
    CHECK(r != NULL && strcmp(sent_sql(), "CALL ADMIN.P1('a''b',NULL)|") == 0, "callproc: values are bound (%s) [%s]", smartwire_error(&C), sent_buf);
    if (r) smartwire_result_free(r);
    static const char *bad[] = { "p(); DROP TABLE t", "p;", "a.b.c", "1p", "", ".p", "a.", "\"unterminated",
                                 "\"\"", "p q", "p --x", "a\"b" };
    for (size_t i = 0; i < sizeof bad / sizeof *bad; i++) {
        r = smartwire_callproc(&C, bad[i], 0, NULL);
        CHECK(r == NULL && strcmp(sent_sql(), "") == 0, "callproc: the name [%s] is refused, nothing sent", bad[i]);
    }
    answer_tag("CALL");
    r = smartwire_callproc(&C, "\"My \"\"Proc\"", 0, NULL);
    CHECK(r != NULL && strstr(sent_sql(), "CALL \"My \"\"Proc\"()|") != NULL, "callproc: a quoted name with a doubled quote");
    if (r) smartwire_result_free(r);
    CHECK(smartwire_callproc(&C, "p", 1, NULL) == NULL, "callproc: a count with no array is refused");
    CHECK(smartwire_callproc(NULL, "p", 0, NULL) == NULL, "callproc: a NULL connection fails");

    end_conn();
    if (failures) { fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    printf("b1_api_test: all ok\n");
    return 0;
}
