/*
 * Offline test for #663: a query with no FROM (the text 'D' row path) must
 * give the same value as the table path. NPS sends BOOLEAN (OID 16) as t/f
 * and VARBINARY (OID 2568, 2569) as the text X'00FF'. The table path gives
 * "true"/"false" and the raw bytes (smartwire_value_len = byte count).
 *
 * Unity build with a socketpair as the fake server, as decoder_bounds_test.c.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

#include <assert.h>
#include <string.h>
#include <sys/socket.h>

static int g_fd;

static void frame(char type, const void *body, size_t n)
{
    unsigned char hdr[9] = { (unsigned char)type, 0, 0, 0, 0,
        (unsigned char)(n >> 24), (unsigned char)(n >> 16),
        (unsigned char)(n >> 8), (unsigned char)n };
    assert(write(g_fd, hdr, 9) == 9);
    if (n) assert(write(g_fd, body, n) == (ssize_t)n);
}

/* 'T' with one column per oid, named c0.. */
static void frame_T(int n, const int *oids)
{
    unsigned char b[512]; size_t k = 0;
    b[k++] = (unsigned char)(n >> 8); b[k++] = (unsigned char)n;
    for (int i = 0; i < n; i++) {
        k += (size_t)sprintf((char *)b + k, "c%d", i) + 1;
        memset(b + k, 0, 11);
        b[k] = (unsigned char)(oids[i] >> 24); b[k + 1] = (unsigned char)(oids[i] >> 16);
        b[k + 2] = (unsigned char)(oids[i] >> 8); b[k + 3] = (unsigned char)oids[i];
        k += 11;
    }
    frame('T', b, k);
}

/* 'D' with all columns present; vals[i] is the text of column i */
static void frame_D(int n, const char **vals)
{
    unsigned char b[512]; size_t k = 0, bml = ((size_t)n + 7) / 8;
    memset(b, 0, bml);
    for (int i = 0; i < n; i++) b[i / 8] |= (unsigned char)(0x80 >> (i % 8));
    k = bml;
    for (int i = 0; i < n; i++) {
        size_t l = strlen(vals[i]) + 4;
        b[k++] = 0; b[k++] = 0; b[k++] = 0; b[k++] = (unsigned char)l;
        memcpy(b + k, vals[i], l - 4); k += l - 4;
    }
    frame('D', b, k);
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
    shutdown(g_fd, SHUT_WR);
    smartwire_result *r = smartwire_query(&C, "SELECT 1");
    close(g_fd); close(C.fd);
    return r;
}

int main(void)
{
    /* BOOLEAN t/f, VARBINARY X'00FF' (with a NUL byte), hex literal 2569,
     * an empty X'', and a text column that must stay as it is. */
    int oids[] = { 16, 16, 2568, 2569, 2568, 25 };
    const char *vals[] = { "t", "f", "X'00FF'", "X'0102'", "X''", "t" };
    begin();
    frame_T(6, oids);
    frame_D(6, vals);
    frame('Z', "", 0);
    smartwire_result *r = run();
    assert(r && smartwire_nrows(r) == 1);
    assert(strcmp(smartwire_value(r, 0, 0), "true") == 0);
    assert(strcmp(smartwire_value(r, 0, 1), "false") == 0);
    assert(smartwire_value_len(r, 0, 0) == 4);
    assert(smartwire_value_len(r, 0, 2) == 2);
    assert(memcmp(smartwire_value(r, 0, 2), "\x00\xff", 2) == 0);
    assert(smartwire_value_len(r, 0, 3) == 2);
    assert(memcmp(smartwire_value(r, 0, 3), "\x01\x02", 2) == 0);
    assert(smartwire_value_len(r, 0, 4) == 0);
    assert(strcmp(smartwire_value(r, 0, 5), "t") == 0);   /* OID 25 is not BOOLEAN */
    smartwire_result_free(r);
    printf("ok text_row_bool_varbinary\n");

    /* A VARBINARY text that is not X'<hex>' must fail, never give wrong bytes. */
    const char *bad[] = { "00FF", "X'0'", "X'zz'", "X'00FF" };
    for (int i = 0; i < 4; i++) {
        int o1[] = { 2568 };
        const char *v1[] = { bad[i] };
        begin();
        frame_T(1, o1);
        frame_D(1, v1);
        frame('Z', "", 0);
        r = run();
        assert(r == NULL && strstr(C.err, "VARBINARY text value is not X'<hex>'"));
    }
    printf("ok text_row_varbinary_malformed\n");
    return 0;
}
