/*
 * Regression test for #80: the '?' placeholder scanner must skip -- and
 * block comments, "double-quoted" identifiers and '' escapes, so that each
 * bound value becomes exactly one literal. Unterminated quotes and block
 * comments must fail the render. Unity build; needs no network.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

#include <assert.h>
#include <string.h>

static int fails;

static void expect(const char *sql, int n, const char *const *pv, const char *want)
{
    smartwire_conn c; memset(&c, 0, sizeof c);
    nz_buf out = {0};
    int rc = sw_render_params(&c, sql, n, pv, &out);
    const char *got = rc == 0 ? (out.p ? out.p : sql) : NULL;
    if (want == NULL ? rc == 0 : (rc != 0 || strcmp(got, want) != 0)) {
        fprintf(stderr, "FAIL: %s\n  got:  %s\n  want: %s\n", sql,
                rc == 0 ? got : "(error)", want ? want : "(error)");
        fails++;
    } else {
        printf("ok %s\n", sql);
    }
    free(out.p);
}

int main(void)
{
    const char *inj[] = { "' OR 1=1 --" };
    /* T1: apostrophe inside a line comment must not flip literal state */
    expect("SELECT * FROM t WHERE status <> 'pending' -- don't\nAND owner = ?", 1, inj,
           "SELECT * FROM t WHERE status <> 'pending' -- don't\nAND owner = ''' OR 1=1 --'");
    /* T2: apostrophe inside a double-quoted identifier */
    expect("SELECT * FROM t WHERE \"o'brien\" = 1 AND d = ?", 1, inj,
           "SELECT * FROM t WHERE \"o'brien\" = 1 AND d = ''' OR 1=1 --'");
    /* '?' inside a literal (with '' escape) and inside comments is not a placeholder */
    const char *one[] = { "x" };
    expect("SELECT 'it''s ?', ? /* ? 'q */ -- ?\n", 1, one,
           "SELECT 'it''s ?', 'x' /* ? 'q */ -- ?\n");
    expect("SELECT \"a\"\"?\" , ?", 1, one, "SELECT \"a\"\"?\" , 'x'");
    expect("SELECT /* ? */ ?", 1, one, "SELECT /* ? */ 'x'");
    expect("SELECT /* /* ? */ ? */ ?", 1, one, "SELECT /* /* ? */ ? */ 'x'");   /* nested: counted */
    /* line comment running to end of text is fine */
    expect("SELECT ? -- trailing ?", 1, one, "SELECT 'x' -- trailing ?");
    /* ordinary SQL unchanged; NULL binding */
    const char *two[] = { "a", NULL };
    expect("INSERT INTO t VALUES (?, ?)", 2, two, "INSERT INTO t VALUES ('a', NULL)");
    /* placeholder counts and unterminated constructs fail */
    expect("SELECT 'unterminated ?", 0, NULL, NULL);
    expect("SELECT \"unterminated ?", 0, NULL, NULL);
    expect("SELECT /* unterminated ?", 0, NULL, NULL);
    expect("SELECT /* /* nested */ ?", 0, NULL, NULL);
    expect("SELECT 1 -- ?", 1, one, NULL);      /* 1 supplied, 0 placeholders */
    expect("SELECT ?, ?", 1, one, NULL);         /* 2 placeholders, 1 supplied */
    if (fails) { fprintf(stderr, "%d failure(s)\n", fails); return 1; }
    printf("param_lexer_test: all ok\n");
    return 0;
}
