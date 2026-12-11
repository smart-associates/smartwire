/*
 * Live proof of the #981 session settings on one lab appliance. Opt-in:
 * needs SMARTWIRE_TEST_HOSTS (one host), _USER, _PASSWORD and _DB. It
 * changes session settings only; it creates no object.
 *
 *   - Every active SET row of the shipped catalog gets a value that differs
 *     from the default, through smartwire_opts.session; SHOW reads each one
 *     back (NPS answers SHOW with a NOTICE "X is Y").
 *   - query_timeout from the settings is the statement default.
 *   - A site catalog row whose SET the server refuses fails the connect
 *     with the setting name, the server text and the source.
 *
 * Unity build (the test walks the catalog rows of the library).
 */
#define _GNU_SOURCE
#include "../src/smartwire.c"

static int fails;
#define CHECK(cond, ...) do { int ok_ = (cond); printf(ok_ ? "ok   " : "FAIL "); printf(__VA_ARGS__); \
    printf("\n"); if (!ok_) fails++; } while (0)

static smartwire_opts O;

static smartwire_conn *open_conn(const char *const *sess, char *err, size_t errlen)
{
    smartwire_opts o = O;
    o.session = sess;
    return smartwire_connect_opts2(&o, sizeof o, 0, err, errlen);
}

/* The text after the last " is " of the SHOW notice, without the newline. */
static void show(smartwire_conn *c, const char *what, char *out, size_t cap)
{
    char sql[128];
    snprintf(sql, sizeof sql, "SHOW %s", what);
    out[0] = 0;
    smartwire_result *r = smartwire_query(c, sql);
    if (!r) { snprintf(out, cap, "(error: %s)", smartwire_error(c)); return; }
    smartwire_result_free(r);
    int n = smartwire_notice_count(c);
    const char *t = n ? smartwire_notice(c, n - 1) : "";
    const char *at = NULL;
    for (const char *p = strstr(t, " is "); p; p = strstr(p + 1, " is ")) at = p;
    snprintf(out, cap, "%s", at ? at + 4 : t);
    size_t k = strlen(out);
    while (k && (out[k - 1] == '\n' || out[k - 1] == ' ')) out[--k] = 0;
}

int main(void)
{
    if (!getenv("SMARTWIRE_TEST_HOSTS") || !getenv("SMARTWIRE_TEST_USER") ||
        !getenv("SMARTWIRE_TEST_PASSWORD") || !getenv("SMARTWIRE_TEST_DB")) {
        fprintf(stderr, "set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD and _DB\n");
        return 2;
    }
    /* Only this test's settings: no machine or user file, no variable. */
    setenv("SMARTWIRE_SESSION_MACHINE_FILE", "", 1);
    setenv("SMARTWIRE_SESSION_USER_FILE", "", 1);
    unsetenv("SMARTWIRE_SESSION_CATALOG");
    O.host = getenv("SMARTWIRE_TEST_HOSTS"); O.port = 5480; O.database = getenv("SMARTWIRE_TEST_DB");
    O.user = getenv("SMARTWIRE_TEST_USER"); O.password = getenv("SMARTWIRE_TEST_PASSWORD");
    char err[1024];

    pthread_once(&sw_ship_once, sw_ship_load);
    if (sw_ship_bad) { printf("FAIL catalog: %s\n", sw_ship_err); return 1; }

    const char *jerr;
    sw_json *cat = swj_parse(sw_session_catalog_json, sizeof sw_session_catalog_json - 1, &jerr);
    const sw_json *rows = swj_get(cat, "settings");
    if (!rows || rows->n != sw_ship.n) { printf("FAIL catalog parse: %s\n", jerr); return 1; }

    /* 1. the defaults */
    smartwire_conn *c = open_conn(NULL, err, sizeof err);
    if (!c) { printf("FAIL connect: %s\n", err); return 1; }
    enum { MAXR = 64 };
    char def[MAXR][256], want[MAXR][256], show_of[MAXR][64];
    const char *pairs[2 * MAXR + 3];
    int np = 0, nrows = sw_ship.n < MAXR ? sw_ship.n : MAXR;
    for (int i = 0; i < nrows; i++) {
        def[i][0] = want[i][0] = show_of[i][0] = 0;
        const sw_srow *r = &sw_ship.rows[i];
        if (!r->is_active || r->client) continue;
        /* the "show" field of the catalog row; none: applied, not read back */
        const sw_json *sh = swj_get(rows->items[i], "show");
        if (!sh || sh->t != SWJ_STR) continue;
        snprintf(show_of[i], sizeof show_of[i], "%s", sh->s);
        show(c, show_of[i], def[i], sizeof def[i]);
    }
    smartwire_close(c);

    /* 2. a value that differs from the default for every active SET row */
    for (int i = 0; i < nrows; i++) {
        const sw_srow *r = &sw_ship.rows[i];
        if (!r->is_active || r->client) continue;
        const char *ty = r->type;
        if (!strcmp(ty, "timezone")) snprintf(want[i], sizeof want[i], "Europe/Warsaw");
        else if (!strcmp(ty, "string")) snprintf(want[i], sizeof want[i], "SW live %s it's", r->name);
        else if (!strcmp(ty, "enum")) snprintf(want[i], sizeof want[i], "%s", r->allowed[0]);
        else if (!strcmp(ty, "bool")) {
            size_t n = strlen(def[i]);
            int on = n >= 2 && sw_ascii_ieq(def[i] + n - 2, "on");
            snprintf(want[i], sizeof want[i], "%s", on ? "off" : "on");
        } else if (!strcmp(ty, "int")) snprintf(want[i], sizeof want[i], "%.0f", r->has_min ? r->min + 7 : 9);
        else if (!strcmp(ty, "number")) snprintf(want[i], sizeof want[i], "%.0f", r->has_min ? r->min * 2 : 1500);
        else { printf("FAIL row %s: type %s has no test value\n", r->name, ty); fails++; continue; }
        pairs[np++] = r->name;
        pairs[np++] = want[i];
    }
    pairs[np++] = "query_timeout";
    pairs[np++] = "30";
    pairs[np] = NULL;
    c = open_conn(pairs, err, sizeof err);
    CHECK(c != NULL, "connect with %d settings (%s)", np / 2, c ? "" : err);
    if (c) {
        CHECK(c->query_timeout_ms == 30000, "query_timeout 30 s is the statement default (%d ms)",
              c->query_timeout_ms);
        for (int i = 0; i < nrows; i++) {
            const sw_srow *r = &sw_ship.rows[i];
            if (!want[i][0]) continue;
            if (!show_of[i][0]) {
                printf("ok   %s = %s: applied (the catalog has no SHOW for it)\n", r->name, want[i]);
                continue;
            }
            char got[256];
            show(c, show_of[i], got, sizeof got);
            int ok;
            if (!strcmp(r->type, "bool")) ok = sw_ascii_ieq(got, want[i]);
            else if (!strcmp(r->type, "int") || !strcmp(r->type, "number")) ok = strtod(got, NULL) == strtod(want[i], NULL) && got[0];
            else {
                char q[300];
                snprintf(q, sizeof q, "'%.250s'", want[i]);
                ok = !strcmp(got, want[i]) || !strcmp(got, q) || sw_ascii_ieq(got, want[i]);
            }
            CHECK(ok, "%s = %s: default [%s], SHOW %s [%s]", r->name, want[i], def[i], show_of[i], got);
        }
        smartwire_result *r = smartwire_query(c, "SELECT 1");
        CHECK(r != NULL, "a statement runs on the session (%s)", r ? "" : smartwire_error(c));
        smartwire_result_free(r);
        smartwire_close(c);
    }

    /* 3. a SET that the server refuses fails the connect */
    char site[] = "/tmp/i981-site-XXXXXX";
    int fd = mkstemp(site);
    const char *row = "{\"settings\": [{\"rule_order\": 1, \"name\": \"i981_no_such\", \"apply\": \"set\","
                      " \"sql_template\": \"SET I981_NO_SUCH_VARIABLE TO {value}\", \"type\": \"int\","
                      " \"is_active\": true}]}";
    if (fd < 0 || write(fd, row, strlen(row)) != (ssize_t)strlen(row)) { printf("FAIL site file\n"); return 1; }
    close(fd);
    setenv("SMARTWIRE_SESSION_CATALOG", site, 1);
    const char *const bad[] = { "i981_no_such", "1", NULL };
    c = open_conn(bad, err, sizeof err);
    CHECK(c == NULL && strstr(err, "session setting 'i981_no_such' failed: ") &&
          strstr(err, "(from smartwire_opts.session)"),
          "a refused SET fails the connect: %s", err);
    if (c) smartwire_close(c);
    unsetenv("SMARTWIRE_SESSION_CATALOG");
    unlink(site);

    /* 4. the session works again after the refused SET (no lasting harm) */
    c = open_conn(NULL, err, sizeof err);
    CHECK(c != NULL, "a new connect after the refused SET (%s)", c ? "" : err);
    if (c) smartwire_close(c);

    swj_free(cat);
    printf(fails ? "live_981_session_e2e: %d FAILED\n" : "live_981_session_e2e: all passed\n", fails);
    return fails ? 1 : 0;
}
