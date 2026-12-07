/*
 * Live proof for #153 against real appliances: empty SQL, multi-statement SQL,
 * failed transactions and notices. Opt-in like verify_e2e (it needs the lab):
 *
 *   make build/protocol_sync_e2e
 *   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
 *   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=SWTEST ./build/protocol_sync_e2e
 *
 * It creates only SWC_153, SWC_153B and SWC_153C, drops them at the end, and checks
 * that no SWC_ object remains.
 */
#include "smartwire.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const char *H;
static int pass, fail;
static smartwire_conn *C, *C2;

#define CHECK(cond, name) do { if (cond) { pass++; printf("[%s] ok   %s\n", H, name); } \
    else { fail++; printf("[%s] FAIL %s (error: %s)\n", H, name, smartwire_error(C)); } } while (0)

static smartwire_conn *open_conn(void)
{
    char err[512];
    smartwire_conn *c = smartwire_connect(H, 5480, getenv("SMARTWIRE_TEST_DB"),
                                          getenv("SMARTWIRE_TEST_USER"),
                                          getenv("SMARTWIRE_TEST_PASSWORD"), 0, err, sizeof err);
    if (!c) printf("[%s] FAIL connect: %s\n", H, err);
    return c;
}

/* One row, first value == want */
static int value_is(smartwire_conn *c, const char *sql, const char *want)
{
    smartwire_result *r = smartwire_query(c, sql);
    int ok = r && smartwire_nrows(r) == 1 && smartwire_value(r, 0, 0) &&
             strcmp(smartwire_value(r, 0, 0), want) == 0;
    if (!ok && r && smartwire_nrows(r) >= 1)
        printf("     %s gave [%s]\n", sql, smartwire_value(r, 0, 0) ? smartwire_value(r, 0, 0) : "NULL");
    smartwire_result_free(r);
    return ok;
}

static int exec_ok(smartwire_conn *c, const char *sql)
{
    smartwire_result *r = smartwire_query(c, sql);
    smartwire_result_free(r);
    return r != NULL;
}

static int notice_has(const char *needle)
{
    for (int i = 0; i < smartwire_notice_count(C); i++)
        if (strstr(smartwire_notice(C, i), needle)) return 1;
    return 0;
}

static void run(void)
{
    smartwire_result *r;
    C = open_conn();
    C2 = open_conn();
    if (!C || !C2) { fail++; smartwire_close(C); smartwire_close(C2); return; }
    smartwire_result_free(smartwire_query(C, "DROP TABLE SWC_153 IF EXISTS"));
    smartwire_result_free(smartwire_query(C, "DROP TABLE SWC_153B IF EXISTS"));
    smartwire_result_free(smartwire_query(C, "DROP TABLE SWC_153C IF EXISTS"));

    /* A: empty, blank and comment-only SQL */
    r = smartwire_query(C, "");
    CHECK(!r && strstr(smartwire_error(C), "empty SQL"), "A_empty_refused");
    r = smartwire_query(C, "   ");
    CHECK(!r && strstr(smartwire_error(C), "empty SQL"), "A_blank_refused");
    r = smartwire_query(C, "-- c");
    CHECK(r && smartwire_ncols(r) == 0, "A_comment_only_empty_result");
    smartwire_result_free(r);
    CHECK(value_is(C, "SELECT 42", "42"), "A_then_SELECT_42");
    CHECK(value_is(C, "SELECT 43", "43"), "A_then_SELECT_43");

    /* D: multi-statement SQL */
    CHECK(value_is(C, "SELECT 1 AS x; SELECT 2 AS y", "2"), "D_query_gives_last");
    CHECK(value_is(C, "SELECT 42 AS later", "42"), "D_then_SELECT_42");
    CHECK(value_is(C, "SELECT 43", "43"), "D_then_SELECT_43");
    r = smartwire_query_multi(C, "SELECT 1 AS x; SELECT 2 AS y; SELECT 3 AS z");
    int seq_ok = r && strcmp(smartwire_value(r, 0, 0), "1") == 0;
    smartwire_result_free(r);
    r = smartwire_next_result(C);
    seq_ok = seq_ok && r && strcmp(smartwire_value(r, 0, 0), "2") == 0;
    smartwire_result_free(r);
    r = smartwire_next_result(C);
    seq_ok = seq_ok && r && strcmp(smartwire_value(r, 0, 0), "3") == 0;
    smartwire_result_free(r);
    seq_ok = seq_ok && !smartwire_next_result(C) && !*smartwire_error(C);
    CHECK(seq_ok, "D_multi_three_results_in_order");
    r = smartwire_query_multi(C, "SELECT 1; SELECT 1/0; SELECT 3");
    int e_ok = r && strcmp(smartwire_value(r, 0, 0), "1") == 0;
    smartwire_result_free(r);
    e_ok = e_ok && !smartwire_next_result(C) && strstr(smartwire_error(C), "Divide by 0");
    CHECK(e_ok, "D_multi_error_after_first_result");
    CHECK(value_is(C, "SELECT 42", "42"), "D_then_SELECT_42_after_error");
    /* real tables (dbos 'X'/'Y' frames) in one string */
    r = smartwire_query_multi(C, "CREATE TABLE SWC_153 (a int); INSERT INTO SWC_153 VALUES (1); "
                                 "INSERT INTO SWC_153 VALUES (2); SELECT a FROM SWC_153 ORDER BY a; "
                                 "SELECT count(*) FROM SWC_153");
    int t_ok = r && smartwire_result_tag(r) && strcmp(smartwire_result_tag(r), "CREATE TABLE") == 0;
    smartwire_result_free(r);
    r = smartwire_next_result(C);
    t_ok = t_ok && r && smartwire_result_update_count(r) == 1;
    smartwire_result_free(r);
    smartwire_result_free(smartwire_next_result(C));
    r = smartwire_next_result(C);
    t_ok = t_ok && r && smartwire_nrows(r) == 2 && strcmp(smartwire_value(r, 1, 0), "2") == 0;
    smartwire_result_free(r);
    r = smartwire_next_result(C);
    t_ok = t_ok && r && strcmp(smartwire_value(r, 0, 0), "2") == 0;
    smartwire_result_free(r);
    t_ok = t_ok && !smartwire_next_result(C) && !*smartwire_error(C);
    CHECK(t_ok, "D_multi_real_table_ddl_dml_select");

    /* B: a failed transaction (the issue's steps) */
    CHECK(exec_ok(C, "CREATE TABLE SWC_153B (a int)"), "B_setup");
    CHECK(exec_ok(C, "BEGIN") && smartwire_transaction_status(C) == SMARTWIRE_TX_ACTIVE, "B_begin");
    CHECK(exec_ok(C, "INSERT INTO SWC_153B VALUES (3)"), "B_insert_3");
    CHECK(!exec_ok(C, "SELECT 1/0") && smartwire_transaction_status(C) == SMARTWIRE_TX_FAILED,
          "B_error_marks_failed");
    CHECK(!exec_ok(C, "SELECT 5") && strstr(smartwire_error(C), "25P02"), "B_select_refused");
    CHECK(!exec_ok(C, "INSERT INTO SWC_153B VALUES (4)") && strstr(smartwire_error(C), "25P02"),
          "B_insert_refused");
    CHECK(!exec_ok(C, "COMMIT") && strstr(smartwire_error(C), "40000") &&
          smartwire_transaction_status(C) == SMARTWIRE_TX_IDLE, "B_commit_fails_rolls_back");
    CHECK(value_is(C2, "SELECT count(*) FROM SWC_153B", "0"), "B_other_session_sees_nothing");
    /* the second and third transactions are real */
    CHECK(exec_ok(C, "BEGIN WORK") && exec_ok(C, "INSERT INTO SWC_153B VALUES (5)") &&
          exec_ok(C, "COMMIT WORK"), "B_tx2_commit");
    CHECK(value_is(C2, "SELECT count(*) FROM SWC_153B WHERE a = 5", "1"), "B_tx2_visible");
    CHECK(exec_ok(C, "BEGIN") && exec_ok(C, "INSERT INTO SWC_153B VALUES (6)") &&
          exec_ok(C, "ROLLBACK"), "B_tx3_rollback");
    CHECK(value_is(C2, "SELECT count(*) FROM SWC_153B", "1"), "B_tx3_not_visible");
    CHECK(exec_ok(C, "BEGIN") && exec_ok(C, "BEGIN") &&
          notice_has("already a transaction in progress"), "B_nested_begin_notice");
    CHECK(exec_ok(C, "ROLLBACK") && smartwire_transaction_status(C) == SMARTWIRE_TX_IDLE,
          "B_rollback_idle");
    /* "BEGIN; bad" in one string ends with an open, failed transaction */
    CHECK(!exec_ok(C, "BEGIN; SELECT 1/0") && smartwire_transaction_status(C) == SMARTWIRE_TX_FAILED,
          "B_begin_and_error_in_one_string");
    CHECK(exec_ok(C, "/* end */ ROLLBACK") && value_is(C, "SELECT 42", "42"), "B_rollback_then_in_step");

    /* review finding 1: smartwire_query never drops rows or the count of a
     * multi-statement string in silence (the pre-0.2.8 rule, measured live) */
    CHECK(value_is(C, "SELECT 7 AS a; COMMIT", "7"), "R1_select_then_commit_keeps_rows");
    CHECK(exec_ok(C, "CREATE TABLE SWC_153C (a int)") &&
          value_is(C, "SELECT 7 AS a; DROP TABLE SWC_153C", "7"), "R1_select_then_drop_keeps_rows");
    CHECK(value_is(C, "INSERT INTO SWC_153B VALUES (9); SELECT 8 AS b", "8") &&
          smartwire_update_count(C) == 1, "R1_insert_then_select_rows_and_count");
    CHECK(value_is(C, "SELECT a FROM SWC_153B WHERE a < 0; SELECT 9 AS c", "9"),
          "R1_last_row_returning_statement");
    /* review finding 6: "; ROLLBACK" ends a failed transaction */
    CHECK(exec_ok(C, "BEGIN") && !exec_ok(C, "SELECT 1/0") && exec_ok(C, "; ROLLBACK") &&
          smartwire_transaction_status(C) == SMARTWIRE_TX_IDLE, "R6_semicolon_rollback");
    /* review finding 2: a refused call leaves no notice of the call before */
    smartwire_result_free(smartwire_query(C, "EXPLAIN SELECT 1"));
    r = smartwire_query_params(C, "SELECT ?", 0, NULL);
    CHECK(!r && smartwire_notice_count(C) == 0, "R2_refused_call_clears_notices");

    /* C: notices */
    r = smartwire_query(C, "EXPLAIN SELECT 1");
    CHECK(r && notice_has("QUERY PLAN"), "C_explain_plan");
    smartwire_result_free(r);
    r = smartwire_query(C, "EXPLAIN VERBOSE SELECT a FROM SWC_153");
    CHECK(r && smartwire_notice_count(C) >= 1, "C_explain_verbose");
    smartwire_result_free(r);
    r = smartwire_query(C, "SHOW DATESTYLE");
    CHECK(r && notice_has("ISO"), "C_show_datestyle");
    smartwire_result_free(r);
    r = smartwire_query(C, "SHOW TRANSACTION ISOLATION LEVEL");
    CHECK(r && smartwire_notice_count(C) >= 1, "C_show_isolation");
    if (smartwire_notice_count(C)) printf("     %s", smartwire_notice(C, 0));
    smartwire_result_free(r);
    CHECK(value_is(C, "SELECT 42", "42") && smartwire_notice_count(C) == 0, "C_cleared_next_call");

    /* cleanup */
    CHECK(exec_ok(C, "DROP TABLE SWC_153") && exec_ok(C, "DROP TABLE SWC_153B"), "cleanup_drop");
    smartwire_result_free(smartwire_query(C, "DROP TABLE SWC_153C IF EXISTS"));
    CHECK(value_is(C2, "SELECT count(*) FROM _v_object_data WHERE objname LIKE 'SWC_%'", "0"),
          "cleanup_no_SWC_objects");
    smartwire_close(C);
    smartwire_close(C2);
}

int main(void)
{
    const char *hosts = getenv("SMARTWIRE_TEST_HOSTS");
    if (!hosts || !*hosts || !getenv("SMARTWIRE_TEST_USER") ||
        !getenv("SMARTWIRE_TEST_PASSWORD") || !getenv("SMARTWIRE_TEST_DB")) {
        fprintf(stderr, "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, "
                        "SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB\n");
        return 2;
    }
    char buf[1024];
    snprintf(buf, sizeof buf, "%s", hosts);
    int rc = 0;
    for (char *tok = strtok(buf, ","); tok; tok = strtok(NULL, ",")) {
        H = tok;
        pass = fail = 0;
        run();
        printf("[%s] %d passed, %d failed\n", H, pass, fail);
        if (fail) rc = 1;
    }
    return rc;
}
