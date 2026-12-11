/*
 * Regression test for #1063 (docs/session-settings.md 9.11): JSON, JSONB and
 * JSONPATH values have no fixed wire encoding on NPS 11.2. The server sends
 * LATIN9 bytes when every character exists in LATIN9, and else the UTF-8
 * bytes of the whole value.
 *   1. auto (the default): valid UTF-8 is UTF-8; every other value is
 *      LATIN9. Never SQLSTATE 22021.
 *   2. json_encoding = utf8: bytes that are not valid UTF-8 fail the
 *      statement with 22021; the connection stays open, and an open
 *      transaction is NOT failed (the decode-error rule).
 *   3. json_encoding = latin9: always LATIN9.
 *   4. The same rule on the table path ('Y', dbos types 30, 31, 32) and on
 *      the text-row path ('D', OIDs 2652, 2653, 2654; measured on NPS 11.2).
 *   5. NVARCHAR stays strict UTF-8.
 *   6. An unknown option value fails the connect before any network I/O; a
 *      caller struct that ends before the field gets auto.
 *
 * Unity build (#include the .c) with a socketpair as the fake server.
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
static int g_json;    /* SW_JSON_* of the next begin() */

static void begin(int enc)
{
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    dbos_free(&C.dbos);
    memset(&C, 0, sizeof C);
    C.fd = sv[0];
    C.cv_enc = enc;
    C.json_enc = g_json;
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


/* The bytes that NPS 11.2 sends (issue #1063). */
static const char *L9_WIRE  = "{\"a\":\"\xE9\xA4\"}";                    /* é € in LATIN9 */
static const char *L9_TEXT  = "{\"a\":\"\xC3\xA9\xE2\x82\xAC\"}";        /* the same text in UTF-8 */
static const char *U8_WIRE  = "{\"a\":\"\xC3\xA9\xE2\x82\xAC\xC5\xBC\"}"; /* é € ż in UTF-8 */
/* U8_WIRE read as LATIN9: each byte is one character */
static const char *U8_AS_L9 = "{\"a\":\"\xC3\x83\xC2\xA9\xC3\xA2\xC2\x82\xC2\xAC\xC3\x85\xC5\x92\"}";

static const struct { int type, oid; const char *name; } JT[] = {
    { T_JSON, 2652, "JSON" }, { T_JSONB, 2653, "JSONB" }, { T_JSONPATH, 2654, "JSONPATH" },
};
static const char *ENC_NAME[] = { "auto", "utf8", "latin9" };

/* One value on the table path (dbos = 1) or the text-row path (dbos = 0).
 * Returns the value (static buffer), or NULL with C.err. */
static const char *one(int json_enc, int k, int dbos, const char *wire)
{
    static char out[256];
    g_json = json_enc;
    begin(SW_ENC_LATIN9);
    frame_T(JT[k].oid);
    if (dbos) { frame_X(JT[k].type); frame_Y(wire); }
    else frame_D(wire);
    frame_C("SELECT 1");
    frame('Z', Z0, 0);
    answer_select1();
    smartwire_result *r = smartwire_query(&C, dbos ? "SELECT NAME FROM T" : "SELECT x");
    const char *v = NULL;
    if (r && smartwire_nrows(r) == 1 && smartwire_value(r, 0, 0)) {
        snprintf(out, sizeof out, "%s", smartwire_value(r, 0, 0));
        v = out;
    }
    smartwire_result_free(r);
    return v;
}

static void rule_tests(void)
{
    for (int k = 0; k < 3; k++)
        for (int dbos = 1; dbos >= 0; dbos--) {
            const char *path = dbos ? "table" : "text row";
            const char *v = one(SW_JSON_AUTO, k, dbos, L9_WIRE);
            CHECK(v && strcmp(v, L9_TEXT) == 0, "%s %s auto: LATIN9 bytes decode as LATIN9 [%s]",
                  JT[k].name, path, v ? v : C.err);
            expect_select1("auto LATIN9"); end();
            v = one(SW_JSON_AUTO, k, dbos, U8_WIRE);
            CHECK(v && strcmp(v, U8_WIRE) == 0, "%s %s auto: UTF-8 bytes stay UTF-8 [%s]",
                  JT[k].name, path, v ? v : C.err);
            end();
            v = one(SW_JSON_AUTO, k, dbos, "{\"a\":1}");
            CHECK(v && strcmp(v, "{\"a\":1}") == 0, "%s %s auto: ASCII unchanged", JT[k].name, path);
            end();

            v = one(SW_JSON_UTF8, k, dbos, U8_WIRE);
            CHECK(v && strcmp(v, U8_WIRE) == 0, "%s %s utf8: UTF-8 bytes stay UTF-8", JT[k].name, path);
            end();
            v = one(SW_JSON_UTF8, k, dbos, L9_WIRE);
            CHECK(!v && strstr(C.err, "(SQLSTATE 22021)") && strstr(C.err, "column 1 (NAME)") &&
                  strstr(C.err, "0xe9") && strstr(C.err, "json_encoding") &&
                  strcmp(smartwire_sqlstate(&C), "22021") == 0,
                  "%s %s utf8: LATIN9 bytes fail with 22021 and name the option: %s",
                  JT[k].name, path, C.err);
            CHECK(!C.closed && C.fd >= 0, "%s %s utf8: the connection stays open", JT[k].name, path);
            expect_select1("utf8 error"); end();

            v = one(SW_JSON_LATIN9, k, dbos, L9_WIRE);
            CHECK(v && strcmp(v, L9_TEXT) == 0, "%s %s latin9: LATIN9 bytes decode as LATIN9",
                  JT[k].name, path);
            end();
            v = one(SW_JSON_LATIN9, k, dbos, U8_WIRE);
            CHECK(v && strcmp(v, U8_AS_L9) == 0,
                  "%s %s latin9: the decode is forced, also for UTF-8 bytes [%s]", JT[k].name, path,
                  v ? v : C.err);
            end();
        }
}

/* NVARCHAR stays strict under every json_encoding. */
static void nvarchar_stays_strict(void)
{
    for (int e = 0; e < 3; e++) {
        g_json = e;
        begin(SW_ENC_LATIN9);
        frame_T(2530); frame_X(T_NVARCHAR); frame_Y("x\xA4y");
        frame_C("SELECT 1"); frame('Z', Z0, 0);
        smartwire_result *r = smartwire_query(&C, "SELECT NAME FROM T");
        CHECK(!r && strstr(C.err, "(SQLSTATE 22021)") && !strstr(C.err, "json_encoding"),
              "NVARCHAR json_encoding %s: still strict UTF-8: %s", ENC_NAME[e], C.err);
        smartwire_result_free(r);
        end();
    }
    g_json = 0;
}

/* The decode-error rule: under utf8 the 22021 does not fail a transaction. */
static void utf8_error_keeps_transaction(void)
{
    g_json = SW_JSON_UTF8;
    begin(SW_ENC_LATIN9);
    C.in_tx = 1;
    frame_T(2652); frame_X(T_JSON); frame_Y(L9_WIRE);
    frame_C("SELECT 1"); frame('Z', Z0, 0);
    smartwire_result *r = smartwire_query(&C, "SELECT NAME FROM T");
    CHECK(!r && strstr(C.err, "22021"), "utf8 in a transaction: the statement fails with 22021");
    smartwire_result_free(r);
    CHECK(smartwire_transaction_status(&C) == SMARTWIRE_TX_ACTIVE,
          "utf8 in a transaction: the transaction stays ACTIVE (status %d)",
          smartwire_transaction_status(&C));
    end();
    g_json = 0;
}

/* The option: every spelling, an unknown value, and an older caller struct. */
static void option_tests(void)
{
    static const struct { const char *v; int enc; } ok[] = {
        { NULL, SW_JSON_AUTO }, { "auto", SW_JSON_AUTO }, { "AUTO", SW_JSON_AUTO },
        { "utf8", SW_JSON_UTF8 }, { "UTF-8", SW_JSON_UTF8 },
        { "latin9", SW_JSON_LATIN9 }, { "Latin-9", SW_JSON_LATIN9 }, { "ISO-8859-15", SW_JSON_LATIN9 },
    };
    char err[256];
    for (size_t i = 0; i < sizeof ok / sizeof ok[0]; i++) {
        int enc = -1;
        CHECK(sw_json_enc_parse(ok[i].v, &enc, err, sizeof err) == 0 && enc == ok[i].enc,
              "option value %s gives %d", ok[i].v ? ok[i].v : "NULL", enc);
    }
    static const char *bad[] = { "", "latin1", "utf16", "auto " };
    for (size_t i = 0; i < sizeof bad / sizeof bad[0]; i++) {
        smartwire_opts o; memset(&o, 0, sizeof o);
        /* TEST-NET-1 and a closed port: a connect attempt would not answer
         * at once, so a fast failure proves that nothing was sent. */
        o.host = "192.0.2.1"; o.port = 1; o.database = "d"; o.user = "u"; o.password = "p";
        o.json_encoding = bad[i];
        err[0] = 0;
        long long t0 = sw_now_ms();
        smartwire_conn *c = smartwire_connect_opts2(&o, sizeof o, 0, err, sizeof err);
        CHECK(!c && strstr(err, "json_encoding") && strstr(err, "nothing was sent") &&
              sw_now_ms() - t0 < 1000,
              "unknown value \"%s\" fails the connect with no network I/O: %s", bad[i], err);
        if (c) smartwire_close(c);
    }
    /* A caller built against the header before json_encoding: its struct
     * ends before the field, so the bytes there are not the caller's. The
     * library must not read them. Put a bad value there and pass the old
     * size: the option check must not see it. */
    smartwire_opts o; memset(&o, 0, sizeof o);
    o.host = "127.0.0.1"; o.port = 1; o.database = "d"; o.user = "u"; o.password = "p";
    o.json_encoding = "bogus";
    err[0] = 0;
    smartwire_conn *c = smartwire_connect_opts2(&o, offsetof(smartwire_opts, json_encoding) + 4, 0,
                                               err, sizeof err);
    CHECK(!c && !strstr(err, "json_encoding"),
          "an older struct size: the field is not read (the error is the connect: %s)", err);
    if (c) smartwire_close(c);
}

int main(void)
{
    rule_tests();
    nvarchar_stays_strict();
    utf8_error_keeps_transaction();
    option_tests();
    if (failures) { fprintf(stderr, "json_1063_test: %d FAILED\n", failures); return 1; }
    printf("json_1063_test: all ok\n");
    return 0;
}
