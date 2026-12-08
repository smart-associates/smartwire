/*
 * Regression test for #376: NCHAR(n) pads to n CHARACTERS. Measured on NPS
 * 7.2 and 11.2: the server strips the NCHAR blanks on the wire, and the DBOS
 * field size of NCHAR(n) is n, not 4*n. The old decoder padded to n/4, so an
 * empty NCHAR(4) gave " " and "ab" gave "ab".
 *
 * Unity build (#include the .c), as float_roundtrip_308_test.c: the test
 * builds a one-field record and calls dbos_decode_field().
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

static int failures;

static void nchar(const char *val, int size, const char *want)
{
    unsigned char rec[64];
    size_t n = strlen(val);
    rec[0] = (unsigned char)((n + 2) & 0xFF); rec[1] = (unsigned char)((n + 2) >> 8);
    memcpy(rec + 2, val, n);
    int32_t ft = T_NCHAR, fs = size, fo = 0, fp = 0, ff = 0;
    nz_dbos d; memset(&d, 0, sizeof d);
    d.num_fields = 1; d.ftype = &ft; d.fsize = &fs; d.foffset = &fo; d.fphys = &fp; d.ffixed = &ff;
    nz_buf b = {0};
    int rc = dbos_decode_field(&d, rec, n + 2, 0, &b);
    const char *got = rc == 0 && b.p ? b.p : "(error)";
    if (strcmp(got, want) == 0) printf("ok   NCHAR(%d) [%s] -> [%s]\n", size, val, got);
    else { failures++; fprintf(stderr, "FAIL NCHAR(%d) [%s] -> [%s], want [%s]\n", size, val, got, want); }
    free(b.p);
}

int main(void)
{
    nchar("ab", 4, "ab  ");
    nchar("\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e", 4, "\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e ");   /* 3 CJK chars */
    nchar("\xf0\x9f\x98\x80 \xf0\x9d\x84\x9e", 4, "\xf0\x9f\x98\x80 \xf0\x9d\x84\x9e ");        /* emoji, space, clef */
    nchar("", 4, "    ");
    nchar("abcd", 4, "abcd");
    if (failures) { fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    printf("nchar_pad_376_test: all passed\n");
    return 0;
}
