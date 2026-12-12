/*
 * Live proof of #1005 on one lab appliance. Opt-in: needs
 * SMARTWIRE_TEST_HOSTS (one host), _USER, _PASSWORD and _DB.
 *
 * The strict UTF-8 check of NCHAR, NVARCHAR and text-format rows must not
 * refuse valid data. Both servers refuse to store invalid UTF-8 in an
 * NVARCHAR, so the invalid-data path is proven offline
 * (utf8_strict_1005_test). Table I1005_NV, dropped at the end. Small data.
 *   NVARCHAR(20) and NCHAR(12) '€uro Š ž œ Ÿ' and 'café ż €' read unchanged
 *   with char_varchar_encoding latin9 and utf8, by smartwire_query() and by
 *   a stream; text rows SELECT '€uro Š ž œ Ÿ' and SELECT 'café ż €' read
 *   unchanged; the connection stays usable after each step.
 *   (#1033 review) An untyped literal with FROM (OID 705) reads through
 *   char_varchar_encoding: latin9 gives the text, utf8 gives 22021.
 */
#include "smartwire.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int fails;
/* cond is evaluated once: it may hold a call with a side effect */
#define CHECK(cond, ...) do { int ok_ = (cond); printf(ok_ ? "ok   " : "FAIL "); printf(__VA_ARGS__); printf("\n"); if (!ok_) fails++; } while (0)

static const char *SAMPLE = "\xE2\x82\xACuro \xC5\xA0 \xC5\xBE \xC5\x93 \xC5\xB8";   /* €uro Š ž œ Ÿ, 12 chars */
static const char *CAFE   = "caf\xC3\xA9 \xC5\xBC \xE2\x82\xAC";                       /* café ż €, 8 chars */

static smartwire_conn *open_enc(const char *enc, char *err, size_t errlen)
{
    smartwire_opts o; memset(&o, 0, sizeof o);
    o.host = getenv("SMARTWIRE_TEST_HOSTS"); o.port = 5480; o.database = getenv("SMARTWIRE_TEST_DB");
    o.user = getenv("SMARTWIRE_TEST_USER"); o.password = getenv("SMARTWIRE_TEST_PASSWORD");
    o.char_varchar_encoding = enc;
    return smartwire_connect_opts2(&o, sizeof o, 0, err, errlen);
}

static int run(smartwire_conn *c, const char *sql)
{
    smartwire_result *r = smartwire_query(c, sql);
    if (!r) { printf("FAIL %s: %s\n", sql, smartwire_error(c)); fails++; return -1; }
    smartwire_result_free(r);
    return 0;
}

static void check_rows(const char *enc)
{
    char err[512];
    smartwire_conn *c = open_enc(enc, err, sizeof err);
    CHECK(c != NULL, "%s: connect (%s)", enc, c ? "" : err);
    if (!c) return;
    char cafe12[64];
    snprintf(cafe12, sizeof cafe12, "%s    ", CAFE);                  /* NCHAR(12): 8 + 4 blanks */
    smartwire_result *r = smartwire_query(c, "SELECT K, N, NC FROM I1005_NV ORDER BY K");
    CHECK(r && smartwire_nrows(r) == 2, "%s: query gives 2 rows (%s)", enc, r ? "" : smartwire_error(c));
    if (r && smartwire_nrows(r) == 2) {
        CHECK(strcmp(smartwire_value(r, 0, 1), SAMPLE) == 0, "%s: NVARCHAR row 1 = [%s]", enc, smartwire_value(r, 0, 1));
        CHECK(strcmp(smartwire_value(r, 0, 2), SAMPLE) == 0, "%s: NCHAR row 1 = [%s]", enc, smartwire_value(r, 0, 2));
        CHECK(strcmp(smartwire_value(r, 1, 1), CAFE) == 0, "%s: NVARCHAR row 2 = [%s]", enc, smartwire_value(r, 1, 1));
        CHECK(strcmp(smartwire_value(r, 1, 2), cafe12) == 0, "%s: NCHAR row 2 = [%s]", enc, smartwire_value(r, 1, 2));
    }
    smartwire_result_free(r);

    smartwire_stream *s = smartwire_stream_open(c, "SELECT N FROM I1005_NV ORDER BY K");
    CHECK(s != NULL, "%s: stream open (%s)", enc, s ? "" : smartwire_error(c));
    if (s) {
        const smartwire_result *row = smartwire_stream_result(s);
        int n = 0, ok = 1, rc;
        while ((rc = smartwire_stream_next(s)) == 1) {
            const char *want = n == 0 ? SAMPLE : CAFE;
            if (strcmp(smartwire_value(row, 0, 0), want) != 0) ok = 0;
            n++;
        }
        CHECK(rc == 0 && n == 2 && ok, "%s: stream gives the 2 values unchanged (rc %d, n %d)", enc, rc, n);
        CHECK(smartwire_stream_close(s) == 0, "%s: stream close", enc);
    }

    char sql[128];
    snprintf(sql, sizeof sql, "SELECT '%s' AS T", SAMPLE);
    r = smartwire_query(c, sql);
    CHECK(r && strcmp(smartwire_value(r, 0, 0), SAMPLE) == 0, "%s: text row 1 = [%s]", enc,
          r ? smartwire_value(r, 0, 0) : smartwire_error(c));
    smartwire_result_free(r);
    snprintf(sql, sizeof sql, "SELECT '%s' AS T", CAFE);
    r = smartwire_query(c, sql);
    CHECK(r && strcmp(smartwire_value(r, 0, 0), CAFE) == 0, "%s: text row 2 = [%s]", enc,
          r ? smartwire_value(r, 0, 0) : smartwire_error(c));
    smartwire_result_free(r);
    /* (#1033 review) An untyped literal with FROM has the OID 705
     * (unknown) and is sent in the database encoding (LATIN9 here), as
     * VARCHAR is. latin9 gives the text; utf8 refuses the LATIN9 byte with
     * 22021 and the connection stays usable. A literal with a character
     * outside LATIN9 comes back as NVARCHAR (OID 2530), UTF-8 under both
     * settings. */
    r = smartwire_query(c, "SELECT 'caf\xC3\xA9' AS U FROM I1005_NV WHERE K = 1");
    if (strcmp(enc, "utf8") == 0)
        CHECK(!r && strcmp(smartwire_sqlstate(c), "22021") == 0 &&
              strstr(smartwire_error(c), "byte 0xe9 at byte offset 3"),
              "%s: OID 705 'caf\u00e9' in a LATIN9 database is refused with 22021 (%s)", enc,
              r ? "no error" : smartwire_error(c));
    else
        CHECK(r && smartwire_col_oid(r, 0) == 705 && strcmp(smartwire_value(r, 0, 0), "caf\xC3\xA9") == 0,
              "%s: OID 705 'caf\u00e9' = [%s] (oid %d)", enc, r ? smartwire_value(r, 0, 0) : smartwire_error(c),
              r ? smartwire_col_oid(r, 0) : 0);
    smartwire_result_free(r);
    if (strcmp(enc, "utf8") != 0) {
        r = smartwire_query(c, "SELECT '\xE2\x82\xACuro' AS U FROM I1005_NV WHERE K = 1");
        CHECK(r && smartwire_col_oid(r, 0) == 705 && strcmp(smartwire_value(r, 0, 0), "\xE2\x82\xACuro") == 0,
              "%s: OID 705 euro sign = [%s]", enc, r ? smartwire_value(r, 0, 0) : smartwire_error(c));
        smartwire_result_free(r);
    }
    r = smartwire_query(c, "SELECT '\xC5\xBC' AS U FROM I1005_NV WHERE K = 1");
    CHECK(r && smartwire_col_oid(r, 0) == 2530 && strcmp(smartwire_value(r, 0, 0), "\xC5\xBC") == 0,
          "%s: a literal outside LATIN9 is NVARCHAR [%s] (oid %d)", enc,
          r ? smartwire_value(r, 0, 0) : smartwire_error(c), r ? smartwire_col_oid(r, 0) : 0);
    smartwire_result_free(r);
    r = smartwire_query(c, "SELECT 1");
    CHECK(r && strcmp(smartwire_value(r, 0, 0), "1") == 0, "%s: the connection stays usable", enc);
    smartwire_result_free(r);
    smartwire_close(c);
}

int main(void)
{
    if (!getenv("SMARTWIRE_TEST_HOSTS") || !getenv("SMARTWIRE_TEST_USER") ||
        !getenv("SMARTWIRE_TEST_PASSWORD") || !getenv("SMARTWIRE_TEST_DB")) {
        fprintf(stderr, "set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD and _DB\n");
        return 2;
    }
    char err[512];
    smartwire_conn *c = open_enc(NULL, err, sizeof err);
    if (!c) { printf("FAIL setup connect: %s\n", err); return 1; }
    smartwire_result *r = smartwire_query(c, "DROP TABLE I1005_NV IF EXISTS");
    smartwire_result_free(r);
    char sql[256];
    run(c, "CREATE TABLE I1005_NV (K INT, N NVARCHAR(20), NC NCHAR(12)) DISTRIBUTE ON RANDOM");
    snprintf(sql, sizeof sql, "INSERT INTO I1005_NV VALUES (1, '%s', '%s')", SAMPLE, SAMPLE);
    run(c, sql);
    snprintf(sql, sizeof sql, "INSERT INTO I1005_NV VALUES (2, '%s', '%s')", CAFE, CAFE);
    run(c, sql);

    check_rows("latin9");
    check_rows("utf8");

    run(c, "DROP TABLE I1005_NV");
    smartwire_close(c);
    printf(fails ? "live_1005_e2e: %d FAILED\n" : "live_1005_e2e: all passed\n", fails);
    return fails ? 1 : 0;
}
