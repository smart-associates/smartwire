/*
 * Live proof of the catalog extension (CATALOG-AND-LOAD.md sections 3 to 5)
 * on one lab appliance. Opt-in: needs SMARTWIRE_TEST_HOSTS (one host),
 * _USER, _PASSWORD and _DB.
 *
 * The test makes a sequence, two tables, an external table, a view, a synonym
 * and a procedure (ICX_C_*) in the current schema of the user and drops them at
 * the end. (The lab user has no right to create a schema.)
 *   lists    each new list call works (rows or 0 rows, never an error);
 *   names    a plain lower-case name finds the upper-case object, a quoted
 *            lower-case name finds nothing;
 *   DDL      the DDL of the external table, run after a drop, gives the same
 *            catalog row and the same DDL;
 *   export   export_ddl of the schema gives the statements in the order of
 *            the file; the quoted lower-case schema is "no such schema";
 *            a filter gives the kinds that it names.
 * Small queries only (NPS 7.2 restarts when a client closes during a query).
 */
#include "smartwire.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int fails;
#define CHECK(cond, ...) do { int ok_ = (cond); printf(ok_ ? "ok   " : "FAIL "); printf(__VA_ARGS__); printf("\n"); if (!ok_) fails++; } while (0)

static smartwire_conn *c;
static char sch[128], lsch[128], qlsch[132], qsch[132];   /* the schema: NPS case, lower case, both quoted */

static int run(const char *sql)
{
    smartwire_result *r = smartwire_query(c, sql);
    if (!r) { printf("     [%s] failed: %s\n", sql, smartwire_error(c)); return -1; }
    smartwire_result_free(r);
    return 0;
}
static void quiet(const char *sql) { smartwire_result_free(smartwire_query(c, sql)); }

static void cleanup(void)
{
    quiet("DROP VIEW ICX_C_V");
    quiet("DROP SYNONYM ICX_C_S");
    quiet("DROP SEQUENCE ICX_C_Q");
    quiet("DROP PROCEDURE ICX_C_PR(INTEGER)");
    quiet("DROP TABLE ICX_C_EXT IF EXISTS");
    quiet("DROP TABLE ICX_C_P IF EXISTS");
    quiet("DROP TABLE ICX_C_T IF EXISTS");
}

/* The text of all rows of a result (column 0), one per line; frees the result. */
static char *rows_text(smartwire_result *r)
{
    char *out = calloc(1, 1 << 16);
    size_t n = 0;
    for (int i = 0; r && i < smartwire_nrows(r); i++)
        n += (size_t)snprintf(out + n, (1 << 16) - n, "%s\n", smartwire_value(r, i, 0));
    smartwire_result_free(r);
    return out;
}

/* All values of the one row of an external_table lookup, with no OBJID. */
static char *ext_row(void)
{
    smartwire_result *r = smartwire_catalog_external_table(c, NULL, lsch, "icx_c_ext");
    char *out = calloc(1, 1 << 14);
    size_t n = 0;
    for (int k = 0; r && smartwire_nrows(r) == 1 && k < smartwire_ncols(r); k++) {
        const char *v = smartwire_value(r, 0, k);
        n += (size_t)snprintf(out + n, (1 << 14) - n, "%s=%s|", smartwire_col_name(r, k), v ? v : "(null)");
    }
    if (!r) printf("     external_table failed: %s\n", smartwire_error(c));
    smartwire_result_free(r);
    return out;
}

/* The position of the statement that starts with `start` and names `name` in its first line, or -1. */
static int stmt_pos(const char *text, const char *start, const char *name)
{
    char quoted[80];
    snprintf(quoted, sizeof quoted, "\"%s\"", name);
    for (const char *p = text; (p = strstr(p, start)) != NULL; p += strlen(start)) {
        const char *eol = strchr(p, '\n');
        const char *q = strstr(p, quoted);
        if (q && (!eol || q < eol)) return (int)(p - text);
    }
    return -1;
}

static int pos(const char *text, const char *needle)
{
    const char *p = strstr(text, needle);
    return p ? (int)(p - text) : -1;
}

int main(void)
{
    if (!getenv("SMARTWIRE_TEST_HOSTS") || !getenv("SMARTWIRE_TEST_USER") ||
        !getenv("SMARTWIRE_TEST_PASSWORD") || !getenv("SMARTWIRE_TEST_DB")) {
        fprintf(stderr, "set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD and _DB\n");
        return 2;
    }
    char err[512];
    smartwire_opts o; memset(&o, 0, sizeof o);
    o.host = getenv("SMARTWIRE_TEST_HOSTS"); o.port = 5480; o.database = getenv("SMARTWIRE_TEST_DB");
    o.user = getenv("SMARTWIRE_TEST_USER"); o.password = getenv("SMARTWIRE_TEST_PASSWORD");
    c = smartwire_connect_opts2(&o, sizeof o, 0, err, sizeof err);
    CHECK(c != NULL, "login (%s)", c ? "" : err);
    if (!c) return 1;

    smartwire_result *cs = smartwire_query(c, "SELECT CURRENT_SCHEMA");
    if (!cs || smartwire_nrows(cs) != 1) { printf("FAIL current schema: %s\n", cs ? "no row" : smartwire_error(c)); return 1; }
    snprintf(sch, sizeof sch, "%s", smartwire_value(cs, 0, 0));
    smartwire_result_free(cs);
    for (size_t i = 0; sch[i]; i++) lsch[i] = (char)((sch[i] >= 'A' && sch[i] <= 'Z') ? sch[i] + 32 : sch[i]);
    snprintf(qlsch, sizeof qlsch, "\"%s\"", lsch);
    snprintf(qsch, sizeof qsch, "\"%s\"", sch);
    CHECK(strcmp(sch, lsch) != 0, "setup: the current schema has an upper-case name (a lower-case name would not prove the fold)");

    cleanup();
    int ok =
        run("CREATE SEQUENCE ICX_C_Q AS BIGINT START WITH 5 INCREMENT BY 2 MINVALUE 1 MAXVALUE 1000 NO CYCLE") == 0 &&
        run("CREATE TABLE ICX_C_P (PID INTEGER NOT NULL, CONSTRAINT ICX_C_P_PK PRIMARY KEY (PID)) DISTRIBUTE ON (PID)") == 0 &&
        run("CREATE TABLE ICX_C_T (ID INTEGER NOT NULL, NAME VARCHAR(20) DEFAULT 'x', "
            "CONSTRAINT ICX_C_T_FK FOREIGN KEY (ID) REFERENCES ICX_C_P (PID)) DISTRIBUTE ON (ID)") == 0 &&
        run("CREATE EXTERNAL TABLE ICX_C_EXT (ID INTEGER, NAME VARCHAR(20)) USING "
            "(DATAOBJECT('/tmp/icx_c_ext.csv') DELIMITER '|' NULLVALUE 'NULL' SKIPROWS 1 MAXERRORS 5 "
            "DATESTYLE 'YMD' DATEDELIM '-' ENCODING 'internal')") == 0 &&
        run("CREATE VIEW ICX_C_V AS SELECT ID, NAME FROM ICX_C_T") == 0 &&
        run("CREATE SYNONYM ICX_C_S FOR ICX_C_T") == 0 &&
        run("CREATE PROCEDURE ICX_C_PR(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS BEGIN_PROC "
            "BEGIN RETURN $1 + 1; END; END_PROC") == 0;
    CHECK(ok, "setup: the ICX_C_* objects exist");
    if (!ok) { cleanup(); smartwire_close(c); return 1; }

    /* ---- each new list, once ---- */
    smartwire_result *r;
    struct { const char *name; smartwire_result *r; } L[] = {
        {"plain_views", smartwire_catalog_plain_views(c, NULL, lsch, "icx\\_c\\_%")},
        {"table_sizes", smartwire_catalog_table_sizes(c, NULL, lsch, "icx\\_c\\_%")},
        {"sessions", smartwire_catalog_sessions(c, NULL, NULL)},
        {"running_queries", smartwire_catalog_running_queries(c)},
        {"query_history", smartwire_catalog_query_history(c, NULL, NULL)},
        {"users", smartwire_catalog_users(c, NULL)},
        {"groups", smartwire_catalog_groups(c, NULL)},
        {"group_members", smartwire_catalog_group_members(c, NULL, NULL)},
        {"functions", smartwire_catalog_functions(c, NULL, lsch, "icx\\_c\\_%")},
        {"aggregates", smartwire_catalog_aggregates(c, NULL, lsch, "icx\\_c\\_%")},
        {"objects", smartwire_catalog_objects(c, NULL, lsch, "icx\\_c\\_%", NULL)},
    };
    for (size_t i = 0; i < sizeof L / sizeof L[0]; i++) {
        CHECK(L[i].r != NULL, "%s: %d rows %s", L[i].name, L[i].r ? smartwire_nrows(L[i].r) : -1,
              L[i].r ? "" : smartwire_error(c));
        if (i == 0) CHECK(L[i].r && smartwire_nrows(L[i].r) == 1, "plain_views: the one view of the schema, found by a lower-case schema name");
        if (i == 1) CHECK(L[i].r && smartwire_nrows(L[i].r) == 3, "table_sizes: the 2 tables and the external table (%d rows)", L[i].r ? smartwire_nrows(L[i].r) : -1);
        if (i == 10) CHECK(L[i].r && smartwire_nrows(L[i].r) >= 5, "objects: the objects of the schema (%d rows)", L[i].r ? smartwire_nrows(L[i].r) : -1);
        smartwire_result_free(L[i].r);
    }

    /* ---- names ---- */
    r = smartwire_catalog_tables(c, NULL, lsch, "icx\\_c\\_t");
    CHECK(r && smartwire_nrows(r) == 1, "names: a plain lower-case schema and pattern find the upper-case table (%d rows)",
          r ? smartwire_nrows(r) : -1);
    smartwire_result_free(r);
    r = smartwire_catalog_tables(c, NULL, qlsch, "icx\\_c\\_%");
    CHECK(r && smartwire_nrows(r) == 0, "names: a quoted lower-case schema finds no table (%d rows)", r ? smartwire_nrows(r) : -1);
    smartwire_result_free(r);
    r = smartwire_catalog_tables(c, NULL, qsch, "ICX\\_C\\_%");
    CHECK(r && smartwire_nrows(r) == 3, "names: a quoted upper-case schema finds the 2 tables and the external table (%d rows)",
          r ? smartwire_nrows(r) : -1);
    smartwire_result_free(r);

    /* ---- the external table ---- */
    r = smartwire_catalog_external_table(c, NULL, lsch, "icx_c_ext");
    CHECK(r && smartwire_nrows(r) == 1, "external_table: one row (%s)", r ? "" : smartwire_error(c));
    smartwire_result_free(r);
    r = smartwire_catalog_external_table(c, NULL, lsch, "no_such_ext");
    CHECK(!r && strstr(smartwire_error(c), "no such object"), "external_table: no such table is an error (%s)", smartwire_error(c));
    const char *p[] = { "schema", lsch, "relation", "icx_c_ext", NULL };
    smartwire_result *d1 = smartwire_catalog_ddl(c, "external_table", p);
    CHECK(d1 && smartwire_nrows(d1) >= 1, "ddl external_table: built (%s)", d1 ? "" : smartwire_error(c));
    if (d1) {
        printf("     ---- the DDL of the external table ----\n");
        for (int i = 0; i < smartwire_nrows(d1); i++) printf("%s\n", smartwire_value(d1, i, 0));
        printf("     ---- end ----\n");
    }
    char *before = ext_row();
    char *ddl_before = rows_text(d1);
    int ran = d1 != NULL && run("DROP TABLE ICX_C_EXT") == 0;
    if (ran) {
        /* the statements end with ';' and a statement may hold newlines: run the whole text one statement at a time */
        char *text = strdup(ddl_before);
        char *s = text;
        int all = 1;
        while (*s) {
            char *e = strstr(s, ";\n");
            if (!e) break;
            e[1] = 0;
            if (run(s)) all = 0;
            s = e + 2;
        }
        CHECK(all, "ddl external_table: the DDL ran after the drop");
        free(text);
    }
    char *after = ext_row();
    CHECK(ran && strcmp(before, after) == 0 && before[0], "ddl external_table: the catalog row is the same after the round trip");
    if (strcmp(before, after)) printf("     before [%s]\n     after  [%s]\n", before, after);
    char *ddl_after = rows_text(smartwire_catalog_ddl(c, "EXTERNAL_TABLE", p));
    CHECK(strcmp(ddl_before, ddl_after) == 0 && ddl_after[0], "ddl external_table: the DDL is the same after the round trip (the kind has any case)");
    free(before); free(after); free(ddl_before); free(ddl_after);

    /* ---- the export ---- */
    smartwire_result *x = smartwire_catalog_export_ddl(c, NULL, lsch, NULL);
    CHECK(x != NULL, "export_ddl: the plain lower-case schema exports (%s)", x ? "" : smartwire_error(c));
    int nx = x ? smartwire_nrows(x) : -1;
    char *xt = rows_text(x);
    printf("     the export: %d statements\n", nx);
    int pseq = stmt_pos(xt, "CREATE SEQUENCE", "ICX_C_Q"), pp = stmt_pos(xt, "CREATE TABLE", "ICX_C_P"),
        pt = stmt_pos(xt, "CREATE TABLE", "ICX_C_T"), pe = stmt_pos(xt, "CREATE EXTERNAL TABLE", "ICX_C_EXT"),
        pv = stmt_pos(xt, "CREATE OR REPLACE VIEW", "ICX_C_V"), ppr = stmt_pos(xt, "CREATE OR REPLACE PROCEDURE", "ICX_C_PR"),
        psy = stmt_pos(xt, "CREATE SYNONYM", "ICX_C_S");
    printf("     positions: seq %d P %d T %d ext %d view %d proc %d syn %d\n", pseq, pp, pt, pe, pv, ppr, psy);
    CHECK(pseq >= 0 && pp > pseq && pt > pp && pe > pt && pv > pe && ppr > pv && psy > ppr,
          "export_ddl: sequence, tables (the referred table first), external table, view, procedure, synonym in the file order");
    free(xt);
    x = smartwire_catalog_export_ddl(c, NULL, qlsch, NULL);
    CHECK(!x && strstr(smartwire_error(c), "found no schema"), "export_ddl: the quoted lower-case schema is not found (%s)", smartwire_error(c));
    const char *kinds[] = { "VIEW", "external_table", NULL };
    x = smartwire_catalog_export_ddl(c, NULL, lsch, kinds);
    int gotk = x != NULL;
    xt = rows_text(x);
    CHECK(gotk && stmt_pos(xt, "CREATE EXTERNAL TABLE", "ICX_C_EXT") >= 0 &&
          stmt_pos(xt, "CREATE OR REPLACE VIEW", "ICX_C_V") > stmt_pos(xt, "CREATE EXTERNAL TABLE", "ICX_C_EXT") &&
          pos(xt, "CREATE TABLE") < 0 && pos(xt, "CREATE SEQUENCE") < 0 && pos(xt, "CREATE SYNONYM") < 0,
          "export_ddl: a filter gives the two kinds that it names (%s)", gotk ? "" : smartwire_error(c));
    free(xt);
    static const char *const none[] = { NULL };
    x = smartwire_catalog_export_ddl(c, NULL, lsch, none);
    CHECK(!x && strstr(smartwire_error(c), "objects is empty"), "export_ddl: an empty filter is an error (%s)", smartwire_error(c));
    x = smartwire_catalog_export_ddl(c, NULL, "icx_no_such_schema", NULL);
    CHECK(!x && strstr(smartwire_error(c), "found no schema"), "export_ddl: a schema that does not exist is an error (%s)", smartwire_error(c));

    cleanup();
    smartwire_close(c);
    printf(fails ? "FAILED: %d\n" : "all passed\n", fails);
    return fails ? 1 : 0;
}
