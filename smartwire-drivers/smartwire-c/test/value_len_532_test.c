/*
 * Regression test for #532: smartwire_value_len() returns the byte length of a
 * value, so a VARBINARY that holds a NUL byte is not cut at the first NUL.
 * Unity build with a socketpair as the fake server, as decoder_bounds_test.c.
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

static const unsigned char Z0[1];

int main(void)
{
    /* VARBINARY x'00ff00': a NUL byte first. strlen() gives 0. */
    begin();
    frame_X1(0, 4, T_VARBINARY, 10, 4, 0, 1);
    frame_T(1);
    { unsigned char y[] = {0, 0, 0, 9,  0, 0, 0, 0,  5, 0, 0x00, 0xFF, 0x00}; frame('Y', y, sizeof y); }
    frame('Z', Z0, 0);
    smartwire_result *r = run();
    assert(r && smartwire_nrows(r) == 1);
    long long n = smartwire_value_len(r, 0, 0);
    if (n != 3 || memcmp(smartwire_value(r, 0, 0), "\x00\xff\x00", 3) != 0) {
        fprintf(stderr, "FAIL varbinary with NUL: len %lld\n", n); return 1;
    }
    smartwire_result_free(r);
    printf("ok varbinary_nul_length\n");

    /* VARCHAR in a binary-format row and a text row use strlen, and NULL gives -1 */
    begin();
    frame_X1(0, 4, T_VARCHAR, 10, 4, 0, 1);
    frame_T(1);
    { unsigned char y[] = {0, 0, 0, 8,  0, 0, 0, 0,  4, 0, 'h', 'i'}; frame('Y', y, sizeof y); }
    frame('Z', Z0, 0);
    r = run();
    assert(r && smartwire_value_len(r, 0, 0) == 2);
    assert(smartwire_value_len(r, 5, 0) == -1 && smartwire_value_len(NULL, 0, 0) == -1);
    smartwire_result_free(r);
    begin();
    frame_T(1);
    { unsigned char d[] = {0x80, 0, 0, 0, 5, 'x'}; frame('D', d, sizeof d); }
    frame('Z', Z0, 0);
    r = run();
    assert(r && smartwire_value_len(r, 0, 0) == 1);
    smartwire_result_free(r);
    printf("ok value_len_text_and_null\n");
    printf("value_len_532_test: all passed\n");
    return 0;
}
