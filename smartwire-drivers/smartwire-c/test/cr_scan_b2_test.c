/*
 * Batch B2, must-fix first: NPS ends a "--" comment at the first CR OR LF
 * (proven live on 7.2 and 11.2: "SELECT 1 AS a --x<CR>, 2 AS b" gives two
 * columns). Every scanner of the library must read the text the same way.
 * Scanners: the DDL fragment check, the placeholder scan, the first-keyword
 * scan, the SET DATESTYLE guard (also with a quoted parameter name), and
 * the statement splitter of the batch check. Unity build, fake server.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"
#include "fake_wire_981.h"

static int ddl_refused(const char *text)
{
    sw_ddl_ctx x;
    memset(&x, 0, sizeof x);
    x.c = &C;
    x.object = "table";
    C.err[0] = 0;
    return sw_ddl_raw_check(&x, "f", text, 0, 0) != 0;
}

static int datestyle(const char *sql) { return sw_sets_datestyle(sql); }

int main(void)
{
    begin_conn();

    /* a. the DDL fragment check */
    CHECK(ddl_refused("x --c\r; DROP TABLE t"), "fragment: ';' after a CR-ended comment is refused");
    CHECK(ddl_refused("x --c\n; DROP TABLE t"), "fragment: ';' after a LF-ended comment is refused");
    CHECK(!ddl_refused("x --c; DROP TABLE t\r"), "fragment: ';' inside the comment is not a statement end");

    /* b. the placeholder scan */
    sw_scan sc;
    C.err[0] = 0;
    CHECK(sw_scan_sql(&C, "SELECT 1 --c\r, ?", &sc) == 0 && sc.n == 1,
          "placeholder: a '?' after a CR-ended comment is bound (n=%d)", sc.n);
    sw_scan_free(&sc);
    CHECK(sw_scan_sql(&C, "SELECT 1 --c?\r, 2", &sc) == 0 && sc.n == 0,
          "placeholder: a '?' inside the comment is not bound (n=%d)", sc.n);
    sw_scan_free(&sc);
    CHECK(sw_scan_sql(&C, "SELECT 1 --c\r; SELECT 2", &sc) == 0 && sc.nsemi == 1,
          "splitter: ';' after a CR-ended comment is a statement end (nsemi=%d)", sc.nsemi);
    sw_scan_free(&sc);

    /* c. the injection case: after the CR the quote starts a literal that has no end */
    const char *vals[1] = { "'; DROP TABLE t; --" };
    smartwire_result *r = smartwire_query_params(&C, "SELECT 1 --'\r, '\n ?", 1, vals);
    CHECK(r == NULL && strstr(smartwire_error(&C), "unterminated") != NULL &&
          strcmp(sent_sql(), "") == 0,
          "injection: refused as an unterminated literal, nothing sent (%s)", smartwire_error(&C));
    answer_select1();
    vals[0] = "7";
    r = smartwire_query_params(&C, "SELECT 1 --c\r, ?", 1, vals);
    CHECK(r != NULL && strstr(sent_sql(), "SELECT 1 --c\r, '7'") != NULL,
          "placeholder: the value is bound after a CR-ended comment (%s)", smartwire_error(&C));
    if (r) smartwire_result_free(r);

    /* d. the first keyword */
    CHECK(sw_first_keyword_is("--x\rROLLBACK", "ROLLBACK"), "first keyword: ROLLBACK after a CR-ended comment");
    CHECK(sw_first_keyword_is("--x\nROLLBACK", "ROLLBACK"), "first keyword: ROLLBACK after a LF-ended comment");
    CHECK(!sw_first_keyword_is("--x ROLLBACK\r", "ROLLBACK"), "first keyword: no keyword inside the comment");
    CHECK(sw_is_commit("--x\rCOMMIT"), "first keyword: COMMIT after a CR-ended comment");

    /* e. the SET DATESTYLE guard */
    CHECK(datestyle("--x\rSET DATESTYLE TO 'SQL'"), "datestyle: after a CR-ended comment");
    CHECK(datestyle("SELECT 1 --x\r; SET DATESTYLE TO 'SQL'"), "datestyle: ';' after a CR-ended comment");
    CHECK(!datestyle("SELECT 1 --x\rSET DATESTYLE TO 'SQL'"), "datestyle: the same text is one statement, not a SET");
    CHECK(datestyle("SET \"DATESTYLE\" TO 'SQL'"), "datestyle: quoted upper case name");
    CHECK(datestyle("SET \"datestyle\" TO 'SQL'"), "datestyle: quoted lower case name");
    CHECK(datestyle("SET SESSION \"DateStyle\" TO 'SQL'"), "datestyle: SESSION and a quoted name");
    CHECK(datestyle("SET/**/DATESTYLE TO 'SQL'"), "datestyle: a block comment between the words");
    CHECK(datestyle("SET --x\n\"DATESTYLE\" TO 'SQL'"), "datestyle: a LF comment and a quoted name");
    CHECK(datestyle("SET --x\r\"DATESTYLE\" TO 'SQL'"), "datestyle: a CR comment and a quoted name");
    CHECK(!datestyle("SET \"DATE\"\"STYLE\" TO 'SQL'"), "datestyle: a quoted name with a doubled quote is another name");
    CHECK(!datestyle("SET \"x DATESTYLE\" TO 'SQL'"), "datestyle: a longer quoted name is another name");
    CHECK(!datestyle("SET TIMEZONE TO 'UTC'"), "datestyle: another SET passes");
    r = smartwire_query(&C, "SET \"datestyle\" TO 'SQL'");
    CHECK(r == NULL && strstr(smartwire_error(&C), "DATESTYLE is refused") && strcmp(sent_sql(), "") == 0,
          "datestyle: the call is refused and nothing is sent (%s)", smartwire_error(&C));

    end_conn();
    printf(failures ? "FAILED\n" : "ALL OK\n");
    return failures ? 1 : 0;
}
