/*
 * Regression test for #981 (transactions): smartwire_begin(),
 * smartwire_commit() and smartwire_rollback().
 *
 *   - begin sends BEGIN; with a transaction open it sends nothing (25001).
 *   - commit sends COMMIT; with no transaction open it sends nothing
 *     (25P01); in a FAILED transaction it sends ROLLBACK and fails (40000);
 *     a COMMIT that the server answers with ROLLBACK fails (40000).
 *   - rollback sends ROLLBACK, also with no transaction open.
 *   - A NULL connection fails, and a stream that is open refuses them.
 *
 * Unity build with a socketpair fake server (test/fake_wire_981.h).
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"
#include "fake_wire_981.h"

int main(void)
{
    /* begin from IDLE */
    begin_conn();
    answer_tag("BEGIN");
    int rc = smartwire_begin(&C);
    CHECK(rc == 0 && strcmp(sent_sql(), "BEGIN|") == 0 &&
          smartwire_transaction_status(&C) == SMARTWIRE_TX_ACTIVE,
          "begin: sends BEGIN, status ACTIVE (rc %d, sent [%s])", rc, sent_buf);

    /* begin while ACTIVE: refused, nothing sent */
    rc = smartwire_begin(&C);
    CHECK(rc == -1 && strcmp(sent_sql(), "") == 0 &&
          strcmp(smartwire_sqlstate(&C), "25001") == 0 &&
          smartwire_transaction_status(&C) == SMARTWIRE_TX_ACTIVE,
          "begin in a transaction: refused with 25001, nothing sent (rc %d, [%s], %s)",
          rc, sent_buf, smartwire_error(&C));

    /* commit from ACTIVE */
    answer_tag("COMMIT");
    rc = smartwire_commit(&C);
    CHECK(rc == 0 && strcmp(sent_sql(), "COMMIT|") == 0 &&
          smartwire_transaction_status(&C) == SMARTWIRE_TX_IDLE,
          "commit: sends COMMIT, status IDLE (rc %d, sent [%s])", rc, sent_buf);

    /* commit from IDLE: refused, nothing sent */
    rc = smartwire_commit(&C);
    CHECK(rc == -1 && strcmp(sent_sql(), "") == 0 &&
          strcmp(smartwire_sqlstate(&C), "25P01") == 0,
          "commit with no transaction: refused with 25P01, nothing sent (rc %d, [%s], %s)",
          rc, sent_buf, smartwire_error(&C));

    /* rollback from IDLE: sent, the server answers with a notice */
    frame_N("NOTICE:  there is no transaction in progress\n");
    answer_tag("ROLLBACK");
    rc = smartwire_rollback(&C);
    CHECK(rc == 0 && strcmp(sent_sql(), "ROLLBACK|") == 0 &&
          smartwire_transaction_status(&C) == SMARTWIRE_TX_IDLE,
          "rollback with no transaction: sends ROLLBACK, returns 0 (rc %d, [%s])", rc, sent_buf);

    /* a FAILED transaction: commit sends ROLLBACK and fails with 40000 */
    answer_tag("BEGIN");
    frame_E("ERROR:  Divide by 0\n"); frame_Z();
    smartwire_begin(&C);
    smartwire_result_free(smartwire_query(&C, "SELECT 1/0"));
    sent_sql();
    CHECK(smartwire_transaction_status(&C) == SMARTWIRE_TX_FAILED, "a server error fails the transaction");
    rc = smartwire_begin(&C);
    CHECK(rc == -1 && strcmp(sent_sql(), "") == 0 && strcmp(smartwire_sqlstate(&C), "25001") == 0,
          "begin in a FAILED transaction: refused with 25001 (rc %d)", rc);
    answer_tag("ROLLBACK");
    rc = smartwire_commit(&C);
    CHECK(rc == -1 && strcmp(sent_sql(), "ROLLBACK|") == 0 &&
          strcmp(smartwire_sqlstate(&C), "40000") == 0 &&
          smartwire_transaction_status(&C) == SMARTWIRE_TX_IDLE,
          "commit of a FAILED transaction: ROLLBACK sent, 40000 (rc %d, [%s], %s)",
          rc, sent_buf, smartwire_error(&C));

    /* rollback of a FAILED transaction */
    answer_tag("BEGIN");
    frame_E("ERROR:  Divide by 0\n"); frame_Z();
    smartwire_begin(&C);
    smartwire_result_free(smartwire_query(&C, "SELECT 1/0"));
    sent_sql();
    answer_tag("ROLLBACK");
    rc = smartwire_rollback(&C);
    CHECK(rc == 0 && strcmp(sent_sql(), "ROLLBACK|") == 0 &&
          smartwire_transaction_status(&C) == SMARTWIRE_TX_IDLE,
          "rollback of a FAILED transaction: status IDLE (rc %d)", rc);

    /* a COMMIT that the server rolls back */
    answer_tag("BEGIN");
    smartwire_begin(&C);
    answer_tag("ROLLBACK");
    rc = smartwire_commit(&C);
    CHECK(rc == -1 && strcmp(smartwire_sqlstate(&C), "40000") == 0 &&
          smartwire_transaction_status(&C) == SMARTWIRE_TX_IDLE,
          "commit answered with ROLLBACK: 40000 (rc %d, %s)", rc, smartwire_error(&C));
    sent_sql();

    /* the connection is in step after all of this */
    answer_select1();
    smartwire_result *r = smartwire_query(&C, "SELECT 1");
    CHECK(r && strcmp(smartwire_value(r, 0, 0), "1") == 0, "in step: SELECT 1 = 1");
    smartwire_result_free(r);
    sent_sql();

    /* an open stream refuses the helpers, and nothing is sent */
    {
        const char *n[] = {"ONE"}; const int t[] = {23}; const char *v[] = {"1"};
        frame_T(1, n, t); frame_D(1, v); frame_C("SELECT 1"); frame_Z();
    }
    smartwire_stream *s = smartwire_stream_open(&C, "SELECT 1");
    sent_sql();
    rc = smartwire_begin(&C);
    int rc2 = smartwire_commit(&C), rc3 = smartwire_rollback(&C);
    CHECK(s && rc == -1 && rc2 == -1 && rc3 == -1 && strcmp(sent_sql(), "") == 0 &&
          strstr(smartwire_error(&C), "a stream is open"),
          "an open stream refuses begin, commit and rollback (%s)", smartwire_error(&C));
    smartwire_stream_close(s);
    end_conn();

    /* NULL handle */
    CHECK(smartwire_begin(NULL) == -1 && smartwire_commit(NULL) == -1 &&
          smartwire_rollback(NULL) == -1, "NULL connection: -1");

    if (failures) { fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    printf("tx_981_test: all passed\n");
    return 0;
}
