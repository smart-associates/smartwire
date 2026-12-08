/*
 * Regression test for #308: DOUBLE PRECISION and REAL must read back as the
 * same number. The old decoder wrote 15 digits for a double and 6 for a
 * float, so 1.2345678901234567 became "1.23456789012346".
 *
 * Unity build (#include the .c). The test builds a one-field record and
 * calls dbos_decode_field(), the function that renders a value from the wire.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"
#include <float.h>
#include <math.h>

static int failures;
#define CHECK(cond, ...) do { if (cond) { printf("ok   "); printf(__VA_ARGS__); printf("\n"); } \
    else { failures++; fprintf(stderr, "FAIL "); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

static void decode(int type, const void *raw, size_t n, char *out, size_t cap)
{
    int32_t ft = type, fs = (int32_t)n, fo = 0, fp = 0, ff = 1;
    nz_dbos d; memset(&d, 0, sizeof d);
    d.num_fields = 1; d.ftype = &ft; d.fsize = &fs; d.foffset = &fo; d.fphys = &fp; d.ffixed = &ff;
    nz_buf b = {0};
    int rc = dbos_decode_field(&d, raw, n, 0, &b);
    snprintf(out, cap, "%s", rc == 0 && b.p ? b.p : "(error)");
    free(b.p);
}

static void dbl(double v, const char *want)
{
    char t[64];
    decode(T_DOUBLE, &v, 8, t, sizeof t);
    CHECK(strtod(t, NULL) == v, "double text [%s] reads back exactly", t);
    if (want) CHECK(strcmp(t, want) == 0, "double text is [%s] (want [%s])", t, want);
}

static void flt(float v, const char *want)
{
    char t[64];
    decode(T_FLOAT, &v, 4, t, sizeof t);
    CHECK(strtof(t, NULL) == v, "float text [%s] reads back exactly", t);
    if (want) CHECK(strcmp(t, want) == 0, "float text is [%s] (want [%s])", t, want);
}

int main(void)
{
    dbl(1.2345678901234567, "1.2345678901234567");
    dbl(0.1, "0.1");                           /* the shortest text stays short */
    dbl(0.30000000000000004, "0.30000000000000004");
    dbl(1.0, "1");
    dbl(-2.5, "-2.5");
    dbl(DBL_MAX, NULL);
    dbl(DBL_MIN, NULL);
    dbl(4.9406564584124654e-324, NULL);        /* the smallest subnormal */
    flt(1.2345678f, "1.2345678");
    flt(0.1f, "0.1");
    flt(FLT_MAX, NULL);
    flt(1.40129846e-45f, NULL);                /* the smallest subnormal */
    flt(16777217.0f, NULL);
    { char t[64]; double inf = INFINITY; decode(T_DOUBLE, &inf, 8, t, sizeof t);
      CHECK(strcmp(t, "inf") == 0, "infinity keeps its text [%s]", t); }
    /* a host with a comma decimal locale must not put "0,1" in the text */
    {
        const char *loc[] = { "de_DE.UTF-8", "de_DE.utf8", "fr_FR.UTF-8", "fr_FR.utf8" };
        for (size_t i = 0; i < sizeof loc / sizeof *loc; i++)
            if (setlocale(LC_NUMERIC, loc[i])) {
                char t[64]; double v = 0.1;
                decode(T_DOUBLE, &v, 8, t, sizeof t);
                CHECK(strcmp(t, "0.1") == 0, "locale %s: text is [%s]", loc[i], t);
                setlocale(LC_NUMERIC, "C");
                break;
            }
    }
    printf(failures ? "FAILED\n" : "all ok\n");
    return failures != 0;
}
