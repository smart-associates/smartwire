/*
 * Live proof of #948 part 4 (catalog API and DDL reconstruction) on one lab
 * appliance. Opt-in: needs SMARTWIRE_TEST_HOSTS (one host), _USER,
 * _PASSWORD and _DB.
 *
 * The test makes two tables, a view, a synonym, a sequence and a procedure
 * (I948_*) and drops them at the end.
 *   lists   each list call finds its object; a pattern with no match gives
 *           0 rows; columns and keys give the rows of the table.
 *   errors  a relation that does not exist is an error, not 0 rows, and
 *           the connection stays usable.
 *   DDL     for each object: build the DDL, drop the object, run the DDL,
 *           build the DDL again. The two DDL texts and the catalog rows
 *           before and after must be the same.
 * A column default and a view literal hold a quote, a backslash and a ';':
 * the DDL must keep them, and the check of catalog text must accept them.
 * Small queries only.
 */
#include "smartwire.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int fails;
#define CHECK(cond, ...) do { int ok_ = (cond); printf(ok_ ? "ok   " : "FAIL "); printf(__VA_ARGS__); printf("\n"); if (!ok_) fails++; } while (0)

static smartwire_conn *c;
static char schema[128];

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
    quiet("DROP VIEW I948_V"); quiet("DROP SYNONYM I948_S"); quiet("DROP SEQUENCE I948_Q");
    quiet("DROP PROCEDURE I948_PR(INTEGER)");
    quiet("DROP TABLE I948_T IF EXISTS"); quiet("DROP TABLE I948_P IF EXISTS");
}

/* Every value of a result as one text; OBJID columns are left out (a new
 * object has a new id). Takes the result and frees it. NULL result = "". */
static char *dump(smartwire_result *r)
{
    size_t cap = 1 << 16, n = 0;
    char *out = malloc(cap);
    out[0] = 0;
    for (int i = 0; r && i < smartwire_nrows(r); i++) {
        for (int k = 0; k < smartwire_ncols(r); k++) {
            const char *name = smartwire_col_name(r, k);
            if (strcmp(name, "OBJID") == 0) continue;
            const char *v = smartwire_value(r, i, k);
            n += (size_t)snprintf(out + n, cap - n, "%s=%s|", name, v ? v : "(null)");
            if (n >= cap - 1) { n = cap - 1; break; }
        }
        if (n < cap - 1) out[n++] = '\n', out[n] = 0;
    }
    smartwire_result_free(r);
    return out;
}

/* Row index of the row whose column `col` is `want`, or -1. */
static int find(const smartwire_result *r, int col, const char *want)
{
    for (int i = 0; r && i < smartwire_nrows(r); i++)
        if (smartwire_value(r, i, col) && strcmp(smartwire_value(r, i, col), want) == 0) return i;
    return -1;
}

/* The round trip of one object. snap gives the catalog rows of the object
 * for the compare before and after (NULL = compare the DDL only). */
static void round_trip(const char *object, const char *const *params, const char *drop_sql,
                       smartwire_result *(*snap)(void))
{
    smartwire_result *d1 = smartwire_catalog_ddl(c, object, params);
    CHECK(d1 && smartwire_nrows(d1) >= 1, "ddl %s: built (%s)", object, d1 ? "" : smartwire_error(c));
    if (!d1) return;
    for (int i = 0; i < smartwire_nrows(d1); i++) printf("     %s\n", smartwire_value(d1, i, 0));
    char *before = snap ? dump(snap()) : NULL;
    int ok = run(drop_sql) == 0;
    CHECK(ok, "ddl %s: the object is dropped", object);
    smartwire_result *gone = smartwire_catalog_ddl(c, object, params);
    CHECK(!gone && smartwire_error(c)[0], "ddl %s: the dropped object is an error, not empty DDL (%s)",
          object, smartwire_error(c));
    smartwire_result_free(gone);
    for (int i = 0; ok && i < smartwire_nrows(d1); i++) ok = run(smartwire_value(d1, i, 0)) == 0;
    CHECK(ok, "ddl %s: every statement of the DDL runs", object);
    smartwire_result *d2 = smartwire_catalog_ddl(c, object, params);
    char *t1 = dump(d1), *t2 = dump(d2);
    CHECK(d2 && strcmp(t1, t2) == 0, "ddl %s: the DDL of the new object is the same DDL", object);
    if (snap) {
        char *after = dump(snap());
        CHECK(before[0] && strcmp(before, after) == 0, "ddl %s: the catalog rows are the same as before", object);
        if (strcmp(before, after) != 0) printf("--- before\n%s--- after\n%s", before, after);
        free(after);
    }
    free(before); free(t1); free(t2);
}

/* columns + every key list + the distribution and organize columns of I948_T */
static smartwire_result *snap_table(void)
{
    const char *p[] = { "schema", schema, "relation", "I948_T", NULL };
    static const char *const keys[] = { "columns", "primary_key", "unique_keys", "foreign_keys",
                                        "distribution_columns", "organize_columns", "table" };
    size_t cap = 1 << 16, n = 0;
    static char all[1 << 16];
    all[0] = 0;
    for (size_t i = 0; i < sizeof keys / sizeof keys[0]; i++) {
        char *t = dump(smartwire_catalog_query(c, keys[i], p));
        n += (size_t)snprintf(all + n, cap - n, "[%s]\n%s", keys[i], t);
        free(t);
    }
    /* the caller wants one result: give the collected text back as one value */
    const char *v[] = { all };
    return smartwire_query_params(c, "SELECT ?::VARCHAR(60000) AS SNAP", 1, v);
}

int main(void)
{
    if (!getenv("SMARTWIRE_TEST_HOSTS") || !getenv("SMARTWIRE_TEST_USER") ||
        !getenv("SMARTWIRE_TEST_PASSWORD") || !getenv("SMARTWIRE_TEST_DB")) {
        fprintf(stderr, "set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD and _DB\n");
        return 2;
    }
    const char *db = getenv("SMARTWIRE_TEST_DB");
    char err[512];
    smartwire_opts o; memset(&o, 0, sizeof o);
    o.host = getenv("SMARTWIRE_TEST_HOSTS"); o.port = 5480; o.database = db;
    o.user = getenv("SMARTWIRE_TEST_USER"); o.password = getenv("SMARTWIRE_TEST_PASSWORD");
    c = smartwire_connect_opts2(&o, sizeof o, 0, err, sizeof err);
    CHECK(c != NULL, "login (%s)", c ? "" : err);
    if (!c) return 1;

    cleanup();
    int ok =
        run("CREATE TABLE I948_P (PID INTEGER NOT NULL, PQ INTEGER NOT NULL, "
            "CONSTRAINT I948_P_PK PRIMARY KEY (PID, PQ)) DISTRIBUTE ON (PID)") == 0 &&
        run("CREATE TABLE I948_T (ID INTEGER NOT NULL, NAME VARCHAR(20) DEFAULT 'x', "
            "QTY INTEGER DEFAULT 0, \"we ird\" DATE, TXT VARCHAR(20) DEFAULT 'a''b\\;c', CONSTRAINT I948_T_PK PRIMARY KEY (ID), "
            "CONSTRAINT I948_T_U UNIQUE (NAME, QTY), CONSTRAINT I948_T_FK FOREIGN KEY (ID, QTY) "
            "REFERENCES I948_P (PID, PQ)) DISTRIBUTE ON (ID, NAME) ORGANIZE ON (QTY)") == 0 &&
        run("COMMENT ON TABLE I948_T IS 'the table''s comment'") == 0 &&
        run("COMMENT ON COLUMN I948_T.QTY IS 'the quantity'") == 0 &&
        run("CREATE VIEW I948_V AS SELECT ID, NAME, 'q''\\;' AS LIT FROM I948_T WHERE QTY > 0") == 0 &&
        run("COMMENT ON VIEW I948_V IS 'a view'") == 0 &&
        run("CREATE SYNONYM I948_S FOR I948_T") == 0 &&
        run("CREATE SEQUENCE I948_Q AS BIGINT START WITH 5 INCREMENT BY 2 MINVALUE 1 MAXVALUE 1000 NO CYCLE") == 0 &&
        run("CREATE PROCEDURE I948_PR(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS BEGIN_PROC "
            "BEGIN RETURN $1 + 1; END; END_PROC") == 0;
    CHECK(ok, "setup: the I948_* objects exist");
    if (!ok) { cleanup(); smartwire_close(c); return 1; }

    /* ---- lists ---- */
    smartwire_result *r = smartwire_catalog_databases(c, NULL);
    CHECK(r && find(r, 0, db) >= 0, "databases: the test database is in the list (%d rows)", r ? smartwire_nrows(r) : -1);
    smartwire_result_free(r);
    r = smartwire_catalog_tables(c, NULL, NULL, "I948\\_%");
    CHECK(r && smartwire_nrows(r) == 2 && find(r, 2, "I948_P") >= 0 && find(r, 2, "I948_T") >= 0,
          "tables: the pattern I948\\_%% gives the 2 tables (%d rows) %s", r ? smartwire_nrows(r) : -1,
          r ? "" : smartwire_error(c));
    if (r && smartwire_nrows(r)) snprintf(schema, sizeof schema, "%s", smartwire_value(r, 0, 1));
    int ti = find(r, 2, "I948_T");
    CHECK(ti >= 0 && smartwire_value(r, ti, 5) && strcmp(smartwire_value(r, ti, 5), "the table's comment") == 0,
          "tables: the comment of the table is in the row");
    smartwire_result_free(r);
    if (!schema[0]) { cleanup(); smartwire_close(c); return 1; }
    r = smartwire_catalog_tables(c, db, schema, "I948\\_%");
    CHECK(r && smartwire_nrows(r) == 2, "tables: the same rows with the database and the schema named (%d) %s",
          r ? smartwire_nrows(r) : -1, r ? "" : smartwire_error(c));
    smartwire_result_free(r);
    r = smartwire_catalog_tables(c, NULL, NULL, "I948XNONE%");
    CHECK(r && smartwire_nrows(r) == 0, "tables: no match gives 0 rows and no error");
    smartwire_result_free(r);
    r = smartwire_catalog_schemas(c, NULL, NULL);
    CHECK(r && find(r, 1, schema) >= 0, "schemas: the schema of the tables is in the list");
    smartwire_result_free(r);
    r = smartwire_catalog_views(c, NULL, NULL, "I948%");
    CHECK(r && smartwire_nrows(r) == 1 && find(r, 2, "I948_V") == 0, "views: I948_V");
    smartwire_result_free(r);
    r = smartwire_catalog_synonyms(c, NULL, NULL, "I948%");
    CHECK(r && smartwire_nrows(r) == 1 && find(r, 2, "I948_S") == 0 && find(r, 5, "I948_T") == 0,
          "synonyms: I948_S refers to I948_T");
    smartwire_result_free(r);
    r = smartwire_catalog_sequences(c, NULL, NULL, "I948%");
    CHECK(r && smartwire_nrows(r) == 1 && find(r, 2, "I948_Q") == 0, "sequences: I948_Q");
    smartwire_result_free(r);
    char args[64] = "";
    r = smartwire_catalog_procedures(c, NULL, NULL, "I948%");
    CHECK(r && smartwire_nrows(r) == 1 && find(r, 2, "I948_PR") == 0, "procedures: I948_PR (%s)",
          r ? "" : smartwire_error(c));
    if (r && smartwire_nrows(r) == 1) snprintf(args, sizeof args, "%s", smartwire_value(r, 0, 4));
    smartwire_result_free(r);
    r = smartwire_catalog_columns(c, NULL, schema, "I948_T");
    CHECK(r && smartwire_nrows(r) == 5 && strcmp(smartwire_value(r, 0, 5), "ID") == 0 &&
          strcmp(smartwire_value(r, 3, 5), "we ird") == 0 &&
          strcmp(smartwire_value(r, 1, 6), "CHARACTER VARYING(20)") == 0,
          "columns: the 5 columns of I948_T in order, with the type text");
    smartwire_result_free(r);
    static const struct { const char *kind, *table; int rows; } K[] = {
        {"primary", "I948_T", 1}, {"unique", "I948_T", 2}, {"foreign", "I948_T", 2},
        {"referencing", "I948_P", 2}, {"foreign", "I948_P", 0}, {"primary", "I948_P", 2} };
    for (size_t i = 0; i < sizeof K / sizeof K[0]; i++) {
        r = smartwire_catalog_keys(c, K[i].kind, NULL, schema, K[i].table);
        CHECK(r && smartwire_nrows(r) == K[i].rows, "keys %s of %s: %d rows (got %d) %s", K[i].kind,
              K[i].table, K[i].rows, r ? smartwire_nrows(r) : -1, r ? "" : smartwire_error(c));
        smartwire_result_free(r);
    }

    /* ---- errors ---- */
    r = smartwire_catalog_columns(c, NULL, schema, "I948_NO_SUCH");
    CHECK(!r && strstr(smartwire_error(c), "no such object"), "columns of a relation that does not "
          "exist: an error, not 0 rows (%s)", smartwire_error(c));
    r = smartwire_catalog_tables(c, "I948_NO_SUCH_DB", NULL, NULL);
    CHECK(!r && strstr(smartwire_error(c), "catalog query \"tables\" failed"),
          "tables of a database that does not exist: the server error (%s)", smartwire_error(c));
    CHECK(run("SELECT 1") == 0, "the connection is usable after the errors");

    /* ---- DDL round trips ---- */
    const char *pv[] = { "schema", schema, "view", "I948_V", NULL };
    round_trip("view", pv, "DROP VIEW I948_V", NULL);
    const char *ps[] = { "schema", schema, "synonym", "I948_S", NULL };
    round_trip("synonym", ps, "DROP SYNONYM I948_S", NULL);
    const char *pq[] = { "database", db, "schema", schema, "sequence", "I948_Q", NULL };
    round_trip("sequence", pq, "DROP SEQUENCE I948_Q", NULL);
    const char *pp[] = { "schema", schema, "procedure", "I948_PR", "arguments", args, NULL };
    round_trip("procedure", pp, "DROP PROCEDURE I948_PR(INTEGER)", NULL);
    r = smartwire_query(c, "CALL I948_PR(41)");
    CHECK(r && smartwire_nrows(r) == 1 && strcmp(smartwire_value(r, 0, 0), "42") == 0,
          "procedure: the procedure from the DDL runs and gives 42 (%s)", r ? "" : smartwire_error(c));
    smartwire_result_free(r);
    const char *pt[] = { "schema", schema, "relation", "I948_T", NULL };
    round_trip("table", pt, "DROP TABLE I948_T", snap_table);
    const char *pn[] = { "schema", schema, "relation", "I948_NO_SUCH", NULL };
    r = smartwire_catalog_ddl(c, "table", pn);
    CHECK(!r && strstr(smartwire_error(c), "no such object"), "ddl of a table that does not exist: "
          "an error (%s)", smartwire_error(c));

    cleanup();
    r = smartwire_catalog_tables(c, NULL, NULL, "I948\\_%");
    CHECK(r && smartwire_nrows(r) == 0, "cleanup: no I948_* table is left");
    smartwire_result_free(r);
    smartwire_close(c);
    printf(fails ? "live_948_catalog_e2e: %d FAILED\n" : "live_948_catalog_e2e: all passed\n", fails);
    return fails ? 1 : 0;
}
