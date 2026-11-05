/*
 * Regression test for #36: the 'T', 'D' and 'Y' result decoders must check
 * every count, offset and length from the server against the body length,
 * and must refuse a second 'T' after rows exist.
 *
 * Unity build (#include the .c) with a socketpair as the fake server, the
 * same pattern as error_frame_test.c. Each case writes hostile frames, calls
 * smartwire_query, and asserts that the query FAILS with a protocol error.
 * Before the fix these cases returned a result built from bytes outside the
 * heap block (or crashed in smartwire_result_free). Valid control cases
 * prove that the bounds do not reject well-formed frames.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

#include <assert.h>
#include <string.h>
#include <sys/socket.h>

static int g_fd;   /* server end of the current socketpair */

/* [type][4-byte marker][int32 body length][body] — the smartwire_query read order */
static void frame(char type, const void *body, size_t n)
{
    unsigned char hdr[9] = { (unsigned char)type, 0, 0, 0, 0,
        (unsigned char)(n >> 24), (unsigned char)(n >> 16),
        (unsigned char)(n >> 8), (unsigned char)n };
    assert(write(g_fd, hdr, 9) == 9);
    if (n) assert(write(g_fd, body, n) == (ssize_t)n);
}

/* 'T' with ncols columns named "c0".."cN" */
static void frame_T(int ncols)
{
    unsigned char b[2048]; size_t n = 0;
    b[n++] = (unsigned char)(ncols >> 8); b[n++] = (unsigned char)ncols;
    for (int i = 0; i < ncols; i++) {
        n += (size_t)sprintf((char *)b + n, "c%d", i) + 1;   /* name + NUL */
        memset(b + n, 0, 11); b[n + 3] = 25;                  /* oid 25 + 7 bytes */
        n += 11;
    }
    frame('T', b, n);
}

static void put_be32(unsigned char *p, int32_t v)
{ p[0] = (unsigned char)(v >> 24); p[1] = (unsigned char)(v >> 16); p[2] = (unsigned char)(v >> 8); p[3] = (unsigned char)v; }

/* 'X' with one field */
static void frame_X1(int nulls, int fixed_size, int type, int size, int off, int phys, int fixed)
{
    unsigned char b[72] = {0};
    put_be32(b + 4, nulls); put_be32(b + 24, fixed_size); put_be32(b + 32, 1);
    put_be32(b + 36, type); put_be32(b + 40, size); put_be32(b + 48, off);
    put_be32(b + 52, phys); put_be32(b + 64, fixed);
    frame('X', b, sizeof b);
}

static smartwire_conn C;

static void begin(void)
{
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    dbos_free(&C.dbos);
    memset(&C, 0, sizeof C);
    C.fd = sv[0];
    g_fd = sv[1];
}

static smartwire_result *run(void)
{
    /* The fake server has said everything: a decoder that wants more bytes
     * gets end-of-stream at once instead of blocking. */
    shutdown(g_fd, SHUT_WR);
    smartwire_result *r = smartwire_query(&C, "SELECT 1");
    close(g_fd); close(C.fd);
    return r;
}

static void expect_fail(const char *name, const char *needle)
{
    smartwire_result *r = run();
    if (r) { fprintf(stderr, "FAIL %s: query succeeded\n", name); exit(1); }
    if (!strstr(C.err, needle)) {
        fprintf(stderr, "FAIL %s: error [%s] lacks [%s]\n", name, C.err, needle);
        exit(1);
    }
    printf("ok %s: %s\n", name, C.err);
}

static const unsigned char Z0[1];   /* never written: Z has a 0-byte body */

int main(void)
{
    /* control: T(1) + D("x") + Z */
    begin();
    frame_T(1);
    { unsigned char d[] = {0x80, 0, 0, 0, 5, 'x'}; frame('D', d, sizeof d); }
    frame('Z', Z0, 0);
    smartwire_result *r = run();
    assert(r && smartwire_nrows(r) == 1 && smartwire_ncols(r) == 1);
    assert(strcmp(smartwire_value(r, 0, 0), "x") == 0);
    assert(strcmp(smartwire_col_name(r, 0), "c0") == 0);
    smartwire_result_free(r);
    printf("ok control_T_D\n");

    /* 'T' that declares 200 columns in a 3-byte body */
    begin();
    { unsigned char t[] = {0x00, 0xC8, 'a'}; frame('T', t, sizeof t); }
    expect_fail("T_count_past_body", "row descriptor 'T' declares 200");

    /* 'T' whose name has no NUL inside the body */
    begin();
    { unsigned char t[] = {0x00, 0x01, 'a', 'b'}; frame('T', t, sizeof t); }
    expect_fail("T_name_unterminated", "row descriptor 'T' declares 1");

    /* 'T' whose 11 fixed bytes after the name are short */
    begin();
    { unsigned char t[] = {0x00, 0x01, 'a', 0, 0, 0, 0, 25}; frame('T', t, sizeof t); }
    expect_fail("T_fixed_bytes_short", "row descriptor 'T' declares 1");

    /* 'T' of 1 byte */
    begin();
    { unsigned char t[] = {0x00}; frame('T', t, sizeof t); }
    expect_fail("T_one_byte", "row descriptor 'T' of 1 bytes");

    /* second, wider 'T' after a row: smartwire_result_free used to walk 3 columns of a 1-column row */
    begin();
    frame_T(1);
    { unsigned char d[] = {0x80, 0, 0, 0, 5, 'x'}; frame('D', d, sizeof d); }
    frame_T(3);
    frame('Z', Z0, 0);
    expect_fail("T_after_rows", "'T' after 1 row(s)");

    /* 'D' whose body cannot hold the 16-column null bitmap */
    begin();
    frame_T(16);
    { unsigned char d[] = {0x80}; frame('D', d, sizeof d); }
    expect_fail("D_bitmap_short", "cannot hold the null bitmap for 16 columns");

    /* 'D' with a present column but only 2 of the 4 length bytes */
    begin();
    frame_T(1);
    { unsigned char d[] = {0x80, 0, 0}; frame('D', d, sizeof d); }
    expect_fail("D_length_word_short", "row value length -1 out of range");

    /* 'D' whose value length runs past the body */
    begin();
    frame_T(1);
    { unsigned char d[] = {0x80, 0, 0, 0, 50, 'x'}; frame('D', d, sizeof d); }
    expect_fail("D_value_past_body", "row value length 50 out of range");

    /* #56: a field size above 64 KiB (it drives the CHAR padding) is refused */
    begin();
    frame_X1(0, 4, T_VARFIXEDCHAR, 65537, 4, 0, 1);
    expect_fail("X_field_size_65537", "malformed dbos descriptor");
    begin();
    frame_X1(0, 4, T_VARFIXEDCHAR, 0x7fffffff, 4, 0, 1);
    expect_fail("X_field_size_int_max", "malformed dbos descriptor");
    begin();
    frame_X1(0, 4, T_NCHAR, -1, 4, 0, 1);
    expect_fail("X_field_size_negative", "malformed dbos descriptor");

    /* control: X(VARCHAR fixed at 4) + T(1) + Y("hi") + Z */
    begin();
    frame_X1(0, 4, T_VARCHAR, 10, 4, 0, 1);
    frame_T(1);
    { unsigned char y[] = {0, 0, 0, 8,  0, 0, 0, 0,  4, 0, 'h', 'i'}; frame('Y', y, sizeof y); }
    frame('Z', Z0, 0);
    r = run();
    assert(r && smartwire_nrows(r) == 1);
    assert(strcmp(smartwire_value(r, 0, 0), "hi") == 0);
    smartwire_result_free(r);
    printf("ok control_X_Y\n");

    /* control: varying VARCHAR field index 1 after a varying field */
    begin();
    frame_X1(0, 2, T_VARCHAR, 10, 1, 0, 0);
    frame_T(1);
    { unsigned char y[] = {0, 0, 0, 10,  0, 0,  3, 0, 'a', 0,  4, 0, 'o', 'k'}; frame('Y', y, sizeof y); }
    frame('Z', Z0, 0);
    r = run();
    assert(r && strcmp(smartwire_value(r, 0, 0), "ok") == 0);
    smartwire_result_free(r);
    printf("ok control_varying_index\n");

    /* the issue's payload: VARCHAR length 0xFFFF in a 4-byte record */
    begin();
    frame_X1(0, 0, T_VARCHAR, 10, 0, 0, 1);
    frame_T(1);
    { unsigned char y[] = {0, 0, 0, 4, 0xFF, 0xFF, 0, 0}; frame('Y', y, sizeof y); }
    frame('Z', Z0, 0);
    expect_fail("Y_varchar_length_past_record", "field 1 (type 16) runs past the end of its 4-byte record");

    /* 'Y' body shorter than the record length word */
    begin();
    frame_X1(0, 0, T_INT, 4, 0, 0, 1);
    frame_T(1);
    { unsigned char y[] = {0, 0}; frame('Y', y, sizeof y); }
    expect_fail("Y_no_record", "dbos tuple 'Y' of 2 bytes");

    /* null bit for physical field 1000 in a 4-byte record */
    begin();
    frame_X1(1, 0, T_INT, 4, 0, 1000, 1);
    frame_T(1);
    { unsigned char y[] = {0, 0, 0, 4, 0, 0, 0, 0}; frame('Y', y, sizeof y); }
    expect_fail("Y_null_bit_past_record", "null bit for field 1 (physical 1000)");

    /* INT8 fixed at offset 2 in a 4-byte record */
    begin();
    frame_X1(0, 0, T_INT8, 8, 2, 0, 1);
    frame_T(1);
    { unsigned char y[] = {0, 0, 0, 4, 0, 0, 0, 0}; frame('Y', y, sizeof y); }
    expect_fail("Y_fixed_past_record", "field 1 (type 20) runs past");

    /* fixed offset far past the record */
    begin();
    frame_X1(0, 0, T_INT1, 1, 0x7FFFFFFF, 0, 1);
    frame_T(1);
    { unsigned char y[] = {0, 0, 0, 4, 0, 0, 0, 0}; frame('Y', y, sizeof y); }
    expect_fail("Y_offset_past_record", "field 1 (type 13) runs past");

    /* varying field index 5 when the record holds one varying value */
    begin();
    frame_X1(0, 0, T_VARCHAR, 10, 5, 0, 0);
    frame_T(1);
    { unsigned char y[] = {0, 0, 0, 4, 4, 0, 'a', 'b'}; frame('Y', y, sizeof y); }
    expect_fail("Y_varying_index_past_record", "field 1 (type 16) runs past");

    /* a varying length of 0 must not spin the skip loop */
    begin();
    frame_X1(0, 0, T_VARCHAR, 10, 1000000, 0, 0);
    frame_T(1);
    { unsigned char y[] = {0, 0, 0, 4, 0, 0, 0, 0}; frame('Y', y, sizeof y); }
    expect_fail("Y_zero_varying_length", "field 1 (type 16) runs past");

    /* NUMERIC(38) needs 16 bytes; the record has 4 */
    begin();
    frame_X1(0, 0, T_NUMERIC, (38 << 8) | 2, 0, 0, 1);
    frame_T(1);
    { unsigned char y[] = {0, 0, 0, 4, 0, 0, 0, 0}; frame('Y', y, sizeof y); }
    expect_fail("Y_numeric_past_record", "field 1 (type 7) runs past");

    dbos_free(&C.dbos);
    printf("ALL OK\n");
    return 0;
}
