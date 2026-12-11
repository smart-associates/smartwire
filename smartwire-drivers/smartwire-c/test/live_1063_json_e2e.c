/*
 * Live proof of #1063 (docs/session-settings.md 9.11) on one lab appliance.
 * Opt-in: needs SMARTWIRE_TEST_HOSTS (one host), _USER, _PASSWORD and _DB.
 *
 * One table for each of JSON, JSONB and JSONPATH (I1063_*), dropped at the
 * end. Each table holds a value whose characters all exist in LATIN9 (the
 * server keeps it in LATIN9) and a value with a character outside LATIN9
 * (the server keeps its UTF-8 bytes).
 *   auto    both values come back as the text that was stored, on the
 *           table path and on the text-row path (a cast with no FROM).
 *   utf8    the LATIN9 value fails with SQLSTATE 22021 and names the
 *           option; SELECT 1 then works on the same connection.
 *   latin9  the LATIN9 value comes back unchanged.
 * A server with no JSON type (NPS 7.2) reports "n/a" and still passes.
 * Small queries only.
 */
#include "smartwire.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int fails;
#define CHECK(cond, ...) do { int ok_ = (cond); printf(ok_ ? "ok   " : "FAIL "); printf(__VA_ARGS__); printf("\n"); if (!ok_) fails++; } while (0)

static smartwire_conn *open_json(const char *enc, char *err, size_t errlen)
{
    smartwire_opts o; memset(&o, 0, sizeof o);
    o.host = getenv("SMARTWIRE_TEST_HOSTS"); o.port = 5480; o.database = getenv("SMARTWIRE_TEST_DB");
    o.user = getenv("SMARTWIRE_TEST_USER"); o.password = getenv("SMARTWIRE_TEST_PASSWORD");
    o.json_encoding = enc;
    return smartwire_connect_opts2(&o, sizeof o, 0, err, errlen);
}

static void drop(smartwire_conn *c, const char *t)
{
    char sql[128];
    snprintf(sql, sizeof sql, "DROP TABLE %s IF EXISTS", t);
    smartwire_result_free(smartwire_query(c, sql));
}

/* The value of row k of table t, or NULL with smartwire_error(). */
static const char *value_of(smartwire_conn *c, const char *t, int k, char *out, size_t cap)
{
    char sql[160];
    snprintf(sql, sizeof sql, "SELECT V FROM %s WHERE K = %d", t, k);
    smartwire_result *r = smartwire_query(c, sql);
    const char *v = NULL;
    if (r && smartwire_nrows(r) == 1 && smartwire_value(r, 0, 0)) {
        snprintf(out, cap, "%s", smartwire_value(r, 0, 0));
        v = out;
    }
    smartwire_result_free(r);
    return v;
}

int main(void)
{
    if (!getenv("SMARTWIRE_TEST_HOSTS") || !getenv("SMARTWIRE_TEST_USER") ||
        !getenv("SMARTWIRE_TEST_PASSWORD") || !getenv("SMARTWIRE_TEST_DB")) {
        fprintf(stderr, "set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD and _DB\n");
        return 2;
    }
    char err[512], got[256];
    smartwire_conn *c = open_json(NULL, err, sizeof err);
    CHECK(c != NULL, "login, json_encoding default (%s)", c ? "" : err);
    if (!c) return 1;
    smartwire_conn *bad = open_json("latin1", err, sizeof err);
    CHECK(!bad && strstr(err, "json_encoding"), "an unknown json_encoding fails the connect: %s", err);
    if (bad) smartwire_close(bad);

    /* é € : both exist in LATIN9.   é € ż : ż does not. */
    static const struct { const char *table, *type, *l9, *u8; } T[] = {
        { "I1063_J",  "JSON",     "{\"a\":\"\xC3\xA9\xE2\x82\xAC\"}", "{\"a\":\"\xC3\xA9\xE2\x82\xAC\xC5\xBC\"}" },
        { "I1063_JB", "JSONB",    "{\"a\": \"\xC3\xA9\xE2\x82\xAC\"}", "{\"a\": \"\xC3\xA9\xE2\x82\xAC\xC5\xBC\"}" },
        { "I1063_JP", "JSONPATH", "$.\"\xC3\xA9\xE2\x82\xAC\"", "$.\"\xC3\xA9\xE2\x82\xAC\xC5\xBC\"" },
    };
    int have_json = 0;
    for (size_t i = 0; i < 3; i++) {
        drop(c, T[i].table);
        char sql[320];
        snprintf(sql, sizeof sql, "CREATE TABLE %s (K INT, V %s) DISTRIBUTE ON RANDOM", T[i].table, T[i].type);
        smartwire_result *r = smartwire_query(c, sql);
        if (!r) {
            printf("n/a  %s: this server has no %s type (%s)\n", T[i].table, T[i].type, smartwire_error(c));
            continue;
        }
        smartwire_result_free(r);
        have_json = 1;
        snprintf(sql, sizeof sql, "INSERT INTO %s VALUES (1, '%s')", T[i].table, T[i].l9);
        r = smartwire_query(c, sql);
        CHECK(r != NULL, "%s: insert of the LATIN9 value (%s)", T[i].type, r ? "" : smartwire_error(c));
        smartwire_result_free(r);
        snprintf(sql, sizeof sql, "INSERT INTO %s VALUES (2, '%s')", T[i].table, T[i].u8);
        r = smartwire_query(c, sql);
        CHECK(r != NULL, "%s: insert of the value outside LATIN9 (%s)", T[i].type, r ? "" : smartwire_error(c));
        smartwire_result_free(r);

        const char *v = value_of(c, T[i].table, 1, got, sizeof got);
        CHECK(v && strcmp(v, T[i].l9) == 0, "%s auto, table: the LATIN9 value [%s]", T[i].type,
              v ? v : smartwire_error(c));
        v = value_of(c, T[i].table, 2, got, sizeof got);
        CHECK(v && strcmp(v, T[i].u8) == 0, "%s auto, table: the value outside LATIN9 [%s]", T[i].type,
              v ? v : smartwire_error(c));
        /* text-row path: a cast with no FROM */
        for (int k = 0; k < 2; k++) {
            const char *want = k ? T[i].u8 : T[i].l9;
            snprintf(sql, sizeof sql, "SELECT '%s'::%s", want, T[i].type);
            r = smartwire_query(c, sql);
            CHECK(r && smartwire_nrows(r) == 1 && smartwire_value(r, 0, 0) &&
                  strcmp(smartwire_value(r, 0, 0), want) == 0,
                  "%s auto, text row: %s [%s]", T[i].type, k ? "outside LATIN9" : "LATIN9",
                  r && smartwire_nrows(r) == 1 ? smartwire_value(r, 0, 0) : smartwire_error(c));
            smartwire_result_free(r);
        }

        smartwire_conn *u = open_json("utf8", err, sizeof err);
        CHECK(u != NULL, "login, json_encoding utf8 (%s)", u ? "" : err);
        if (u) {
            v = value_of(u, T[i].table, 1, got, sizeof got);
            CHECK(!v && strstr(smartwire_error(u), "22021") && strstr(smartwire_error(u), "json_encoding") &&
                  strcmp(smartwire_sqlstate(u), "22021") == 0,
                  "%s utf8: the LATIN9 value fails with 22021: %s", T[i].type, smartwire_error(u));
            v = value_of(u, T[i].table, 2, got, sizeof got);
            CHECK(v && strcmp(v, T[i].u8) == 0, "%s utf8: the next query on the connection works [%s]",
                  T[i].type, v ? v : smartwire_error(u));
            smartwire_close(u);
        }
        smartwire_conn *l = open_json("latin9", err, sizeof err);
        CHECK(l != NULL, "login, json_encoding latin9 (%s)", l ? "" : err);
        if (l) {
            v = value_of(l, T[i].table, 1, got, sizeof got);
            CHECK(v && strcmp(v, T[i].l9) == 0, "%s latin9: the LATIN9 value [%s]", T[i].type,
                  v ? v : smartwire_error(l));
            smartwire_close(l);
        }
        drop(c, T[i].table);
    }
    if (!have_json) printf("n/a  this server has no JSON types: the rule does not apply\n");
    smartwire_result *r = smartwire_query(c, "SELECT 1");
    CHECK(r && strcmp(smartwire_value(r, 0, 0), "1") == 0, "the connection stays usable");
    smartwire_result_free(r);
    smartwire_close(c);
    printf(fails ? "live_1063_json_e2e: %d FAILED\n" : "live_1063_json_e2e: all passed\n", fails);
    return fails ? 1 : 0;
}
