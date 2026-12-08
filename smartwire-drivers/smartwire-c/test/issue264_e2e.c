/*
 * Live proof for #264, #251, #275 and #282 against the lab appliances.
 * Opt-in like protocol_sync_e2e (it needs the lab):
 *
 *   make build/issue264_e2e
 *   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
 *   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=SWTEST ./build/issue264_e2e
 *
 * Unity build: the #282 probe hides a failed transaction from the library
 * (tx_failed = 0), so that a raw COMMIT reaches the server, and the #264
 * probes call the recovery functions on a real connection. Short statements
 * only: NPS 7.2 restarts when a client closes its socket under a running
 * query, so no probe closes while a statement runs. It creates only SW264_T
 * and drops it at the end.
 */
#include "../src/smartwire.c"

static const char *H;
static int pass, fail;

#define CHECK(cond, ...) do { if (cond) { pass++; printf("[%s] ok   ", H); } \
    else { fail++; printf("[%s] FAIL ", H); } printf(__VA_ARGS__); printf("\n"); } while (0)

static smartwire_conn *open_conn(void)
{
    char err[512];
    smartwire_conn *c = smartwire_connect(H, 5480, getenv("SMARTWIRE_TEST_DB"),
                                          getenv("SMARTWIRE_TEST_USER"),
                                          getenv("SMARTWIRE_TEST_PASSWORD"), 0, err, sizeof err);
    if (!c) printf("[%s] FAIL connect: %s\n", H, err);
    return c;
}

static int exec_ok(smartwire_conn *c, const char *sql)
{
    smartwire_result *r = smartwire_query(c, sql);
    smartwire_result_free(r);
    return r != NULL;
}

static const char *value(smartwire_conn *c, const char *sql, char *out, size_t n)
{
    smartwire_result *r = smartwire_query(c, sql);
    if (!r) snprintf(out, n, "ERR: %s", smartwire_error(c));
    else snprintf(out, n, "%s", smartwire_nrows(r) == 1 && smartwire_value(r, 0, 0)
                                ? smartwire_value(r, 0, 0) : "(no row)");
    smartwire_result_free(r);
    return out;
}

/* Send a short statement on the wire without reading its answer. */
static int send_raw(smartwire_conn *c, const char *sql)
{
    size_t n = strlen(sql);
    unsigned char *m = malloc(n + 6);
    m[0] = 'P'; memset(m + 1, 0xFF, 4); memcpy(m + 5, sql, n + 1);
    int rc = raw_write(c, m, n + 6);
    free(m);
    return rc;
}

static void run(void)
{
    char v[600];
    smartwire_result *r;
    smartwire_conn *c = open_conn();
    if (!c) { fail++; return; }
    exec_ok(c, "DROP TABLE SW264_T IF EXISTS");
    CHECK(exec_ok(c, "CREATE TABLE SW264_T (a INT)"), "create SW264_T");

    /* #251 no false alarm: a good COMMIT still commits */
    exec_ok(c, "BEGIN");
    exec_ok(c, "INSERT INTO SW264_T VALUES (1)");
    r = smartwire_query(c, "COMMIT");
    CHECK(r != NULL, "#251 a good COMMIT succeeds [%s]", smartwire_error(c));
    smartwire_result_free(r);
    CHECK(strcmp(value(c, "SELECT COUNT(*) FROM SW264_T", v, sizeof v), "1") == 0,
          "#251 the good COMMIT committed (%s)", v);

    /* the library's own guard: a failed transaction's COMMIT is refused */
    exec_ok(c, "BEGIN");
    exec_ok(c, "INSERT INTO SW264_T VALUES (2)");
    exec_ok(c, "SELECT 1/0");
    r = smartwire_query(c, "COMMIT");
    CHECK(!r && strstr(smartwire_error(c), "SQLSTATE 40000"),
          "guard: COMMIT of a failed transaction gives 40000 [%s]", smartwire_error(c));

    /* #282 probe: hide the failure from the library, so a raw COMMIT goes
     * to the server. Its answer (tag COMMIT + notice) must give 40000. */
    exec_ok(c, "BEGIN");
    exec_ok(c, "INSERT INTO SW264_T VALUES (3)");
    exec_ok(c, "SELECT 1/0");
    c->tx_failed = 0;                           /* a failure the client did not see */
    r = smartwire_query(c, "COMMIT");
    CHECK(!r && strstr(smartwire_error(c), "rolled back, not committed") &&
          strstr(smartwire_error(c), "SQLSTATE 40000") &&
          sw_contains_ci(smartwire_error(c), "COMMIT ignored"),
          "#282 a raw COMMIT that the server ignored gives 40000 with the notice [%s]",
          smartwire_error(c));
    CHECK(smartwire_transaction_status(c) == SMARTWIRE_TX_IDLE, "#282 the transaction is over");
    CHECK(strcmp(value(c, "SELECT COUNT(*) FROM SW264_T", v, sizeof v), "1") == 0,
          "#282 nothing was committed: still 1 row (%s)", v);

    /* #275 on a live connection: out-of-range indexes give error values */
    r = smartwire_query(c, "SELECT 7 AS N");
    CHECK(r && smartwire_col_name(r, 5) == NULL && smartwire_col_oid(r, -1) == -1 &&
          smartwire_value(r, 3, 0) == NULL && smartwire_update_count(NULL) == -1 &&
          smartwire_error(NULL) != NULL, "#275 error values, no crash");
    smartwire_result_free(r);

    /* #264 boundary recovery on a real server: a short statement is on the
     * wire and the library cancels and drains it. The connection stays. */
    sw_qstate q; memset(&q, 0, sizeof q);
    CHECK(send_raw(c, "SELECT 42") == 0, "#264 statement sent");
    c->q = &q;
    nz_set_err(c, "simulated boundary failure");
    int rec = sw_recover(c);
    c->q = NULL;
    CHECK(rec == 0 && !c->closed && strstr(smartwire_error(c), "stays open"),
          "#264 cancel and drain to 'Z' keep the connection [%s]", smartwire_error(c));
    CHECK(strcmp(value(c, "SELECT 43", v, sizeof v), "43") == 0,
          "#264 the next query returns its own answer (%s)", v);

    exec_ok(c, "DROP TABLE SW264_T");
    CHECK(strcmp(value(c, "SELECT COUNT(*) FROM _V_TABLE WHERE TABLENAME = 'SW264_T'", v, sizeof v),
                 "0") == 0, "SW264_T dropped (%s)", v);

    /* #264 abandon on a real server: the statement ended (we read its
     * answer first), then cancel, wait for the cancel socket, close. */
    CHECK(send_raw(c, "SELECT 44") == 0, "#264 statement sent for the abandon probe");
    {
        unsigned char b[512];
        usleep(300000);                          /* the short statement is done */
        while (read(c->fd, b, sizeof b) > 0) {}  /* take its answer (non-blocking) */
    }
    sw_abandon(c);
    CHECK(c->closed && c->fd < 0, "#264 abandon cancels, then closes [%s]", smartwire_error(c));
    r = smartwire_query(c, "SELECT 45");
    CHECK(!r && strcmp(smartwire_error(c), "connection closed") == 0,
          "#264 later calls fail with connection closed");
    smartwire_close(c);

    /* the appliance is still up: a new connection answers */
    smartwire_conn *c2 = open_conn();
    CHECK(c2 && strcmp(value(c2, "SELECT 46", v, sizeof v), "46") == 0,
          "the appliance answers after the probes");
    smartwire_close(c2);
}

int main(void)
{
    const char *hosts = getenv("SMARTWIRE_TEST_HOSTS");
    if (!hosts || !getenv("SMARTWIRE_TEST_USER") || !getenv("SMARTWIRE_TEST_DB")) {
        fprintf(stderr, "set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD and _DB\n");
        return 2;
    }
    char *list = strdup(hosts);
    for (char *h = strtok(list, ","); h; h = strtok(NULL, ",")) { H = h; run(); }
    free(list);
    printf("issue264_e2e: %d passed, %d failed\n", pass, fail);
    return fail ? 1 : 0;
}
