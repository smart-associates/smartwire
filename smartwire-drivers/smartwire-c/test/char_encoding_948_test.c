/*
 * Regression test for #948 (part 3): the connect option char_varchar_encoding
 * selects how the library decodes CHAR, VARCHAR and VARFIXEDCHAR bytes.
 *
 *   1. The parser accepts the spellings of the Python driver, case-blind,
 *      and refuses every other value.
 *   2. smartwire_connect_opts2() refuses an unknown value BEFORE any network
 *      I/O, and reads the field only when opts_size covers it.
 *   3. The decoder gives LATIN9, LATIN1 or UTF-8 text; NCHAR and NVARCHAR
 *      stay UTF-8.
 *   4. Under utf8, bytes that are not valid UTF-8 fail the statement with an
 *      error that names the column. The library reads the answer to its end
 *      first, so the next statement on the same connection works.
 *
 * Unity build (#include the .c) with a socketpair as the fake server, the
 * same pattern as decoder_bounds_test.c.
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

/* ---- 1. the parser ------------------------------------------------------ */

static void parse_ok(const char *v, int want)
{
    int got = -1;
    char err[256] = "";
    int rc = sw_cv_enc_parse(v, &got, err, sizeof err);
    CHECK(rc == 0 && got == want, "parse [%s] -> %d (want %d) %s", v ? v : "NULL", got, want, err);
}

static void parse_bad(const char *v)
{
    int got = -1;
    char err[256] = "";
    int rc = sw_cv_enc_parse(v, &got, err, sizeof err);
    CHECK(rc != 0 && strstr(err, "char_varchar_encoding") && strstr(err, "latin9"),
          "parse [%s] refused: %s", v, err);
}

/* ---- 2. connect -------------------------------------------------------- */

static void connect_case(const char *enc, size_t size, const char *needle, const char *absent)
{
    smartwire_opts o;
    memset(&o, 0, sizeof o);
    /* Port 1 on the loopback refuses at once: an error that names the
     * connect step proves that the option check let the call through. */
    o.host = "127.0.0.1"; o.port = 1; o.database = "D"; o.user = "U"; o.password = "P";
    o.char_varchar_encoding = enc;
    char err[512] = "";
    smartwire_conn *c = smartwire_connect_opts2(&o, size, 0, err, sizeof err);
    if (c) smartwire_close(c);
    CHECK(!c && strstr(err, needle) && (!absent || !strstr(err, absent)),
          "connect enc=[%s] size=%zu: [%s] has [%s]%s%s", enc ? enc : "NULL", size, err, needle,
          absent ? ", lacks " : "", absent ? absent : "");
}

/* ---- 3. the decoder ---------------------------------------------------- */

/* One varying field (VARCHAR, VARFIXEDCHAR, NVARCHAR) or one fixed CHAR. */
static int decode(int type, int size, int enc, const unsigned char *val, size_t n,
                  nz_buf *b, nz_dbos *dout)
{
    unsigned char rec[128];
    int32_t ft = type, fs = size, fo = 0, fp = 0, ff = type == T_CHAR;
    size_t rlen;
    if (type == T_CHAR) { memcpy(rec, val, n); rlen = n; }
    else {
        rec[0] = (unsigned char)((n + 2) & 0xFF); rec[1] = (unsigned char)((n + 2) >> 8);
        memcpy(rec + 2, val, n);
        rlen = n + 2;
    }
    nz_dbos d; memset(&d, 0, sizeof d);
    d.num_fields = 1; d.ftype = &ft; d.fsize = &fs; d.foffset = &fo; d.fphys = &fp; d.ffixed = &ff;
    d.cv_enc = enc;
    int rc = dbos_decode_field(&d, rec, rlen, 0, b);
    if (dout) *dout = d;
    return rc;
}

static void dec_ok(const char *what, int type, int size, int enc,
                   const char *val, const char *want)
{
    nz_buf b = {0};
    int rc = decode(type, size, enc, (const unsigned char *)val, strlen(val), &b, NULL);
    const char *got = rc == 0 ? (b.p ? b.p : "") : "(error)";
    CHECK(rc == 0 && strcmp(got, want) == 0, "%s -> [%s] want [%s]", what, got, want);
    free(b.p);
}

static void dec_bad(const char *what, int type, int size, const char *val,
                    size_t at, int byte)
{
    nz_buf b = {0};
    nz_dbos d;
    int rc = decode(type, size, SW_ENC_UTF8, (const unsigned char *)val, strlen(val), &b, &d);
    CHECK(rc == DBOS_ENC && d.bad_off == at && d.bad_byte == byte,
          "%s refused under utf8 (rc %d, offset %zu byte 0x%02x)", what, rc, d.bad_off, d.bad_byte);
    free(b.p);
}

/* ---- 4. the wire ------------------------------------------------------- */

static int g_fd;   /* server end of the current socketpair */

static void frame(char type, const void *body, size_t n)
{
    unsigned char hdr[9] = { (unsigned char)type, 0, 0, 0, 0,
        (unsigned char)(n >> 24), (unsigned char)(n >> 16),
        (unsigned char)(n >> 8), (unsigned char)n };
    assert(write(g_fd, hdr, 9) == 9);
    if (n) assert(write(g_fd, body, n) == (ssize_t)n);
}

/* 'T' with one column called NAME */
static void frame_T_name(void)
{
    unsigned char b[32] = {0, 1, 'N', 'A', 'M', 'E', 0};
    b[7 + 3] = 25;                                       /* oid 25 + 7 bytes */
    frame('T', b, 7 + 11);
}

static void put_be32(unsigned char *p, int32_t v)
{ p[0] = (unsigned char)(v >> 24); p[1] = (unsigned char)(v >> 16); p[2] = (unsigned char)(v >> 8); p[3] = (unsigned char)v; }

/* 'X' with one VARCHAR(20) fixed at offset 4 */
static void frame_X_varchar(void)
{
    unsigned char b[72] = {0};
    put_be32(b + 24, 4); put_be32(b + 32, 1);
    put_be32(b + 36, T_VARCHAR); put_be32(b + 40, 20); put_be32(b + 48, 4);
    put_be32(b + 64, 1);
    frame('X', b, sizeof b);
}

/* 'Y' with the VARCHAR bytes v */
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

static void frame_C(const char *tag) { frame('C', tag, strlen(tag) + 1); }
static const unsigned char Z0[1];

/* The answer to "SELECT 1": T D C Z. */
static void answer_select1(void)
{
    unsigned char t[] = {0, 1, 'O', 'N', 'E', 0, 0, 0, 0, 23, 0, 4, 0, 0, 0, 0, 0};
    frame('T', t, sizeof t);
    unsigned char d[] = {0x80, 0, 0, 0, 5, '1'};
    frame('D', d, sizeof d);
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

/* Two rows: the first is invalid under utf8, the second is valid. */
static void answer_bad_rows(void)
{
    frame_T_name();
    frame_X_varchar();
    frame_Y("\xA4uro");                  /* LATIN9 euro: not UTF-8 */
    frame_Y("ok");
    frame_C("SELECT 2");
    frame('Z', Z0, 0);
}

/* (review) 'T' with columns A and B */
static void frame_T2(void)
{
    unsigned char b[64] = {0, 2, 'A', 0};
    size_t o = 4; o += 11;
    b[o++] = 'B'; b[o++] = 0; o += 11;
    frame('T', b, o);
}

/* (review) 'X' with two VARCHAR(20) fields at offsets 4 and 26 */
static void frame_X2(void)
{
    unsigned char b[108] = {0};
    put_be32(b + 24, 48); put_be32(b + 32, 2);
    put_be32(b + 36, T_VARCHAR); put_be32(b + 40, 20); put_be32(b + 48, 4); put_be32(b + 64, 1);
    put_be32(b + 72, T_VARCHAR); put_be32(b + 76, 20); put_be32(b + 84, 26); put_be32(b + 100, 1);
    frame('X', b, sizeof b);
}

static void frame_Y2(const char *a, const char *v)
{
    unsigned char y[80] = {0};
    size_t na = strlen(a), nb = strlen(v);
    put_be32(y, 52);
    y[8] = (unsigned char)(na + 2); memcpy(y + 10, a, na);
    y[30] = (unsigned char)(nb + 2); memcpy(y + 32, v, nb);
    frame('Y', y, 56);
}

static void wire_tests(void)
{
    /* latin9 (the default, cv_enc 0) decodes the bytes: the control case. */
    begin(SW_ENC_LATIN9);
    answer_bad_rows();
    smartwire_result *r = smartwire_query(&C, "SELECT NAME FROM T");
    CHECK(r && smartwire_nrows(r) == 2 && strcmp(smartwire_value(r, 0, 0), "\xE2\x82\xACuro") == 0,
          "wire latin9: row 1 = [%s]", r ? smartwire_value(r, 0, 0) : C.err);
    smartwire_result_free(r);
    end();

    /* utf8: the statement fails with the column, and the connection stays
     * in step: SELECT 1 on the same connection reads its own answer. */
    begin(SW_ENC_UTF8);
    answer_bad_rows();
    answer_select1();
    r = smartwire_query(&C, "SELECT NAME FROM T");
    CHECK(!r, "wire utf8: invalid bytes fail the statement");
    smartwire_result_free(r);
    CHECK(strstr(C.err, "column 1 (NAME)") && strstr(C.err, "0xa4") &&
          strstr(C.err, "char_varchar_encoding"),
          "wire utf8: error names the column: %s", C.err);
    CHECK(strcmp(smartwire_sqlstate(&C), "22021") == 0,
          "wire utf8: SQLSTATE 22021 (got [%s])", smartwire_sqlstate(&C));
    CHECK(!C.closed && C.fd >= 0, "wire utf8: the connection stays open");
    r = smartwire_query(&C, "SELECT 1");
    CHECK(r && smartwire_nrows(r) == 1 && strcmp(smartwire_value(r, 0, 0), "1") == 0,
          "wire utf8: SELECT 1 after the error = [%s]", r ? smartwire_value(r, 0, 0) : C.err);
    smartwire_result_free(r);
    end();

    /* utf8 in a stream: the error comes at the bad row, the stream reads the
     * answer to its end, and the connection stays in step. */
    begin(SW_ENC_UTF8);
    answer_bad_rows();
    answer_select1();
    smartwire_stream *s = smartwire_stream_open(&C, "SELECT NAME FROM T");
    CHECK(s != NULL, "stream utf8: open (%s)", s ? "" : C.err);
    if (s) {
        int rc = smartwire_stream_next(s);
        CHECK(rc == -1 && strstr(smartwire_stream_error(s), "column 1 (NAME)"),
              "stream utf8: next = %d: %s", rc, smartwire_stream_error(s));
        smartwire_stream_close(s);
    }
    r = smartwire_query(&C, "SELECT 1");
    CHECK(r && strcmp(smartwire_value(r, 0, 0), "1") == 0,
          "stream utf8: SELECT 1 after the error = [%s]", r ? smartwire_value(r, 0, 0) : C.err);
    smartwire_result_free(r);
    end();

    /* utf8, a bad value in column 2 of statement 1 of 2: the error names
     * column 2, no later result is kept, and the connection is in step. */
    begin(SW_ENC_UTF8);
    frame_T2(); frame_X2();
    frame_Y2("good", "\xA4x");
    frame_C("SELECT 1");
    frame_T_name(); frame_X_varchar(); frame_Y("fine"); frame_C("SELECT 1");
    frame('Z', Z0, 0);
    answer_select1();
    r = smartwire_query_multi(&C, "SELECT A, B FROM T; SELECT NAME FROM T");
    CHECK(!r && strstr(C.err, "column 2 (B)"), "multi utf8: fails and names column 2: %s", C.err);
    CHECK(smartwire_next_result(&C) == NULL, "multi utf8: no later result is kept");
    r = smartwire_query(&C, "SELECT 1");
    CHECK(r && strcmp(smartwire_value(r, 0, 0), "1") == 0,
          "multi utf8: SELECT 1 after the error = [%s]", r ? smartwire_value(r, 0, 0) : C.err);
    smartwire_result_free(r);
    end();

    /* (review) utf8, a bad value, then a server error in a transaction. The
     * server error is the real state: its text and SQLSTATE come first,
     * the decode error follows, and the transaction is failed. */
    begin(SW_ENC_UTF8);
    C.in_tx = 1;
    frame_T_name(); frame_X_varchar(); frame_Y("\xA4");
    { const char *e = "ERROR:  Divide by 0\n"; frame('E', e, strlen(e) + 1); }
    frame('Z', Z0, 0);
    r = smartwire_query(&C, "SELECT NAME, 1/0 FROM T");
    CHECK(!r, "E after utf8 error: the statement fails");
    smartwire_result_free(r);
    CHECK(strncmp(C.err, "ERROR:  Divide by 0", 19) == 0 &&
          strstr(C.err, "; also: invalid character data (SQLSTATE 22021): column 1 (NAME)"),
          "E after utf8 error: server text first, decode error kept: %s", C.err);
    CHECK(strcmp(smartwire_sqlstate(&C), "22012") == 0,
          "E after utf8 error: SQLSTATE is the server's 22012 (got [%s])", smartwire_sqlstate(&C));
    CHECK(C.tx_failed == 1, "E after utf8 error: the transaction is failed");
    end();

    /* utf8 with valid UTF-8 bytes: the text comes back unchanged. */
    begin(SW_ENC_UTF8);
    frame_T_name();
    frame_X_varchar();
    frame_Y("caf\xC3\xA9 \xC5\xBC \xE2\x82\xAC");
    frame_C("SELECT 1");
    frame('Z', Z0, 0);
    r = smartwire_query(&C, "SELECT NAME FROM T");
    CHECK(r && strcmp(smartwire_value(r, 0, 0), "caf\xC3\xA9 \xC5\xBC \xE2\x82\xAC") == 0,
          "wire utf8: valid bytes = [%s]", r ? smartwire_value(r, 0, 0) : C.err);
    smartwire_result_free(r);
    end();
}

int main(void)
{
    /* 1. the parser */
    parse_ok(NULL, SW_ENC_LATIN9);
    parse_ok("latin9", SW_ENC_LATIN9);
    parse_ok("latin-9", SW_ENC_LATIN9);
    parse_ok("iso-8859-15", SW_ENC_LATIN9);
    parse_ok("LATIN9", SW_ENC_LATIN9);
    parse_ok("latin1", SW_ENC_LATIN1);
    parse_ok("latin", SW_ENC_LATIN1);
    parse_ok("ISO-8859-1", SW_ENC_LATIN1);
    parse_ok("utf8", SW_ENC_UTF8);
    parse_ok("UTF-8", SW_ENC_UTF8);
    parse_bad("");
    parse_bad("utf16");
    parse_bad("latin15");
    parse_bad("utf8 ");

    /* 1b. (review) the option match is ASCII-only and case-blind */
    CHECK(sw_ascii_ieq("ISO-8859-1", "iso-8859-1") && sw_ascii_ieq("Utf-8", "utf-8") &&
          !sw_ascii_ieq("utf8", "utf-8") && !sw_ascii_ieq("latin1", "latin") &&
          !sw_ascii_ieq("\xC4\xB0SO-8859-1", "iso-8859-1"),
          "ASCII case-blind compare");

    /* 1c. (review) the column name in an error is cut on a character
     * boundary: 'é' is 2 bytes, so a cut at 4 bytes keeps "ab" + 'é'
     * only when it fits whole. */
    {
        char out[5];
        sw_utf8_cut(out, sizeof out, "abc\xC3\xA9x");        /* room for 4 bytes */
        CHECK(strcmp(out, "abc") == 0, "cut before a 2-byte character: [%s]", out);
        sw_utf8_cut(out, sizeof out, "ab\xC3\xA9x");
        CHECK(strcmp(out, "ab\xC3\xA9") == 0, "cut after a whole character: [%s]", out);
        sw_utf8_cut(out, sizeof out, "a\xE2\x82\xACz");
        CHECK(strcmp(out, "a\xE2\x82\xAC") == 0, "a 3-byte character that fits: [%s]", out);
        sw_utf8_cut(out, sizeof out, "ab\xE2\x82\xAC");
        CHECK(strcmp(out, "ab") == 0, "a 3-byte character that does not fit: [%s]", out);
        sw_utf8_cut(out, sizeof out, "ab");
        CHECK(strcmp(out, "ab") == 0, "a short name stays whole: [%s]", out);
    }

    /* 2. connect */
    size_t full = sizeof(smartwire_opts);
    size_t old = offsetof(smartwire_opts, char_varchar_encoding);
    connect_case("utf16", full, "char_varchar_encoding", "connect 127.0.0.1");
    connect_case("utf16", full, "no connection was opened", NULL);
    connect_case("UTF-8", full, "connect 127.0.0.1:1", "char_varchar_encoding");
    /* A caller built against the 0.2.10 header has no such field: the
     * library must never read it, so the bytes there do not count. */
    connect_case("utf16", old, "connect 127.0.0.1:1", "char_varchar_encoding");
    /* A size that ends inside the field: the library must not read a part
     * of a pointer. */
    connect_case("utf16", old + 1, "connect 127.0.0.1:1", "char_varchar_encoding");
    connect_case("utf16", old + sizeof(char *) - 1, "connect 127.0.0.1:1", "char_varchar_encoding");

    /* 3. the decoder: the issue's sample, LATIN9 bytes A4 A6 B8 BD BE */
    const char *l9 = "\xA4uro \xA6 \xB8 \xBD \xBE";
    dec_ok("VARCHAR latin9", T_VARCHAR, 20, SW_ENC_LATIN9, l9,
           "\xE2\x82\xACuro \xC5\xA0 \xC5\xBE \xC5\x93 \xC5\xB8");          /* €uro Š ž œ Ÿ */
    dec_ok("VARCHAR latin1", T_VARCHAR, 20, SW_ENC_LATIN1, l9,
           "\xC2\xA4uro \xC2\xA6 \xC2\xB8 \xC2\xBD \xC2\xBE");              /* ¤uro ¦ ¸ ½ ¾ */
    dec_ok("CHAR(5) latin1", T_CHAR, 5, SW_ENC_LATIN1, "\xA4" "a   ", "\xC2\xA4" "a   ");
    dec_ok("CHAR(5) latin9", T_CHAR, 5, SW_ENC_LATIN9, "\xA4" "a   ", "\xE2\x82\xAC" "a   ");
    dec_ok("VARFIXEDCHAR(4) latin1", T_VARFIXEDCHAR, 4, SW_ENC_LATIN1, "\xBE", "\xC2\xBE   ");
    dec_ok("VARCHAR utf8", T_VARCHAR, 20, SW_ENC_UTF8, "caf\xC3\xA9 \xF0\x9F\x98\x80",
           "caf\xC3\xA9 \xF0\x9F\x98\x80");
    dec_ok("CHAR(6) utf8", T_CHAR, 6, SW_ENC_UTF8, "\xE2\x82\xAC   ", "\xE2\x82\xAC   ");
    dec_ok("VARFIXEDCHAR(4) utf8", T_VARFIXEDCHAR, 4, SW_ENC_UTF8, "ab", "ab  ");
    dec_ok("VARCHAR utf8 empty", T_VARCHAR, 20, SW_ENC_UTF8, "", "");
    /* NVARCHAR is UTF-8 under every setting */
    dec_ok("NVARCHAR latin1", T_NVARCHAR, 20, SW_ENC_LATIN1, "\xE2\x82\xAC", "\xE2\x82\xAC");
    dec_ok("NVARCHAR latin9", T_NVARCHAR, 20, SW_ENC_LATIN9, "\xE2\x82\xAC", "\xE2\x82\xAC");

    /* 3b. utf8 refuses every kind of invalid sequence */
    dec_bad("LATIN9 euro byte", T_VARCHAR, 20, "\xA4uro", 0, 0xA4);
    dec_bad("bad byte after text", T_VARCHAR, 20, "ab\xFF", 2, 0xFF);
    dec_bad("truncated sequence", T_VARCHAR, 20, "x\xE2\x82", 1, 0xE2);
    dec_bad("overlong slash", T_VARCHAR, 20, "\xC0\xAF", 0, 0xC0);
    dec_bad("overlong 3-byte", T_VARCHAR, 20, "\xE0\x80\xAF", 0, 0xE0);
    dec_bad("surrogate", T_VARCHAR, 20, "\xED\xA0\x80", 0, 0xED);
    dec_bad("above U+10FFFF", T_VARCHAR, 20, "\xF4\x90\x80\x80", 0, 0xF4);
    dec_bad("lone continuation", T_VARCHAR, 20, "a\x80", 1, 0x80);
    dec_bad("CHAR fixed", T_CHAR, 4, "\xBD   ", 0, 0xBD);
    dec_bad("VARFIXEDCHAR", T_VARFIXEDCHAR, 4, "\xBE", 0, 0xBE);

    /* 4. the wire */
    wire_tests();

    if (failures) { fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    printf("char_encoding_948_test: all passed\n");
    return 0;
}
