/*
 * Live proof of #948 (part 3) on one lab appliance. Opt-in: needs
 * SMARTWIRE_TEST_HOSTS (one host), _USER, _PASSWORD and _DB.
 *
 * Table I948_ENC in the test database, dropped at the end. Small queries
 * only: NPS 7.2 restarts when a client closes a socket mid-query.
 *   row 1: '€uro Š ž œ Ÿ' in VARCHAR, CHAR and NVARCHAR (stored LATIN9 in
 *          VARCHAR and CHAR, UTF-8 in NVARCHAR).
 *   row 2: the UTF-8 bytes of 'café ż €' in VARCHAR and CHAR, sent as the
 *          LATIN9 characters of those bytes, so the server stores the bytes.
 *   latin9  row 1 unchanged.
 *   latin1  row 1 VARCHAR and CHAR '¤uro ¦ ¸ ½ ¾', NVARCHAR unchanged.
 *   utf8    row 1 fails and names the column; SELECT 1 then works on the
 *           same connection; row 2 gives 'café ż €' exactly.
 *   unknown value: the connect fails and names the option.
 */
#include "smartwire.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int fails;
#define CHECK(cond, ...) do { printf((cond) ? "ok   " : "FAIL "); printf(__VA_ARGS__); printf("\n"); if (!(cond)) fails++; } while (0)

static const char *SAMPLE   = "\xE2\x82\xACuro \xC5\xA0 \xC5\xBE \xC5\x93 \xC5\xB8";   /* €uro Š ž œ Ÿ */
static const char *SAMPLE_1 = "\xC2\xA4uro \xC2\xA6 \xC2\xB8 \xC2\xBD \xC2\xBE";      /* ¤uro ¦ ¸ ½ ¾ */
static const char *CAFE     = "caf\xC3\xA9 \xC5\xBC \xE2\x82\xAC";                       /* café ż € */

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

/* The UTF-8 text of the LATIN9 characters of the bytes s: the server
 * converts it back to exactly the bytes s when it stores a VARCHAR. */
static void latin9_text_of_bytes(const unsigned char *s, char *out, size_t cap)
{
    size_t o = 0;
    for (; *s && o + 4 < cap; s++) {
        unsigned cp;
        switch (*s) {
        case 0xA4: cp = 0x20AC; break; case 0xA6: cp = 0x0160; break;
        case 0xA8: cp = 0x0161; break; case 0xB4: cp = 0x017D; break;
        case 0xB8: cp = 0x017E; break; case 0xBC: cp = 0x0152; break;
        case 0xBD: cp = 0x0153; break; case 0xBE: cp = 0x0178; break;
        default: cp = *s;
        }
        if (cp < 0x80) out[o++] = (char)cp;
        else if (cp < 0x800) { out[o++] = (char)(0xC0 | (cp >> 6)); out[o++] = (char)(0x80 | (cp & 0x3F)); }
        else { out[o++] = (char)(0xE0 | (cp >> 12)); out[o++] = (char)(0x80 | ((cp >> 6) & 0x3F)); out[o++] = (char)(0x80 | (cp & 0x3F)); }
    }
    out[o] = 0;
}

/* s padded with blanks to n characters (CHAR(n)); chars = characters in s */
static void padded(const char *s, int chars, int n, char *out, size_t cap)
{
    snprintf(out, cap, "%s%*s", s, n - chars, "");
}

static void row1(const char *enc, const char *want_vc, int want_chars)
{
    char err[512];
    smartwire_conn *c = open_enc(enc, err, sizeof err);
    CHECK(c != NULL, "%s: connect (%s)", enc ? enc : "default", c ? "" : err);
    if (!c) return;
    smartwire_result *r = smartwire_query(c, "SELECT V, C, N FROM I948_ENC WHERE K = 1");
    char want_c[128];
    padded(want_vc, want_chars, 20, want_c, sizeof want_c);
    CHECK(r && !strcmp(smartwire_value(r, 0, 0), want_vc), "%s: VARCHAR = [%s]", enc ? enc : "default",
          r ? smartwire_value(r, 0, 0) : smartwire_error(c));
    CHECK(r && !strcmp(smartwire_value(r, 0, 1), want_c), "%s: CHAR(20) = [%s]", enc ? enc : "default",
          r ? smartwire_value(r, 0, 1) : smartwire_error(c));
    CHECK(r && !strcmp(smartwire_value(r, 0, 2), SAMPLE), "%s: NVARCHAR = [%s]", enc ? enc : "default",
          r ? smartwire_value(r, 0, 2) : smartwire_error(c));
    smartwire_result_free(r);
    /* (#948 README) a text row (no FROM) carries the session encoding */
    r = smartwire_query(c, "SELECT 'caf\xC3\xA9'::VARCHAR(10) AS T");
    CHECK(r && !strcmp(smartwire_value(r, 0, 0), "caf\xC3\xA9"), "%s: no-FROM VARCHAR = [%s]",
          enc ? enc : "default", r ? smartwire_value(r, 0, 0) : smartwire_error(c));
    smartwire_result_free(r);
    smartwire_close(c);
}

int main(void)
{
    char err[512];
    smartwire_conn *c = open_enc(NULL, err, sizeof err);
    if (!c) { printf("FAIL connect: %s\n", err); return 1; }
    run(c, "DROP TABLE I948_ENC IF EXISTS");
    if (run(c, "CREATE TABLE I948_ENC (K INT, V VARCHAR(40), C CHAR(20), N NVARCHAR(40)) DISTRIBUTE ON RANDOM"))
        return 1;
    char sql[512], cafe_l9[64];
    snprintf(sql, sizeof sql, "INSERT INTO I948_ENC VALUES (1, '%s', '%s', '%s')", SAMPLE, SAMPLE, SAMPLE);
    run(c, sql);
    latin9_text_of_bytes((const unsigned char *)CAFE, cafe_l9, sizeof cafe_l9);
    snprintf(sql, sizeof sql, "INSERT INTO I948_ENC VALUES (2, '%s', '%s', '%s')", cafe_l9, cafe_l9, CAFE);
    run(c, sql);
    /* the stored bytes of row 2 are the UTF-8 bytes of CAFE: 12 bytes */
    smartwire_result *r = smartwire_query(c, "SELECT LENGTH(V), V FROM I948_ENC WHERE K = 2");
    CHECK(r && !strcmp(smartwire_value(r, 0, 0), "12") && !strcmp(smartwire_value(r, 0, 1), cafe_l9),
          "row 2 stored as 12 single-byte characters (length %s)", r ? smartwire_value(r, 0, 0) : smartwire_error(c));
    smartwire_result_free(r);
    smartwire_close(c);

    row1(NULL, SAMPLE, 12);
    row1("latin9", SAMPLE, 12);
    row1("ISO-8859-1", SAMPLE_1, 12);

    /* utf8 */
    c = open_enc("utf8", err, sizeof err);
    CHECK(c != NULL, "utf8: connect (%s)", c ? "" : err);
    if (c) {
        r = smartwire_query(c, "SELECT V FROM I948_ENC WHERE K = 1");
        CHECK(!r && strstr(smartwire_error(c), "column 1 (V)") && !strcmp(smartwire_sqlstate(c), "22021"),
              "utf8: LATIN9 bytes fail: %s [SQLSTATE %s]", r ? "(a result)" : smartwire_error(c), smartwire_sqlstate(c));
        smartwire_result_free(r);
        r = smartwire_query(c, "SELECT 1");
        CHECK(r && !strcmp(smartwire_value(r, 0, 0), "1"), "utf8: SELECT 1 on the same connection = [%s]",
              r ? smartwire_value(r, 0, 0) : smartwire_error(c));
        smartwire_result_free(r);
        r = smartwire_query(c, "SELECT V, C, N FROM I948_ENC WHERE K = 2");
        char want_c[64];
        padded(CAFE, 8, 16, want_c, sizeof want_c);       /* 12 stored bytes + 8 blanks */
        CHECK(r && !strcmp(smartwire_value(r, 0, 0), CAFE), "utf8: VARCHAR = [%s]",
              r ? smartwire_value(r, 0, 0) : smartwire_error(c));
        CHECK(r && !strcmp(smartwire_value(r, 0, 1), want_c), "utf8: CHAR(20) = [%s]",
              r ? smartwire_value(r, 0, 1) : smartwire_error(c));
        CHECK(r && !strcmp(smartwire_value(r, 0, 2), CAFE), "utf8: NVARCHAR = [%s]",
              r ? smartwire_value(r, 0, 2) : smartwire_error(c));
        smartwire_result_free(r);
        /* the same rows through a stream */
        smartwire_stream *s = smartwire_stream_open(c, "SELECT V FROM I948_ENC ORDER BY K DESC");
        int n1 = s ? smartwire_stream_next(s) : -2;
        int n2 = s ? smartwire_stream_next(s) : -2;
        CHECK(n1 == 1 && n2 == -1 && strstr(smartwire_stream_error(s), "column 1 (V)"),
              "utf8 stream: row 2 then the error (%d, %d: %s)", n1, n2, s ? smartwire_stream_error(s) : smartwire_error(c));
        smartwire_stream_close(s);
        r = smartwire_query(c, "SELECT 1");
        CHECK(r != NULL, "utf8 stream: SELECT 1 after the error (%s)", r ? "" : smartwire_error(c));
        smartwire_result_free(r);
        smartwire_close(c);
    }

    /* unknown value */
    c = open_enc("utf16", err, sizeof err);
    CHECK(!c && strstr(err, "char_varchar_encoding") && strstr(err, "no connection was opened"),
          "unknown value refused: %s", c ? "(connected)" : err);
    if (c) smartwire_close(c);

    c = open_enc(NULL, err, sizeof err);
    if (c) { run(c, "DROP TABLE I948_ENC IF EXISTS"); smartwire_close(c); }
    else { printf("FAIL drop: %s\n", err); fails++; }
    printf("%s\n", fails ? "live_948_e2e: FAILED" : "live_948_e2e: all passed");
    return fails ? 1 : 0;
}
