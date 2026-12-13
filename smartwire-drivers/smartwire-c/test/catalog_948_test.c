/*
 * Regression test for #948 part 4: the catalog API and the DDL
 * reconstruction (smartwire_catalog_*).
 *
 *   - The SQL of each catalog query comes from the rows of
 *     catalog-queries.json. The C library must send the same text as the
 *     reference reader packaging/catalog_queries.py builds (the cases and
 *     the expected texts are in catalog_948_cases.h, written by
 *     tools/gen_catalog_test_cases.py).
 *   - A refusal (unknown key, unknown parameter, required parameter with no
 *     value, empty identifier, an int that is not a number) sends nothing.
 *   - A failure is never an empty result: a server error, a wrong column
 *     count and "no such object" return NULL with an error.
 *   - The version range and rule_order pick the row.
 *   - The DDL of each object kind is the DDL of the reference reader, and
 *     each refusal of the reference reader is a refusal here.
 *
 * Unity build with a socketpair fake server (test/fake_wire_981.h).
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"
#include "fake_wire_981.h"
#include "catalog_948_cases.h"

static void answer_version(const char *text)
{
    const char *n[] = {"VERSION"}; const int t[] = {1043}; const char *v[] = {text};
    frame_T(1, n, t); frame_D(1, v); frame_C("SELECT 1"); frame_Z();
}

static void answer_rows(int ncols, const char *const *names, int nrows,
                        const char *const vals[][CASE_MAX_COLS])
{
    int oids[CASE_MAX_COLS];
    for (int i = 0; i < ncols; i++) oids[i] = 1043;
    frame_T(ncols, names, oids);
    for (int r = 0; r < nrows; r++) frame_D(ncols, vals[r]);
    frame_C("SELECT"); frame_Z();
}

/* An answer with ncols columns named C1.. and no row. */
static void answer_empty(int ncols)
{
    static char store[CASE_MAX_COLS][8];
    static const char *names[CASE_MAX_COLS];
    for (int i = 0; i < CASE_MAX_COLS; i++) { snprintf(store[i], sizeof store[i], "C%d", i + 1); names[i] = store[i]; }
    answer_rows(ncols, names, 0, NULL);
}

/* An answer with the real column names of the catalog query `key`, and no row. */
static void answer_empty_key(const char *key)
{
    const sw_json *rows = swj_get(sw_cq(&C), "queries");
    for (int i = 0; i < rows->n; i++)
        if (strcmp(sw_cq_str(rows->items[i], "key"), key) == 0) {
            const sw_json *cols = swj_get(rows->items[i], "columns");
            static char store[CASE_MAX_COLS][64];
            const char *names[CASE_MAX_COLS];
            for (int k = 0; k < cols->n; k++) {
                snprintf(store[k], sizeof store[k], "%s", cols->items[k]->s);
                for (char *q = store[k]; *q; q++) *q = (char)toupper((unsigned char)*q);
                names[k] = store[k];
            }
            answer_rows(cols->n, names, 0, NULL);
            return;
        }
    assert(!"no such key");
}

/* The answer to the identifier_case query ("UPPERCASE" on the lab appliances). */
static void answer_case(const char *value)
{
    const char *n[] = {"IDENTIFIER_CASE"}; const int t[] = {1043}; const char *v[] = {value};
    frame_T(1, n, t); frame_D(1, v); frame_C("SELECT 1"); frame_Z();
}

static int ncols_of(const char *key)
{
    const sw_json *rows = swj_get(sw_cq(&C), "queries");
    for (int i = 0; i < rows->n; i++)
        if (strcmp(sw_cq_str(rows->items[i], "key"), key) == 0)
            return swj_get(rows->items[i], "columns")->n;
    return -1;
}

static void test_queries(void)
{
    for (size_t i = 0; i < sizeof q_cases / sizeof q_cases[0]; i++) {
        const struct q_case *q = &q_cases[i];
        begin_conn();
        answer_version(CASE_VERSION_TEXT);
        int nc = ncols_of(q->key);
        if (q->sql) answer_empty(nc);
        smartwire_result *r = smartwire_catalog_query(&C, q->key, q->params);
        const char *sent = sent_sql();
        if (q->sql) {
            char want[4096];
            snprintf(want, sizeof want, "SELECT version() AS version|%s|", q->sql);
            /* the fake answers with no row: a lookup of one object then
             * fails with "no such object", a list gives 0 rows */
            const sw_json *row = sw_cq_pick(&C, swj_get(sw_cq(&C), "queries"), "key", q->key, NULL, 0, "query");
            int lookup = strcmp(sw_cq_str(row, "empty_means"), "not_found") == 0;
            CHECK(strcmp(sent, want) == 0 &&
                  (lookup ? !r && strstr(smartwire_error(&C), "no such object") != NULL
                          : r && smartwire_nrows(r) == 0),
                  "query %s: the SQL of the reference reader; no row is %s", q->name,
                  lookup ? "an error" : "an empty list");
            if (strcmp(sent, want) != 0) fprintf(stderr, "  sent [%s]\n  want [%s]\n  err %s\n", sent, want, smartwire_error(&C));
        } else {
            /* a refusal sends no catalog query (the version query may go first) */
            CHECK(!r && smartwire_error(&C)[0] &&
                  (strcmp(sent, "") == 0 || strcmp(sent, "SELECT version() AS version|") == 0),
                  "query %s: refused, no catalog query sent (%s)", q->name, smartwire_error(&C));
        }
        smartwire_result_free(r);
        end_conn();
    }
}

static void test_results(void)
{
    /* rows come back; the version is read once for each connection */
    begin_conn();
    answer_version("Release 7.2.1.11-P2 [Build 7]");
    answer_case("UPPERCASE");                   /* the plain schema name "ADMIN" folds */
    const char *names[] = {"DATABASE", "SCHEMA", "TABLENAME", "OBJTYPE", "OWNER", "DESCRIPTION", "OBJID"};
    const char *const rows[2][CASE_MAX_COLS] = {
        {"TESTDB", "ADMIN", "I948_A", "TABLE", "ADMIN", NULL, "300001"},
        {"TESTDB", "ADMIN", "I948_B", "TABLE", "ADMIN", "second", "300002"} };
    answer_rows(7, names, 2, rows);
    smartwire_result *r = smartwire_catalog_tables(&C, NULL, "ADMIN", "I948%");
    CHECK(r && smartwire_nrows(r) == 2 && smartwire_ncols(r) == 7 &&
          strcmp(smartwire_value(r, 1, 2), "I948_B") == 0 && smartwire_value(r, 0, 5) == NULL,
          "tables: the rows of the answer (%s)", smartwire_error(&C));
    smartwire_result_free(r);
    CHECK(C.nps_nver == 4 && C.nps_ver[0] == 7 && C.nps_ver[1] == 2 && C.nps_ver[3] == 11,
          "version: 7.2.1.11 from the version text (%d numbers)", C.nps_nver);
    sent_sql();
    answer_empty(7);
    r = smartwire_catalog_tables(&C, NULL, "ADMIN", "NONE%");
    CHECK(r && smartwire_nrows(r) == 0, "tables: no match is a result with 0 rows, not an error");
    CHECK(strstr(sent_sql(), "version()") == NULL, "version: read once, not for each call");
    smartwire_result_free(r);

    /* each wrapper sends its own key */
    static const struct { const char *what, *from; } w[] = {
        {"databases", "FROM _v_database "}, {"schemas", "FROM \"D\".._v_schema "},
        {"views", "FROM \"D\".._v_view "}, {"procedures", "FROM \"D\".._v_procedure "},
        {"synonyms", "FROM \"D\".._v_synonym "}, {"sequences", "FROM \"D\".._v_sequence "},
        {"columns", "FROM \"D\".._v_relation_column "} };
    for (size_t i = 0; i < sizeof w / sizeof w[0]; i++) {
        answer_empty(ncols_of(w[i].what));
        r = i == 0 ? smartwire_catalog_databases(&C, "X%")
          : i == 1 ? smartwire_catalog_schemas(&C, "D", "X%")
          : i == 2 ? smartwire_catalog_views(&C, "D", "S%", "X%")
          : i == 3 ? smartwire_catalog_procedures(&C, "D", "S%", "X%")
          : i == 4 ? smartwire_catalog_synonyms(&C, "D", "S%", "X%")
          : i == 5 ? smartwire_catalog_sequences(&C, "D", "S%", "X%")
          :          smartwire_catalog_columns(&C, "D", "S", "X");
        const char *sent = sent_sql();
        /* columns is a lookup of one relation: no row is "no such object" */
        CHECK((i == 6 ? !r && strstr(smartwire_error(&C), "no such object") != NULL
                      : r && smartwire_nrows(r) == 0) &&
              strstr(sent, w[i].from) && strstr(sent, i == 6 ? "= 'X'" : "LIKE 'X%'"),
              "wrapper %s: its query, its parameters (%s)", w[i].what, sent);
        smartwire_result_free(r);
    }
    static const char *const kinds[] = {"primary", "unique", "foreign", "referencing"};
    for (int i = 0; i < 4; i++) {
        static const char *const keys[] = {"primary_key", "unique_keys", "foreign_keys", "referencing_keys"};
        answer_empty(ncols_of(keys[i]));
        r = smartwire_catalog_keys(&C, kinds[i], NULL, "S", "T");
        const char *sent = sent_sql();
        CHECK(r && smartwire_nrows(r) == 0 && strstr(sent, "'S'") && strstr(sent, "'T'"),
              "keys %s: a table with no such key gives 0 rows (%s)", kinds[i], sent);
        smartwire_result_free(r);
    }
    r = smartwire_catalog_keys(&C, "check", NULL, "S", "T");
    CHECK(!r && strcmp(sent_sql(), "") == 0 && strstr(smartwire_error(&C), "key kind"),
          "keys: an unknown kind is refused, nothing sent (%s)", smartwire_error(&C));
    r = smartwire_catalog_query(&C, NULL, NULL);
    CHECK(!r && strcmp(sent_sql(), "") == 0, "query: a NULL key is refused, nothing sent");
    CHECK(smartwire_catalog_query(NULL, "tables", NULL) == NULL &&
          smartwire_catalog_ddl(NULL, "table", NULL) == NULL, "a NULL connection gives NULL");

    /* a server error is an error that names the query, never an empty list */
    frame_E("ERROR:  Permission denied on \"_V_TABLE\".\n"); frame_Z();
    r = smartwire_catalog_tables(&C, NULL, NULL, NULL);
    CHECK(!r && strstr(smartwire_error(&C), "catalog query \"tables\" failed") &&
          strstr(smartwire_error(&C), "Permission denied"),
          "server error: NULL with the query and the server text (%s)", smartwire_error(&C));
    /* an answer with another column count is not the rows of this query */
    sent_sql();
    answer_empty(3);
    r = smartwire_catalog_tables(&C, NULL, NULL, NULL);
    CHECK(!r && strstr(smartwire_error(&C), "3 columns"), "column count: a wrong answer is an "
          "error (%s)", smartwire_error(&C));
    end_conn();

    /* the version answer has no version: an error, and the next call asks again */
    begin_conn();
    answer_version("no numbers here");
    r = smartwire_catalog_tables(&C, NULL, NULL, NULL);
    CHECK(!r && strstr(smartwire_error(&C), "no NPS version") &&
          strcmp(sent_sql(), "SELECT version() AS version|") == 0,
          "version: no number in the text is an error, no catalog query sent (%s)", smartwire_error(&C));
    end_conn();
    begin_conn();
    frame_E("ERROR:  no version for you\n"); frame_Z();
    r = smartwire_catalog_tables(&C, NULL, NULL, NULL);
    CHECK(!r && C.nps_nver == 0 && strcmp(sent_sql(), "SELECT version() AS version|") == 0,
          "version: a failed version query is an error, no catalog query sent (%s)", smartwire_error(&C));
    end_conn();
    /* a server older than every row: no row, nothing sent */
    begin_conn();
    answer_version("Release 7.1.0.4 [Build 1]");
    r = smartwire_catalog_tables(&C, NULL, NULL, NULL);
    CHECK(!r && strstr(smartwire_error(&C), "no active row") &&
          strcmp(sent_sql(), "SELECT version() AS version|") == 0,
          "version: a server below min_nps has no row, no catalog query sent (%s)", smartwire_error(&C));
    end_conn();
}

/* The pick rule on rows of the test's own: version range, rule_order,
 * is_active. This is the proof that a new row changes the behaviour with
 * no code change. */
static void test_pick(void)
{
    static const char doc[] =
        "{\"queries\": ["
        "{\"key\":\"k\",\"rule_order\":30,\"is_active\":true,\"min_nps\":\"7.2\",\"max_nps\":null,\"sql\":\"all\"},"
        "{\"key\":\"k\",\"rule_order\":20,\"is_active\":true,\"min_nps\":\"11.2\",\"max_nps\":null,\"sql\":\"new\"},"
        "{\"key\":\"k\",\"rule_order\":10,\"is_active\":false,\"min_nps\":\"7.2\",\"max_nps\":null,\"sql\":\"off\"},"
        "{\"key\":\"k\",\"rule_order\":25,\"is_active\":true,\"min_nps\":\"7.2\",\"max_nps\":\"7.2\",\"sql\":\"old\"},"
        "{\"key\":\"other\",\"rule_order\":1,\"is_active\":true,\"min_nps\":\"7.2\",\"max_nps\":null,\"sql\":\"other\"}"
        "]}";
    const char *err = NULL;
    sw_json *j = swj_parse(doc, sizeof doc - 1, &err);
    assert(j);
    const sw_json *rows = swj_get(j, "queries");
    static const struct { const char *ver, *want; } t[] = {
        {"Release 11.2.1.10 [Build 300]", "new"}, {"Release 7.2.1.11-P2 [Build 7]", "old"},
        {"11.2", "new"}, {"11.1.9", "all"}, {"7.2", "old"}, {"7.3", "all"}, {"8", "all"},
        {"12.0.1", "new"}, {"7.1.9", NULL}, {"7", NULL} };
    memset(&C, 0, sizeof C);
    for (size_t i = 0; i < sizeof t / sizeof t[0]; i++) {
        int v[SW_VER_MAX], n = sw_ver_parse(t[i].ver, v);
        const sw_json *row = sw_cq_pick(&C, rows, "key", "k", v, n, "query");
        const char *got = row ? sw_cq_str(row, "sql") : NULL;
        CHECK((!got && !t[i].want) || (got && t[i].want && strcmp(got, t[i].want) == 0),
              "pick: version %s takes the row '%s' (got '%s')", t[i].ver,
              t[i].want ? t[i].want : "(none)", got ? got : "(none)");
    }
    int v[SW_VER_MAX], n = sw_ver_parse("11.2", v);
    CHECK(!sw_cq_pick(&C, rows, "key", "nope", v, n, "query") && strstr(C.err, "unknown query"),
          "pick: an unknown key is an error (%s)", C.err);
    swj_free(j);
}

/* The SQL builder on rows of the test's own: the texts that no row of the
 * file holds today, but that a new row may hold. */
static void test_build(void)
{
    static const char doc[] =
        "[{\"key\":\"a\",\"view\":\"_v_x\",\"sql\":\"SELECT ':v', \\\"c:v\\\", '0'::NUMERIC, 'it''s :v', :v, :n FROM {FROM}, {FROM:_v_other} WHERE {IDENT:i} = :v\","
        "\"params\":[{\"name\":\"database\",\"kind\":\"identifier\",\"required\":false,\"default\":null},"
        "{\"name\":\"v\",\"kind\":\"value\",\"required\":false,\"default\":null},"
        "{\"name\":\"n\",\"kind\":\"int\",\"required\":false,\"default\":7},"
        "{\"name\":\"i\",\"kind\":\"identifier\",\"required\":true,\"default\":null}]},"
        "{\"key\":\"q\",\"view\":\"_v_x\",\"sql\":\"SELECT ? FROM {FROM}\",\"params\":[]},"
        "{\"key\":\"u\",\"view\":\"_v_x\",\"sql\":\"SELECT :nope FROM {FROM}\",\"params\":[]},"
        "{\"key\":\"k\",\"view\":\"_v_x\",\"sql\":\"SELECT {IDENT:v} FROM {FROM}\","
        "\"params\":[{\"name\":\"v\",\"kind\":\"value\",\"required\":true,\"default\":null}]}]";
    const char *err = NULL;
    sw_json *j = swj_parse(doc, sizeof doc - 1, &err);
    assert(j && j->n == 4);
    memset(&C, 0, sizeof C);
    const char *vals[SW_CQ_MAX_VALS];
    char nb[SW_CQ_MAX_VALS][24];
    int nv = 0;
    nz_buf sql = {0};
    const char *p[] = { "database", "D", "v", "x", "i", "Col", NULL };
    int rc = sw_cq_build(&C, j->items[0], p, &sql, vals, &nv, nb, SW_CQ_MAX_VALS);
    const char *want = "SELECT ':v', \"c:v\", '0'::NUMERIC, 'it''s :v', ?, 7 FROM \"D\".._v_x, "
                       "\"D\".._v_other WHERE \"Col\" = ?";
    CHECK(rc == 0 && sql.p && strcmp(sql.p, want) == 0 && nv == 2 && strcmp(vals[0], "x") == 0 &&
          strcmp(vals[1], "x") == 0,
          "build: a :name in a literal, in a quoted name and after a cast stays; an int goes "
          "in as digits; a value goes to '?' (%s) [%s]", C.err, sql.p ? sql.p : "");
    free(sql.p); sql = (nz_buf){0};
    const char *p2[] = { "i", "Col", NULL };
    rc = sw_cq_build(&C, j->items[0], p2, &sql, vals, &nv, nb, SW_CQ_MAX_VALS);
    CHECK(rc == 0 && nv == 2 && vals[0] == NULL && strstr(sql.p, "FROM _v_x, _v_other WHERE"),
          "build: an optional value with no default binds NULL; no database, no prefix [%s]", sql.p ? sql.p : "");
    free(sql.p); sql = (nz_buf){0};
    const char *p3[] = { "v", "x", NULL };
    rc = sw_cq_build(&C, j->items[0], p3, &sql, vals, &nv, nb, SW_CQ_MAX_VALS);
    CHECK(rc == -1 && strstr(C.err, "needs the parameter \"i\""), "build: a required identifier "
          "with no value is refused (%s)", C.err);
    free(sql.p); sql = (nz_buf){0};
    rc = sw_cq_build(&C, j->items[1], NULL, &sql, vals, &nv, nb, SW_CQ_MAX_VALS);
    CHECK(rc == -1 && strstr(C.err, "holds a '?'"), "build: a row with a '?' in its sql is refused (%s)", C.err);
    free(sql.p); sql = (nz_buf){0};
    rc = sw_cq_build(&C, j->items[2], NULL, &sql, vals, &nv, nb, SW_CQ_MAX_VALS);
    CHECK(rc == -1 && strstr(C.err, "not in its params"), "build: a :name that is not in the params "
          "is refused (%s)", C.err);
    free(sql.p); sql = (nz_buf){0};
    rc = sw_cq_build(&C, j->items[3], p3, &sql, vals, &nv, nb, SW_CQ_MAX_VALS);
    CHECK(rc == -1 && strstr(C.err, "needs an identifier parameter"), "build: {IDENT:x} of a value "
          "parameter is refused (%s)", C.err);
    free(sql.p);
    swj_free(j);
}

/* Does a DDL call read the identifier_case of the server? Only when the rule
 * of the object kind exists, every parameter is one that the rule knows, and
 * a name parameter has a plain value (a quoted name needs no case). */
static int ddl_reads_case(const char *object, const char *const *params)
{
    const sw_json *doc = sw_cq(&C);
    const sw_json *obj = sw_cq_pick(&C, swj_get(swj_get(doc, "ddl"), "objects"), "object", object,
                                    NULL, 0, "DDL object");
    int plain = 0;
    if (!obj) return 0;
    for (int i = 0; params[i]; i += 2) {
        if (!sw_cq_def(obj, params[i], strlen(params[i]))) return 0;
        if (params[i + 1] && params[i + 1][0] != '"' &&
            sw_str_in(swj_get(swj_get(doc, "identifier_folds"), "name_params"), params[i])) plain = 1;
    }
    return plain;
}

static void test_ddl(void)
{
    for (size_t i = 0; i < sizeof ddl_cases / sizeof ddl_cases[0]; i++) {
        const struct ddl_case *d = &ddl_cases[i];
        begin_conn();
        answer_version(CASE_VERSION_TEXT);
        char want[1 << 15] = "SELECT version() AS version|";
        sw_cq(&C);
        if (ddl_reads_case(d->object, d->params)) {
            /* a plain name folds: the identifier_case of the server comes first */
            answer_case("UPPERCASE");
            strcat(want, "SELECT identifier_case|");
        }
        for (int s = 0; s < d->nsrc; s++) {
            answer_rows(d->src[s].ncols, d->src[s].names, d->src[s].nrows, d->src[s].vals);
            strcat(want, d->src[s].sql); strcat(want, "|");
        }
        smartwire_result *r = smartwire_catalog_ddl(&C, d->object, d->params);
        const char *sent = sent_sql();
        int same = strcmp(sent, want) == 0;
        if (d->nstmts) {
            int ok = r && smartwire_nrows(r) == d->nstmts && smartwire_ncols(r) == 1 &&
                     strcmp(smartwire_col_name(r, 0), "DDL") == 0;
            for (int k = 0; ok && k < d->nstmts; k++)
                ok = strcmp(smartwire_value(r, k, 0), d->stmts[k]) == 0 &&
                     smartwire_value_len(r, k, 0) == (long long)strlen(d->stmts[k]);
            CHECK(ok && same, "ddl %s: the statements and the queries of the reference reader", d->name);
            if (!ok || !same) {
                fprintf(stderr, "  err %s\n  sent [%s]\n  want [%s]\n", smartwire_error(&C), sent, want);
                for (int k = 0; r && k < smartwire_nrows(r); k++)
                    fprintf(stderr, "  got  %d [%s]\n  want %d [%s]\n", k, smartwire_value(r, k, 0),
                            k, k < d->nstmts ? d->stmts[k] : "");
            }
        } else {
            CHECK(!r && smartwire_error(&C)[0] && same,
                  "ddl %s: refused with an error, never part of the DDL (%s)", d->name, smartwire_error(&C));
            if (!same) fprintf(stderr, "  sent [%s]\n  want [%s]\n", sent, want);
        }
        smartwire_result_free(r);
        end_conn();
    }
    /* the texts of the refusals say why */
    begin_conn();
    answer_version(CASE_VERSION_TEXT);
    answer_case("UPPERCASE");
    const char *n7[] = {"DATABASE", "SCHEMA", "TABLENAME", "OBJTYPE", "OWNER", "DESCRIPTION", "OBJID"};
    const char *const ext[1][CASE_MAX_COLS] = {{"TESTDB", "ADMIN", "X", "EXTERNAL TABLE", "ADMIN", NULL, "300001"}};
    answer_rows(7, n7, 1, ext);
    const char *n12[] = {"DATABASE", "SCHEMA", "RELATION", "RELATION_TYPE", "ATTNUM", "ATTNAME",
                         "FORMAT_TYPE", "ATTNOTNULL", "COLDEFAULT", "DESCRIPTION", "ATTTYPID", "ATTCOLLENG"};
    const char *const c1[1][CASE_MAX_COLS] = {{"TESTDB", "ADMIN", "X", "TABLE", "1", "ID", "INTEGER", "f", NULL, NULL, "23", "4"}};
    answer_rows(12, n12, 1, c1);
    answer_empty(ncols_of("primary_key")); answer_empty(ncols_of("unique_keys"));
    answer_empty(ncols_of("foreign_keys"));
    answer_empty(ncols_of("distribution_columns")); answer_empty(ncols_of("organize_columns"));
    const char *p[] = {"schema", "ADMIN", "relation", "X", NULL};
    smartwire_result *r = smartwire_catalog_ddl(&C, "table", p);
    CHECK(!r && strstr(smartwire_error(&C), "EXTERNAL TABLE") && strstr(smartwire_error(&C), "only a permanent table"),
          "ddl guard: the error gives the value and the reason of the rule (%s)", smartwire_error(&C));
    const char *bad[] = {"schema", "ADMIN", "relation", "X", "table", "Y", NULL};
    sent_sql();
    r = smartwire_catalog_ddl(&C, "table", bad);
    CHECK(!r && strcmp(sent_sql(), "") == 0 && strstr(smartwire_error(&C), "no parameter \"table\""),
          "ddl: an unknown parameter is refused, nothing sent (%s)", smartwire_error(&C));
    end_conn();
}

/* The answers of a generated case, with one value replaced. */
static const struct ddl_case *case_named(const char *name)
{
    for (size_t i = 0; i < sizeof ddl_cases / sizeof ddl_cases[0]; i++)
        if (strcmp(ddl_cases[i].name, name) == 0) return &ddl_cases[i];
    assert(!"no such case");
    return NULL;
}

static smartwire_result *ddl_with(const char *case_name, int src, int col, const char *value)
{
    const struct ddl_case *d = case_named(case_name);
    begin_conn();
    answer_version(CASE_VERSION_TEXT);
    answer_case("UPPERCASE");
    for (int s = 0; s < d->nsrc; s++) {
        const char *vals[CASE_MAX_ROWS][CASE_MAX_COLS];
        memcpy(vals, d->src[s].vals, sizeof vals);
        if (s == src) vals[0][col] = value;
        answer_rows(d->src[s].ncols, d->src[s].names, d->src[s].nrows, (const char *const (*)[CASE_MAX_COLS])vals);
    }
    return smartwire_catalog_ddl(&C, d->object, d->params);
}

/* Text from the catalog is the text of the object owner. It must not end
 * its statement and start another one. */
static void test_ddl_untrusted(void)
{
    static const char *const TBL = "table: no key, RANDOM distribution, no comment";
    static const char *const VIEW = "view: with a comment";
    static const char *const PROC = "procedure";
    static const struct { const char *what, *kase; int src, col; const char *value, *in_ddl, *why; } t[] = {
        /* column default: column 8 of the source 'columns' */
        {"default: a literal with ' \\ and ;", TBL, 1, 8, "'a''b\\;c'", "DEFAULT 'a''b\\;c'", NULL},
        {"default: a ';' in a quoted name and in a comment", TBL, 1, 8, "\"x;y\"() /* ; */ + 1", "DEFAULT \"x;y\"() /* ; */ + 1", NULL},
        {"default: a second statement", TBL, 1, 8, "0); DROP TABLE VICTIM; --", NULL, "';'"},
        {"default: a ';' at the end", TBL, 1, 8, "0;", NULL, "';'"},
        {"default: a literal with no end", TBL, 1, 8, "'abc", NULL, "no end"},
        {"default: a quoted name with no end", TBL, 1, 8, "\"abc", NULL, "no end"},
        {"default: a block comment with no end", TBL, 1, 8, "1 /* x", NULL, "no end"},
        {"default: a line comment with no end", TBL, 1, 8, "1 -- x", NULL, "\"--\" comment"},
        {"type text: a second statement", TBL, 1, 6, "INTEGER); DROP TABLE VICTIM; --", NULL, "';'"},
        /* view definition: column 5 of the source 'view' */
        {"view: a literal with ' \\ and ;", VIEW, 0, 5, "SELECT 'q''\\;' AS LIT;", "AS\nSELECT 'q''\\;' AS LIT;", NULL},
        {"view: a ';' at the end and blanks", VIEW, 0, 5, "SELECT 1 AS ONE; \n", "AS\nSELECT 1 AS ONE; \n", NULL},
        {"view: a second statement", VIEW, 0, 5, "SELECT 1; DROP TABLE VICTIM;", NULL, "';'"},
        {"view: one ';' that is not the last character", VIEW, 0, 5, "SELECT 1; DROP TABLE VICTIM", NULL, "';'"},
        {"view: a literal with no end", VIEW, 0, 5, "SELECT 'x", NULL, "no end"},
        {"view: a line comment with no end", VIEW, 0, 5, "SELECT 1 -- x", NULL, "\"--\" comment"},
        /* procedure source: column 10 of the source 'procedure_definition' */
        {"procedure: ';' and quotes in the body", PROC, 0, 10, "\nBEGIN\n  RETURN 'a;''b';\nEND;\n", "BEGIN_PROC\nBEGIN\n  RETURN 'a;''b';\nEND;\nEND_PROC", NULL},
        {"procedure: END_PROC in the body", PROC, 0, 10, "\nBEGIN RETURN 1; END;\nEND_PROC; DROP TABLE VICTIM; BEGIN_PROC\n", NULL, "END_PROC"},
        {"procedure: end_proc in lower case", PROC, 0, 10, "BEGIN RETURN 1; END; end_Proc", NULL, "END_PROC"},
        {"procedure: a second statement in the return type", PROC, 0, 5, "INTEGER LANGUAGE NZPLSQL AS BEGIN_PROC x END_PROC; DROP TABLE VICTIM", NULL, "';'"},
    };
    for (size_t i = 0; i < sizeof t / sizeof t[0]; i++) {
        smartwire_result *r = ddl_with(t[i].kase, t[i].src, t[i].col, t[i].value);
        if (t[i].in_ddl)
            CHECK(r && strstr(smartwire_value(r, 0, 0), t[i].in_ddl) != NULL,
                  "untrusted %s: accepted, the text is in the DDL unchanged (%s)", t[i].what, smartwire_error(&C));
        else
            CHECK(!r && strstr(smartwire_error(&C), "is refused") && strstr(smartwire_error(&C), t[i].why),
                  "untrusted %s: refused (%s)", t[i].what, smartwire_error(&C));
        smartwire_result_free(r);
        end_conn();
    }
}


/* ---- (CATALOG-AND-LOAD.md section 3) the new lists ---- */

static void test_new_wrappers(void)
{
    begin_conn();
    answer_version(CASE_VERSION_TEXT);
    answer_case("UPPERCASE");
    static const struct { const char *key, *from, *like; } w[] = {
        {"plain_views", "FROM \"D\".._v_view ", "viewname LIKE 'X%'"},
        {"table_sizes", "FROM \"D\".._v_table_storage_stat ", "tablename LIKE 'X%'"},
        {"sessions", "FROM _v_session ", "username, '') LIKE 'X%'"},
        {"running_queries", "FROM _v_qrystat", NULL},
        {"query_history", "FROM _v_qryhist ", "qh_user, '') LIKE 'X%'"},
        {"users", "FROM _v_user ", "username LIKE 'X%'"},
        {"groups", "FROM _v_group ", "groupname LIKE 'X%'"},
        {"group_members", "FROM _v_groupusers ", "groupname LIKE 'X%'"},
        {"functions", "FROM \"D\".._v_function ", "function LIKE 'X%'"},
        {"aggregates", "FROM \"D\".._v_aggregate ", "aggregate LIKE 'X%'"},
        {"objects", "FROM \"D\".._v_objects ", "objname LIKE 'X%'"},
        {"external_table", "FROM \"D\".._v_external e", "e.tablename = 'X'"},
    };
    for (size_t i = 0; i < sizeof w / sizeof w[0]; i++) {
        answer_empty(ncols_of(w[i].key));
        smartwire_result *r =
            i == 0 ? smartwire_catalog_plain_views(&C, "D", "S%", "X%")
          : i == 1 ? smartwire_catalog_table_sizes(&C, "D", "S%", "X%")
          : i == 2 ? smartwire_catalog_sessions(&C, "X%", "Y%")
          : i == 3 ? smartwire_catalog_running_queries(&C)
          : i == 4 ? smartwire_catalog_query_history(&C, "X%", "Y%")
          : i == 5 ? smartwire_catalog_users(&C, "X%")
          : i == 6 ? smartwire_catalog_groups(&C, "X%")
          : i == 7 ? smartwire_catalog_group_members(&C, "X%", "Y%")
          : i == 8 ? smartwire_catalog_functions(&C, "D", "S%", "X%")
          : i == 9 ? smartwire_catalog_aggregates(&C, "D", "S%", "X%")
          : i == 10 ? smartwire_catalog_objects(&C, "D", "S%", "X%", "T%")
          :           smartwire_catalog_external_table(&C, "D", "S", "X");
        const char *sent = sent_sql();
        int lookup = i == 11;               /* one object: no row is "no such object" */
        CHECK((lookup ? !r && strstr(smartwire_error(&C), "no such object") != NULL
                      : r && smartwire_nrows(r) == 0) &&
              strstr(sent, w[i].from) && (!w[i].like || strstr(sent, w[i].like)),
              "wrapper %s: its query, its parameters (%s)", w[i].key, sent);
        smartwire_result_free(r);
    }
    /* the pattern of objects is a pattern of the type, it does not fold */
    answer_empty(ncols_of("objects"));
    smartwire_result *r = smartwire_catalog_objects(&C, NULL, NULL, NULL, "external table");
    CHECK(r && strstr(sent_sql(), "objtype LIKE 'external table'"),
          "objects: the objtype_pattern is not a name and stays as it is");
    smartwire_result_free(r);
    end_conn();
}

/* ---- (CATALOG-AND-LOAD.md section 5.1) names ---- */

/* A conn with the version read; the server answers the identifier_case. */
static void names_conn(const char *icase)
{
    begin_conn();
    answer_version(CASE_VERSION_TEXT);
    if (icase) answer_case(icase);
}

static void test_names(void)
{
    /* a plain lower-case name finds the upper-case object */
    names_conn("UPPERCASE");
    answer_empty(ncols_of("tables"));
    smartwire_result *r = smartwire_catalog_tables(&C, "mydb", "admin", "i948\\_%");
    const char *sent = sent_sql();
    CHECK(r && strstr(sent, "SELECT identifier_case|") && strstr(sent, "\"MYDB\"..") &&
          strstr(sent, "schema LIKE 'ADMIN'") && strstr(sent, "tablename LIKE 'I948\\_%'"),
          "fold: a plain name and a plain pattern fold to upper case (%s)", sent);
    smartwire_result_free(r);
    /* the identifier_case is read once for each connection */
    answer_empty(ncols_of("tables"));
    r = smartwire_catalog_tables(&C, NULL, "admin", NULL);
    sent = sent_sql();
    CHECK(r && !strstr(sent, "identifier_case") && strstr(sent, "schema LIKE 'ADMIN'"),
          "fold: the identifier_case is read once for each connection (%s)", sent);
    smartwire_result_free(r);
    /* the generic call does not fold */
    answer_empty(ncols_of("tables"));
    const char *gp[] = { "schema_pattern", "admin", NULL };
    r = smartwire_catalog_query(&C, "tables", gp);
    sent = sent_sql();
    CHECK(r && strstr(sent, "schema LIKE 'admin'"), "fold: smartwire_catalog_query() keeps the name (%s)", sent);
    smartwire_result_free(r);
    end_conn();

    /* a quoted name keeps its case, "" is one quote, and no identifier_case is read */
    names_conn(NULL);
    answer_empty(ncols_of("tables"));
    r = smartwire_catalog_tables(&C, "\"myDb\"", "\"admin\"", "\"a\"\"b%\"");
    sent = sent_sql();
    CHECK(r && !strstr(sent, "identifier_case") && strstr(sent, "\"myDb\"..") &&
          strstr(sent, "schema LIKE 'admin'") && strstr(sent, "tablename LIKE 'a\"b%'"),
          "fold: a quoted name keeps its case; \"\" is one quote; no identifier_case query (%s)", sent);
    smartwire_result_free(r);
    end_conn();

    /* a quoted name that is not complete: an error, nothing sent */
    static const char *const bad[] = { "\"abc", "\"a\"b\"", "\"", "\"a\"\"", "\"\"\"" };
    for (size_t i = 0; i < sizeof bad / sizeof bad[0]; i++) {
        begin_conn();
        r = smartwire_catalog_tables(&C, NULL, bad[i], NULL);
        CHECK(!r && strstr(smartwire_error(&C), "not complete") && strcmp(sent_sql(), "") == 0,
              "fold: the quoted name %s is refused, nothing sent (%s)", bad[i], smartwire_error(&C));
        end_conn();
    }

    /* a LOWERCASE server folds to lower case */
    names_conn("LOWERCASE");
    answer_empty(ncols_of("tables"));
    r = smartwire_catalog_tables(&C, NULL, "ADMIN", "I948%");
    sent = sent_sql();
    CHECK(r && strstr(sent, "schema LIKE 'admin'") && strstr(sent, "tablename LIKE 'i948%'"),
          "fold: a LOWERCASE server folds to lower case (%s)", sent);
    smartwire_result_free(r);
    end_conn();

    /* an identifier_case that no row knows is an error; no catalog query follows; the next call asks again */
    names_conn("MIXEDCASE");
    r = smartwire_catalog_tables(&C, NULL, "admin", NULL);
    CHECK(!r && strstr(smartwire_error(&C), "no active identifier_folds row") &&
          strcmp(sent_sql(), "SELECT version() AS version|SELECT identifier_case|") == 0,
          "fold: an unknown identifier_case is an error, no catalog query sent (%s)", smartwire_error(&C));
    answer_case("UPPERCASE");
    answer_empty(ncols_of("tables"));
    r = smartwire_catalog_tables(&C, NULL, "admin", NULL);
    CHECK(r && strstr(sent_sql(), "SELECT identifier_case|") != NULL,
          "fold: a failed read of the identifier_case is not kept (%s)", smartwire_error(&C));
    smartwire_result_free(r);
    end_conn();

    /* the answer has no value: an error */
    names_conn(NULL);
    answer_case(NULL);
    r = smartwire_catalog_tables(&C, NULL, "admin", NULL);
    CHECK(!r && strstr(smartwire_error(&C), "identifier_case"), "fold: a NULL identifier_case is an error (%s)",
          smartwire_error(&C));
    end_conn();
    /* the read fails on the server */
    names_conn(NULL);
    frame_E("ERROR:  no identifier_case for you\n"); frame_Z();
    r = smartwire_catalog_tables(&C, NULL, "admin", NULL);
    CHECK(!r && strstr(smartwire_error(&C), "identifier_case") && strstr(smartwire_error(&C), "no identifier_case for you"),
          "fold: a failed identifier_case query is an error (%s)", smartwire_error(&C));
    end_conn();

    /* the names of a DDL call fold; the kind may be in any case; the ARGUMENTS text stays */
    const struct ddl_case *d = case_named("procedure");
    begin_conn();
    answer_version(CASE_VERSION_TEXT);
    answer_case("UPPERCASE");
    for (int s = 0; s < d->nsrc; s++)
        answer_rows(d->src[s].ncols, d->src[s].names, d->src[s].nrows, d->src[s].vals);
    const char *pp[] = { "schema", "admin", "procedure", "i948_p", "arguments", "(integer)", NULL };
    r = smartwire_catalog_ddl(&C, "PROCEDURE", pp);
    sent = sent_sql();
    CHECK(r && smartwire_nrows(r) == d->nstmts && strcmp(smartwire_value(r, 0, 0), d->stmts[0]) == 0 &&
          strstr(sent, "'ADMIN'") && strstr(sent, "'I948_P'") && strstr(sent, "'(integer)'"),
          "fold: ddl folds the names, not the arguments; the kind has any case (%s) [%s]", smartwire_error(&C), sent);
    smartwire_result_free(r);
    end_conn();

    /* the keys and the columns fold too */
    names_conn("UPPERCASE");
    answer_empty(ncols_of("primary_key"));
    r = smartwire_catalog_keys(&C, "primary", NULL, "admin", "t1");
    sent = sent_sql();
    CHECK(r && strstr(sent, "'ADMIN'") && strstr(sent, "'T1'"), "fold: keys fold the names (%s)", sent);
    smartwire_result_free(r);
    end_conn();
}

/* ---- (CATALOG-AND-LOAD.md section 5) the DDL export ---- */

static void test_export(void)
{
    for (size_t i = 0; i < sizeof exp_cases / sizeof exp_cases[0]; i++) {
        const struct exp_case *e = &exp_cases[i];
        begin_conn();
        answer_version(CASE_VERSION_TEXT);
        char want[1 << 16] = "SELECT version() AS version|";
        if (e->icase) { answer_case(e->icase); strcat(want, "SELECT identifier_case|"); }
        for (int s = 0; s < e->nsrc; s++) {
            answer_rows(e->src[s].ncols, e->src[s].names, e->src[s].nrows, e->src[s].vals);
            strcat(want, e->src[s].sql); strcat(want, "|");
        }
        smartwire_result *r = smartwire_catalog_export_ddl(&C, e->database, e->schema,
                                                           e->has_objects ? e->objects : NULL);
        const char *sent = sent_sql();
        int same = strcmp(sent, want) == 0;
        int ok;
        if (e->nstmts >= 0) {
            ok = r && smartwire_ncols(r) == 1 && strcmp(smartwire_col_name(r, 0), "DDL") == 0 &&
                 smartwire_nrows(r) == e->nstmts;
            for (int k = 0; ok && k < e->nstmts; k++)
                ok = strcmp(smartwire_value(r, k, 0), e->stmts[k]) == 0;
            if (!ok || !same) {
                fprintf(stderr, "  err %s\n", smartwire_error(&C));
                for (int k = 0; r && k < smartwire_nrows(r); k++) fprintf(stderr, "  got  %d [%s]\n", k, smartwire_value(r, k, 0));
            }
        } else {
            ok = !r && strstr(smartwire_error(&C), e->err_has) != NULL;
            if (!ok) fprintf(stderr, "  err %s\n", smartwire_error(&C));
        }
        CHECK(ok && same, "export %s: the statements and the queries of the reference reader", e->name);
        if (!same) fprintf(stderr, "  sent [%s]\n  want [%s]\n", sent, want);
        smartwire_result_free(r);
        end_conn();
    }
}

/* A row of ddl.export.order of the loaded catalog, to change it for one test. */
static sw_json *export_row(const char *kind)
{
    const sw_json *order = swj_get(swj_get(swj_get(sw_cq(&C), "ddl"), "export"), "order");
    for (int i = 0; i < order->n; i++)
        if (strcmp(sw_cq_str(order->items[i], "object"), kind) == 0) return order->items[i];
    assert(!"no such export row");
    return NULL;
}

/* The order of an export is data: a change of the rows changes the export, with no code change. */
static void test_export_order_is_data(void)
{
    begin_conn();
    sw_json *syn = export_row("synonym"), *proc = export_row("procedure"), *view = export_row("view");
    double syn_order = swj_get(syn, "rule_order")->num;
    int proc_active = swj_get(proc, "is_active")->b;
    char *view_min = swj_get(view, "min_nps")->s;
    ((sw_json *)swj_get(syn, "rule_order"))->num = 5;                    /* the synonyms first */
    ((sw_json *)swj_get(proc, "is_active"))->b = 0;         /* no procedures */
    ((sw_json *)swj_get(view, "min_nps"))->s = "99";        /* no views on this server */
    answer_version(CASE_VERSION_TEXT);
    const char *sn[] = {"DATABASE", "SCHEMA", "OWNER", "SCHEMAID"};
    const char *const srow[1][CASE_MAX_COLS] = {{"TESTDB", "ADMIN", "ADMIN", "300000"}};
    answer_rows(4, sn, 1, srow);
    static const char *const lists[] = {"synonyms", "sequences", "tables", "tables"};
    for (int i = 0; i < 4; i++) answer_empty_key(lists[i]);
    smartwire_result *r = smartwire_catalog_export_ddl(&C, NULL, "\"ADMIN\"", NULL);
    const char *sent = sent_sql();
    const char *syn_at = strstr(sent, "_v_synonym"), *seq_at = strstr(sent, "_v_sequence"),
               *tab_at = strstr(sent, "_v_table"), *proc_at = strstr(sent, "_v_procedure"),
               *view_at = strstr(sent, "_v_view");
    CHECK(r && smartwire_nrows(r) == 0 && syn_at && seq_at && tab_at && syn_at < seq_at && seq_at < tab_at &&
          !proc_at && !view_at,
          "export order: the rule_order, is_active and min_nps of the rows decide (%s) [%s]", smartwire_error(&C), sent);
    smartwire_result_free(r);
    /* a kind whose row is off is an error, not a silent skip */
    const char *k1[] = { "procedure", NULL };
    r = smartwire_catalog_export_ddl(&C, NULL, "\"ADMIN\"", k1);
    CHECK(!r && strstr(smartwire_error(&C), "no active row for procedure") && strcmp(sent_sql(), "") == 0,
          "export order: a kind with no active row is an error, nothing sent (%s)", smartwire_error(&C));
    ((sw_json *)swj_get(syn, "rule_order"))->num = syn_order;
    ((sw_json *)swj_get(proc, "is_active"))->b = proc_active;
    ((sw_json *)swj_get(view, "min_nps"))->s = view_min;
    end_conn();
}

static void test_export_refusals(void)
{
    begin_conn();
    smartwire_result *r = smartwire_catalog_export_ddl(&C, NULL, NULL, NULL);
    CHECK(!r && strstr(smartwire_error(&C), "needs a schema") && strcmp(sent_sql(), "") == 0,
          "export: a NULL schema is an error, nothing sent (%s)", smartwire_error(&C));
    r = smartwire_catalog_export_ddl(&C, NULL, "", NULL);
    CHECK(!r && strstr(smartwire_error(&C), "needs a schema") && strcmp(sent_sql(), "") == 0,
          "export: an empty schema is an error, nothing sent (%s)", smartwire_error(&C));
    end_conn();
    static const char *const empty[] = { NULL };
    static const char *const unknown[] = { "table", "function", NULL };
    static const char *const kinds[] = { "table", NULL };
    for (int i = 0; i < 2; i++) {
        begin_conn();
        answer_version(CASE_VERSION_TEXT);
        r = smartwire_catalog_export_ddl(&C, NULL, "\"ADMIN\"", i == 0 ? empty : unknown);
        const char *sent = sent_sql();
        if (i == 0)
            CHECK(!r && strstr(smartwire_error(&C), "objects is empty") && strcmp(sent, "SELECT version() AS version|") == 0,
                  "export: an empty objects list is an error, not an empty schema (%s)", smartwire_error(&C));
        else
            CHECK(!r && strstr(smartwire_error(&C), "no active row for function") &&
                  strcmp(sent, "SELECT version() AS version|") == 0,
                  "export: a kind that the export does not hold (functions) is an error (%s)", smartwire_error(&C));
        end_conn();
    }
    /* a failed schema check is an error, never "no schema" read as an empty export */
    begin_conn();
    answer_version(CASE_VERSION_TEXT);
    frame_E("ERROR:  Permission denied on \"_V_SCHEMA\".\n"); frame_Z();
    r = smartwire_catalog_export_ddl(&C, NULL, "\"ADMIN\"", kinds);
    CHECK(!r && strstr(smartwire_error(&C), "Permission denied"),
          "export: a failed schema query is an error (%s)", smartwire_error(&C));
    end_conn();
    CHECK(smartwire_catalog_export_ddl(NULL, NULL, "ADMIN", NULL) == NULL, "export: a NULL connection gives NULL");
}

/* A NULL in a literal or identifier placeholder is an error, never an empty text. */
static void test_null_literal(void)
{
    const struct ddl_case *d = case_named("external_table: a NULL DATAOBJECT is an error, not an empty literal");
    begin_conn();
    answer_version(CASE_VERSION_TEXT);
    answer_case("UPPERCASE");
    for (int s = 0; s < d->nsrc; s++) answer_rows(d->src[s].ncols, d->src[s].names, d->src[s].nrows, d->src[s].vals);
    smartwire_result *r = smartwire_catalog_ddl(&C, d->object, d->params);
    CHECK(!r && strstr(smartwire_error(&C), "\"dataobject\"") && strstr(smartwire_error(&C), "NULL") &&
          strstr(smartwire_error(&C), "literal"),
          "ddl: a NULL in a literal placeholder is an error that names the field (%s)", smartwire_error(&C));
    end_conn();
}

int main(void)
{
    test_pick();
    test_build();
    test_queries();
    test_results();
    test_ddl();
    test_ddl_untrusted();
    test_new_wrappers();
    test_names();
    test_export();
    test_export_order_is_data();
    test_export_refusals();
    test_null_literal();
    if (failures) { printf("catalog_948_test: %d FAILED\n", failures); return 1; }
    printf("catalog_948_test: all passed\n");
    return 0;
}
