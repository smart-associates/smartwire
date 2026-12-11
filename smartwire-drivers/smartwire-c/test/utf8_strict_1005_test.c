/*
 * Regression test for #1005: NCHAR, NVARCHAR, JSON, JSONB, JSONPATH and
 * every text-format ('D') value must be valid UTF-8. (#1033 review) The
 * field type UNKNOWN (18) is NOT in this list: it decodes like VARCHAR
 * (test 6).
 * The server always sends these as UTF-8, whatever char_varchar_encoding
 * says. Before the fix the library copied the bytes as they came, so a
 * caller got invalid UTF-8 with no error.
 *
 *   1. The decoder refuses invalid UTF-8 in each of these types under every
 *      char_varchar_encoding, and keeps valid UTF-8 unchanged.
 *   2. On the wire, a bad value fails the statement with SQLSTATE 22021 and
 *      names the column. The library reads the answer to ReadyForQuery
 *      first, so the next statement on the same connection works.
 *   3. A text-format row with invalid UTF-8 fails the same way, in
 *      smartwire_query() and in a stream.
 *   4. The decode error alone never fails the transaction. A server error
 *      that follows wins: its SQLSTATE comes first, and the transaction is
 *      failed.
 *   5. Rows that the caller never reads (smartwire_stream_close() before
 *      the end) never raise.
 *
 * Unity build (#include the .c) with a socketpair as the fake server, the
 * same pattern as char_encoding_948_test.c.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

#include <assert.h>
#include <string.h>
#include <sys/socket.h>

static int failures;

#define CHECK(cond, ...) do { \
        if (cond) { printf("ok   "); printf(__VA_ARGS__); printf("\n"); } \
        else { failures++; fprintf(stderr, "FAIL "); fprintf(stderr, __VA_ARGS__); \
               fprintf(stderr, "\n"); } } while (0)

/* ---- 1. the decoder ---------------------------------------------------- */

/* One varying field of the given type. */
static int decode(int type, int size, int enc, const char *val, nz_buf *b, nz_dbos *dout)
{
    unsigned char rec[128];
    size_t n = strlen(val);
    int32_t ft = type, fs = size, fo = 0, fp = 0, ff = 0;
    rec[0] = (unsigned char)((n + 2) & 0xFF); rec[1] = (unsigned char)((n + 2) >> 8);
    memcpy(rec + 2, val, n);
    nz_dbos d; memset(&d, 0, sizeof d);
    d.num_fields = 1; d.ftype = &ft; d.fsize = &fs; d.foffset = &fo; d.fphys = &fp; d.ffixed = &ff;
    d.cv_enc = enc;
    int rc = dbos_decode_field(&d, rec, n + 2, 0, b);
    if (dout) *dout = d;
    return rc;
}

static const struct { int type; const char *name; } NTYPES[] = {
    { T_NCHAR, "NCHAR" }, { T_NVARCHAR, "NVARCHAR" }, { T_JSON, "JSON" },
    { T_JSONB, "JSONB" }, { T_JSONPATH, "JSONPATH" },
};

static void decoder_tests(void)
{
    const int encs[] = { SW_ENC_LATIN9, SW_ENC_LATIN1, SW_ENC_UTF8 };
    for (size_t t = 0; t < sizeof NTYPES / sizeof NTYPES[0]; t++)
        for (size_t e = 0; e < 3; e++) {
            nz_buf b = {0};
            nz_dbos d;
            int rc = decode(NTYPES[t].type, 20, encs[e], "ab\xA4z", &b, &d);
            CHECK(rc == DBOS_NUTF8 && d.bad_off == 2 && d.bad_byte == 0xA4,
                  "%s enc %d: invalid UTF-8 refused (rc %d, offset %zu, byte 0x%02x)",
                  NTYPES[t].name, encs[e], rc, d.bad_off, d.bad_byte);
            free(b.p);
            b = (nz_buf){0};
            /* valid UTF-8 stays unchanged ('€uro Š ž œ Ÿ') */
            const char *ok = "\xE2\x82\xAC" "uro \xC5\xA0 \xC5\xBE \xC5\x93 \xC5\xB8";
            rc = decode(NTYPES[t].type, 11, encs[e], ok, &b, NULL);
            CHECK(rc == 0 && b.p && strncmp(b.p, ok, strlen(ok)) == 0,
                  "%s enc %d: valid UTF-8 unchanged [%s]", NTYPES[t].name, encs[e],
                  b.p ? b.p : "(null)");
            free(b.p);
        }
    /* every kind of bad sequence, on NVARCHAR */
    const struct { const char *v; size_t at; int byte; } bad[] = {
        { "x\xE2\x82", 1, 0xE2 },          /* cut short */
        { "\xC0\xAF", 0, 0xC0 },           /* overlong */
        { "\xED\xA0\x80", 0, 0xED },       /* surrogate */
        { "\xF4\x90\x80\x80", 0, 0xF4 },   /* above U+10FFFF */
        { "a\x80", 1, 0x80 },              /* lone continuation */
    };
    for (size_t k = 0; k < sizeof bad / sizeof bad[0]; k++) {
        nz_buf b = {0};
        nz_dbos d;
        int rc = decode(T_NVARCHAR, 20, SW_ENC_LATIN9, bad[k].v, &b, &d);
        CHECK(rc == DBOS_NUTF8 && d.bad_off == bad[k].at && d.bad_byte == bad[k].byte,
              "NVARCHAR bad sequence %zu refused (rc %d)", k, rc);
        free(b.p);
    }
}

/* ---- 2. the wire ------------------------------------------------------- */

static int g_fd;   /* server end of the current socketpair */

static void frame(char type, const void *body, size_t n)
{
    unsigned char hdr[9] = { (unsigned char)type, 0, 0, 0, 0,
        (unsigned char)(n >> 24), (unsigned char)(n >> 16),
        (unsigned char)(n >> 8), (unsigned char)n };
    assert(write(g_fd, hdr, 9) == 9);
    if (n) assert(write(g_fd, body, n) == (ssize_t)n);
}

static void put_be32(unsigned char *p, int32_t v)
{ p[0] = (unsigned char)(v >> 24); p[1] = (unsigned char)(v >> 16); p[2] = (unsigned char)(v >> 8); p[3] = (unsigned char)v; }

/* 'T' with one column called NAME and the given oid */
static void frame_T(int oid)
{
    unsigned char b[32] = {0, 1, 'N', 'A', 'M', 'E', 0};
    put_be32(b + 7, oid);
    frame('T', b, 7 + 11);
}

/* 'X' with one varying field of the given type at varying index 0 */
static void frame_X(int type)
{
    unsigned char b[72] = {0};
    put_be32(b + 24, 4); put_be32(b + 32, 1);
    put_be32(b + 36, type); put_be32(b + 40, 20); put_be32(b + 48, 0);
    frame('X', b, sizeof b);
}

/* 'Y' with the bytes v */
static void frame_Y(const char *v)
{
    unsigned char y[64];
    size_t n = strlen(v);
    put_be32(y, (int32_t)(6 + n));
    memset(y + 4, 0, 4);                                 /* record header */
    y[8] = (unsigned char)((n + 2) & 0xFF); y[9] = (unsigned char)((n + 2) >> 8);
    memcpy(y + 10, v, n);
    frame('Y', y, 10 + n);
}

/* 'D' with one text value v */
static void frame_D(const char *v)
{
    unsigned char d[64];
    size_t n = strlen(v);
    d[0] = 0x80;
    put_be32(d + 1, (int32_t)(n + 4));
    memcpy(d + 5, v, n);
    frame('D', d, 5 + n);
}

static void frame_C(const char *tag) { frame('C', tag, strlen(tag) + 1); }
static const unsigned char Z0[1];

static void answer_select1(void)
{
    unsigned char t[] = {0, 1, 'O', 'N', 'E', 0, 0, 0, 0, 23, 0, 4, 0, 0, 0, 0, 0};
    frame('T', t, sizeof t);
    frame_D("1");
    frame_C("SELECT 1");
    frame('Z', Z0, 0);
}

static smartwire_conn C;

static void begin(int enc)
{
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    dbos_free(&C.dbos);
    memset(&C, 0, sizeof C);
    C.fd = sv[0];
    C.cv_enc = enc;
    g_fd = sv[1];
}

static void end(void) { close(g_fd); if (C.fd >= 0) close(C.fd); C.fd = -1; }

static void expect_select1(const char *what)
{
    smartwire_result *r = smartwire_query(&C, "SELECT 1");
    CHECK(r && smartwire_nrows(r) == 1 && strcmp(smartwire_value(r, 0, 0), "1") == 0,
          "%s: SELECT 1 after the error = [%s]", what, r ? smartwire_value(r, 0, 0) : C.err);
    smartwire_result_free(r);
}

/* A dbos answer: two rows of one column of the given type; row 1 is bad. */
static void answer_dbos_bad(int type, int oid)
{
    frame_T(oid);
    frame_X(type);
    frame_Y("ok");
    frame_Y("x\xA4" "y");
    frame_Y("ok2");
    frame_C("SELECT 3");
    frame('Z', Z0, 0);
}

static void wire_dbos(int type, int oid, const char *tname)
{
    begin(SW_ENC_LATIN9);
    answer_dbos_bad(type, oid);
    answer_select1();
    smartwire_result *r = smartwire_query(&C, "SELECT NAME FROM T");
    CHECK(!r, "wire %s: invalid UTF-8 fails the statement", tname);
    smartwire_result_free(r);
    CHECK(strstr(C.err, "(SQLSTATE 22021)") && strstr(C.err, "column 1 (NAME)") &&
          strstr(C.err, tname) && strstr(C.err, "0xa4") && !strstr(C.err, "char_varchar_encoding"),
          "wire %s: error names the column and the type: %s", tname, C.err);
    CHECK(strcmp(smartwire_sqlstate(&C), "22021") == 0,
          "wire %s: SQLSTATE 22021 (got [%s])", tname, smartwire_sqlstate(&C));
    CHECK(!C.closed && C.fd >= 0, "wire %s: the connection stays open", tname);
    expect_select1(tname);
    end();
}

static void wire_tests(void)
{
    wire_dbos(T_NVARCHAR, 2530, "NVARCHAR");
    wire_dbos(T_NCHAR, 2522, "NCHAR");
    wire_dbos(T_JSON, 114, "JSON");
    wire_dbos(T_JSONB, 3802, "JSONB");
    wire_dbos(T_JSONPATH, 4072, "JSONPATH");

    /* NVARCHAR valid: unchanged, also under utf8 */
    begin(SW_ENC_UTF8);
    frame_T(2530); frame_X(T_NVARCHAR);
    frame_Y("caf\xC3\xA9 \xC5\xBC \xE2\x82\xAC");
    frame_C("SELECT 1"); frame('Z', Z0, 0);
    smartwire_result *r = smartwire_query(&C, "SELECT NAME FROM T");
    CHECK(r && strcmp(smartwire_value(r, 0, 0), "caf\xC3\xA9 \xC5\xBC \xE2\x82\xAC") == 0,
          "wire NVARCHAR valid = [%s]", r ? smartwire_value(r, 0, 0) : C.err);
    smartwire_result_free(r);
    end();

    /* 3. text-format row ('D'), smartwire_query() */
    begin(SW_ENC_LATIN9);
    frame_T(1043);
    frame_D("good");
    frame_D("\xFF" "bad");
    frame_C("SELECT 2"); frame('Z', Z0, 0);
    answer_select1();
    r = smartwire_query(&C, "SELECT 'x'");
    CHECK(!r && strstr(C.err, "(SQLSTATE 22021)") && strstr(C.err, "column 1 (NAME)") &&
          strstr(C.err, "text") && strstr(C.err, "0xff"),
          "text row: invalid UTF-8 fails with the column: %s", C.err);
    smartwire_result_free(r);
    CHECK(strcmp(smartwire_sqlstate(&C), "22021") == 0, "text row: SQLSTATE 22021");
    CHECK(!C.closed, "text row: the connection stays open");
    expect_select1("text row");
    end();

    /* text row, valid: unchanged */
    begin(SW_ENC_LATIN9);
    frame_T(1043);
    frame_D("\xE2\x82\xAC" "uro \xC5\xA0 \xC5\xBE \xC5\x93 \xC5\xB8");
    frame_C("SELECT 1"); frame('Z', Z0, 0);
    r = smartwire_query(&C, "SELECT 'x'");
    CHECK(r && strcmp(smartwire_value(r, 0, 0),
                      "\xE2\x82\xAC" "uro \xC5\xA0 \xC5\xBE \xC5\x93 \xC5\xB8") == 0,
          "text row valid = [%s]", r ? smartwire_value(r, 0, 0) : C.err);
    smartwire_result_free(r);
    end();

    /* 3b. text row in a stream: row 1 comes back, then the error */
    begin(SW_ENC_LATIN9);
    frame_T(1043);
    frame_D("good");
    frame_D("\xFF" "bad");
    frame_D("never");
    frame_C("SELECT 3"); frame('Z', Z0, 0);
    answer_select1();
    smartwire_stream *s = smartwire_stream_open(&C, "SELECT 'x'");
    CHECK(s != NULL, "stream text row: open");
    if (s) {
        const smartwire_result *row = smartwire_stream_result(s);
        int rc1 = smartwire_stream_next(s);
        CHECK(rc1 == 1 && strcmp(smartwire_value(row, 0, 0), "good") == 0,
              "stream text row: row 1 is read (rc %d)", rc1);
        int rc2 = smartwire_stream_next(s);
        CHECK(rc2 == -1 && strstr(smartwire_stream_error(s), "(SQLSTATE 22021)"),
              "stream text row: row 2 fails: %s", smartwire_stream_error(s));
        CHECK(smartwire_stream_next(s) == -1, "stream text row: no row after the error");
        smartwire_stream_close(s);
    }
    expect_select1("stream text row");
    end();

    /* 3c. NVARCHAR in a stream */
    begin(SW_ENC_LATIN9);
    answer_dbos_bad(T_NVARCHAR, 2530);
    answer_select1();
    s = smartwire_stream_open(&C, "SELECT NAME FROM T");
    if (s) {
        int rc1 = smartwire_stream_next(s);
        int rc2 = smartwire_stream_next(s);
        CHECK(rc1 == 1 && rc2 == -1 && strstr(smartwire_stream_error(s), "NVARCHAR"),
              "stream NVARCHAR: row 1, then the error (%d %d): %s", rc1, rc2,
              smartwire_stream_error(s));
        smartwire_stream_close(s);
    } else CHECK(0, "stream NVARCHAR: open: %s", C.err);
    expect_select1("stream NVARCHAR");
    end();

    /* 4. In a transaction: the decode error alone does not fail it. */
    begin(SW_ENC_LATIN9);
    C.in_tx = 1;
    answer_dbos_bad(T_NVARCHAR, 2530);
    r = smartwire_query(&C, "SELECT NAME FROM T");
    CHECK(!r && C.in_tx == 1 && C.tx_failed == 0 &&
          smartwire_transaction_status(&C) == SMARTWIRE_TX_ACTIVE,
          "tx: a decode error alone leaves the transaction active (status %d)",
          smartwire_transaction_status(&C));
    end();

    /* 4b. A server error after the decode error wins. */
    begin(SW_ENC_LATIN9);
    C.in_tx = 1;
    frame_T(2530); frame_X(T_NVARCHAR); frame_Y("\xA4");
    { const char *e = "ERROR:  Divide by 0\n"; frame('E', e, strlen(e) + 1); }
    frame('Z', Z0, 0);
    r = smartwire_query(&C, "SELECT NAME, 1/0 FROM T");
    CHECK(!r && strncmp(C.err, "ERROR:  Divide by 0", 19) == 0 &&
          strstr(C.err, "; also: invalid character data (SQLSTATE 22021)"),
          "tx + server error: server text first: %s", C.err);
    CHECK(strcmp(smartwire_sqlstate(&C), "22012") == 0 && C.tx_failed == 1,
          "tx + server error: SQLSTATE 22012 and the transaction is failed ([%s], %d)",
          smartwire_sqlstate(&C), C.tx_failed);
    end();

    /* 4c. The same for a text row. */
    begin(SW_ENC_LATIN9);
    C.in_tx = 1;
    frame_T(1043); frame_D("\xFF");
    { const char *e = "ERROR:  Divide by 0\n"; frame('E', e, strlen(e) + 1); }
    frame('Z', Z0, 0);
    r = smartwire_query(&C, "SELECT 'x', 1/0");
    CHECK(!r && strcmp(smartwire_sqlstate(&C), "22012") == 0 && C.tx_failed == 1 &&
          strstr(C.err, "; also: invalid character data (SQLSTATE 22021)"),
          "tx + server error, text row: %s", C.err);
    end();

    /* 5. A stream closed before the bad row never raises. */
    begin(SW_ENC_LATIN9);
    answer_dbos_bad(T_NVARCHAR, 2530);
    answer_select1();
    s = smartwire_stream_open(&C, "SELECT NAME FROM T");
    if (s) {
        int rc1 = smartwire_stream_next(s);
        int crc = smartwire_stream_close(s);
        CHECK(rc1 == 1 && crc == 0 && C.err[0] == 0,
              "stream close before the bad row: no error (next %d, close %d, err [%s])",
              rc1, crc, C.err);
    } else CHECK(0, "stream close: open: %s", C.err);
    expect_select1("stream close");
    end();
}

/* ---- 6. an untyped literal (type 18) ------------------------------------ */

/* (#1033 review) Measured 2026-12-11 on NPS 7.2 and NPS 11.2 (a LATIN9
 * database): SELECT 'caf\u00e9' AS X FROM <table> comes back with the
 * type OID 705 (unknown), field type 16 and the bytes 63 61 66 E9, and
 * '\u20acuro' as A4 75 72 6F: the database encoding, as for VARCHAR. No
 * query gave field type 18, so it follows the only evidence for the
 * unknown type and decodes through char_varchar_encoding, as in the
 * Python driver. The strict UTF-8 check of #1005 refused it. */
static void untyped_tests(void)
{
    nz_buf b = {0};
    nz_dbos d;
    int rc = decode(T_UNKNOWN, 10, SW_ENC_LATIN9, "caf\xE9", &b, &d);
    CHECK(rc == 0 && b.p && strncmp(b.p, "caf\xC3\xA9", b.len) == 0 && b.len == 5,
          "type 18, latin9: 63 61 66 E9 is 'caf\u00e9' (rc %d)", rc);
    free(b.p); b = (nz_buf){0};
    rc = decode(T_UNKNOWN, 10, SW_ENC_LATIN9, "\xA4uro", &b, &d);
    CHECK(rc == 0 && b.p && b.len == 6 && strncmp(b.p, "\xE2\x82\xACuro", 6) == 0,
          "type 18, latin9: A4 is the euro sign (rc %d)", rc);
    free(b.p); b = (nz_buf){0};
    rc = decode(T_UNKNOWN, 10, SW_ENC_LATIN1, "\xA4", &b, &d);
    CHECK(rc == 0 && b.p && b.len == 2 && strncmp(b.p, "\xC2\xA4", 2) == 0,
          "type 18, latin1: A4 is the currency sign (rc %d)", rc);
    free(b.p); b = (nz_buf){0};
    rc = decode(T_UNKNOWN, 10, SW_ENC_UTF8, "caf\xE9", &b, &d);
    CHECK(rc == DBOS_ENC && d.bad_off == 3 && d.bad_byte == 0xE9,
          "type 18, utf8: E9 is refused as for VARCHAR (rc %d)", rc);
    free(b.p); b = (nz_buf){0};
    rc = decode(T_UNKNOWN, 10, SW_ENC_UTF8, "caf\xC3\xA9", &b, &d);
    CHECK(rc == 0 && b.len == 5, "type 18, utf8: valid UTF-8 unchanged (rc %d)", rc);
    free(b.p);
}

int main(void)
{
    decoder_tests();
    wire_tests();
    untyped_tests();
    if (failures) { fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    printf("utf8_strict_1005_test: all passed\n");
    return 0;
}
