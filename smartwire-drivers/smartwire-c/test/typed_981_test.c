/*
 * Regression test for #981 (typed accessors): smartwire_get_int64,
 * _double, _bool, _numeric, _bytes and _datetime.
 *
 * Every accessor must give SMARTWIRE_NULL for SQL NULL, SMARTWIRE_EINDEX for
 * a bad handle or index, and SMARTWIRE_ECONVERT for a value that does not
 * convert exactly, and never change *out then: a failed read is never a
 * zero. The values come through the real reader (text rows on a socketpair
 * fake server) and through the dbos decoder, whose text the accessors
 * parse.
 *
 * Unity build (test/fake_wire_981.h).
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"
#include "fake_wire_981.h"

#include <locale.h>
#include <math.h>

/* A one-row result with the given text values, read by smartwire_query(). */
static smartwire_result *row_of(int n, const char *const *vals, const int *oids)
{
    static const char *names[] = {"A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L",
                                  "M", "N", "O", "P", "Q", "R", "S", "T"};
    begin_conn();
    frame_T(n, names, oids);
    frame_D(n, vals);
    frame_C("SELECT 1");
    frame_Z();
    smartwire_result *r = smartwire_query(&C, "SELECT ...");
    end_conn();
    return r;
}

static void int64_tests(void)
{
    const char *v[] = {"0", "-1", "9223372036854775807", "-9223372036854775808",
                       "9223372036854775808", "-9223372036854775809", "1.5", "12.00",
                       "abc", "", " 1", "+1", "1e3", NULL, "12.", "-"};
    int oids[16]; for (int i = 0; i < 16; i++) oids[i] = 20;
    smartwire_result *r = row_of(16, v, oids);
    assert(r);
    long long x;
    struct { int col, rc; long long want; } cases[] = {
        {0, SMARTWIRE_OK, 0}, {1, SMARTWIRE_OK, -1}, {2, SMARTWIRE_OK, LLONG_MAX},
        {3, SMARTWIRE_OK, LLONG_MIN}, {4, SMARTWIRE_ECONVERT, 0}, {5, SMARTWIRE_ECONVERT, 0},
        {6, SMARTWIRE_ECONVERT, 0}, {7, SMARTWIRE_OK, 12}, {8, SMARTWIRE_ECONVERT, 0},
        {9, SMARTWIRE_ECONVERT, 0}, {10, SMARTWIRE_ECONVERT, 0}, {11, SMARTWIRE_ECONVERT, 0},
        {12, SMARTWIRE_ECONVERT, 0}, {13, SMARTWIRE_NULL, 0}, {14, SMARTWIRE_ECONVERT, 0},
        {15, SMARTWIRE_ECONVERT, 0},
    };
    for (size_t k = 0; k < sizeof cases / sizeof cases[0]; k++) {
        x = 777;
        int rc = smartwire_get_int64(r, 0, cases[k].col, &x);
        int ok = rc == cases[k].rc && (rc == SMARTWIRE_OK ? x == cases[k].want : x == 777);
        CHECK(ok, "int64 [%s] -> rc %d x %lld", v[cases[k].col] ? v[cases[k].col] : "NULL", rc, x);
    }
    x = 777;
    CHECK(smartwire_get_int64(r, 1, 0, &x) == SMARTWIRE_EINDEX && x == 777, "int64 row out of range");
    CHECK(smartwire_get_int64(r, 0, 16, &x) == SMARTWIRE_EINDEX && x == 777, "int64 col out of range");
    CHECK(smartwire_get_int64(r, 0, -1, &x) == SMARTWIRE_EINDEX, "int64 col -1");
    CHECK(smartwire_get_int64(NULL, 0, 0, &x) == SMARTWIRE_EINDEX, "int64 NULL result");
    CHECK(smartwire_get_int64(r, 0, 0, NULL) == SMARTWIRE_EINDEX, "int64 NULL out");
    smartwire_result_free(r);
}

static void double_tests(void)
{
    const char *v[] = {"0.1", "-1e+20", "1.7976931348623157e+308", "nan", "inf", "-inf",
                       "12.50", "abc", "1e999", "", " 1", "0x10", "4.9406564584124654e-324", NULL, "1.5z"};
    int oids[15]; for (int i = 0; i < 15; i++) oids[i] = 701;
    smartwire_result *r = row_of(15, v, oids);
    assert(r);
    double d;
    d = 7; CHECK(smartwire_get_double(r, 0, 0, &d) == SMARTWIRE_OK && d == 0.1, "double 0.1");
    d = 7; CHECK(smartwire_get_double(r, 0, 1, &d) == SMARTWIRE_OK && d == -1e20, "double -1e+20");
    d = 7; CHECK(smartwire_get_double(r, 0, 2, &d) == SMARTWIRE_OK && d == 1.7976931348623157e308, "double max");
    d = 7; CHECK(smartwire_get_double(r, 0, 3, &d) == SMARTWIRE_OK && isnan(d), "double nan");
    d = 7; CHECK(smartwire_get_double(r, 0, 4, &d) == SMARTWIRE_OK && isinf(d) && d > 0, "double inf");
    d = 7; CHECK(smartwire_get_double(r, 0, 5, &d) == SMARTWIRE_OK && isinf(d) && d < 0, "double -inf");
    d = 7; CHECK(smartwire_get_double(r, 0, 6, &d) == SMARTWIRE_OK && d == 12.5, "double from NUMERIC 12.50");
    for (int col = 7; col <= 11; col++) {
        d = 7;
        int rc = smartwire_get_double(r, 0, col, &d);
        CHECK(rc == SMARTWIRE_ECONVERT && d == 7, "double [%s] refused (rc %d)", v[col], rc);
    }
    d = 7; CHECK(smartwire_get_double(r, 0, 12, &d) == SMARTWIRE_OK && d > 0 && d < 1e-300,
                 "double denormal is a value, not an error");
    d = 7; CHECK(smartwire_get_double(r, 0, 13, &d) == SMARTWIRE_NULL && d == 7, "double NULL");
    d = 7; CHECK(smartwire_get_double(r, 0, 14, &d) == SMARTWIRE_ECONVERT && d == 7, "double [1.5z] refused");
    /* a comma locale of the host must not change the parse */
    if (setlocale(LC_NUMERIC, "de_DE.UTF-8") || setlocale(LC_NUMERIC, "pl_PL.UTF-8")) {
        d = 7; CHECK(smartwire_get_double(r, 0, 6, &d) == SMARTWIRE_OK && d == 12.5,
                     "double 12.50 under a comma locale");
        setlocale(LC_NUMERIC, "C");
    } else printf("skip comma locale: none installed\n");
    CHECK(smartwire_get_double(r, 1, 0, &d) == SMARTWIRE_EINDEX, "double row out of range");
    smartwire_result_free(r);
}

static void bool_numeric_bytes_tests(void)
{
    const char *v[] = {"t", "f", "1", "TRUE", NULL, "-12.50", "12", "1e5", ".5", "-", "X'00FF'", "abc"};
    const int oids[] = {16, 16, 16, 16, 16, 1700, 1700, 1700, 1700, 1700, 2569, 1043};
    smartwire_result *r = row_of(12, v, oids);
    assert(r);
    int b = 7;
    /* the reader turns the text t/f of a BOOLEAN into true/false (#663) */
    CHECK(smartwire_get_bool(r, 0, 0, &b) == SMARTWIRE_OK && b == 1, "bool t -> 1");
    CHECK(smartwire_get_bool(r, 0, 1, &b) == SMARTWIRE_OK && b == 0, "bool f -> 0");
    b = 7; CHECK(smartwire_get_bool(r, 0, 2, &b) == SMARTWIRE_ECONVERT && b == 7, "bool [1] refused");
    b = 7; CHECK(smartwire_get_bool(r, 0, 3, &b) == SMARTWIRE_ECONVERT && b == 7, "bool [TRUE] refused");
    b = 7; CHECK(smartwire_get_bool(r, 0, 4, &b) == SMARTWIRE_NULL && b == 7, "bool NULL");
    const char *s = "keep";
    CHECK(smartwire_get_numeric(r, 0, 5, &s) == SMARTWIRE_OK && strcmp(s, "-12.50") == 0 &&
          s == smartwire_value(r, 0, 5), "numeric -12.50 points into the result");
    CHECK(smartwire_get_numeric(r, 0, 6, &s) == SMARTWIRE_OK && strcmp(s, "12") == 0, "numeric 12");
    for (int col = 7; col <= 9; col++) {
        s = "keep";
        CHECK(smartwire_get_numeric(r, 0, col, &s) == SMARTWIRE_ECONVERT && strcmp(s, "keep") == 0,
              "numeric [%s] refused", v[col]);
    }
    s = "keep";
    CHECK(smartwire_get_numeric(r, 0, 4, &s) == SMARTWIRE_NULL, "numeric NULL");
    const unsigned char *p = NULL; size_t n = 99;
    CHECK(smartwire_get_bytes(r, 0, 10, &p, &n) == SMARTWIRE_OK && n == 2 && p[0] == 0 && p[1] == 0xFF,
          "bytes of VARBINARY X'00FF' (len %zu)", n);
    CHECK(smartwire_get_bytes(r, 0, 11, &p, &n) == SMARTWIRE_OK && n == 3 && memcmp(p, "abc", 3) == 0,
          "bytes of a VARCHAR");
    p = NULL; n = 99;
    CHECK(smartwire_get_bytes(r, 0, 4, &p, &n) == SMARTWIRE_NULL && p == NULL && n == 99, "bytes NULL");
    CHECK(smartwire_get_bytes(r, 0, 12, &p, &n) == SMARTWIRE_EINDEX, "bytes col out of range");
    CHECK(smartwire_get_bytes(r, 0, 11, &p, NULL) == SMARTWIRE_EINDEX, "bytes NULL len");
    smartwire_result_free(r);
}

static int dt_eq(const smartwire_datetime *d, int y, int mo, int da, int h, int mi, int s, int us,
                 int has_off, int off)
{
    return d->year == y && d->month == mo && d->day == da && d->hour == h && d->minute == mi &&
           d->second == s && d->microsecond == us && d->has_offset == has_off &&
           d->offset_seconds == off;
}

static void datetime_tests(void)
{
    const char *v[] = {"2026-12-11", "0044-03-15 BC", "12:34:56.789", "2026-12-11 12:34:56.000001",
                       "0001-01-01 00:00:00 BC", "12:34:56+05:30", "23:59:59-08", "2026-13-01",
                       "25:00:00", "x", "2026-12-11 12:34", NULL, "12:34:56.1234567", "2026-12-11X"};
    const int oids[] = {1082, 1082, 1083, 1114, 1114, 1266, 1266, 1082, 1083, 1082, 1114, 1082, 1083, 1082};
    smartwire_result *r = row_of(14, v, oids);
    assert(r);
    smartwire_datetime d;
    memset(&d, 0x5A, sizeof d);
    CHECK(smartwire_get_datetime(r, 0, 0, &d, sizeof d) == SMARTWIRE_OK && dt_eq(&d, 2026, 12, 11, 0, 0, 0, 0, 0, 0),
          "DATE 2026-12-11");
    CHECK(smartwire_get_datetime(r, 0, 1, &d, sizeof d) == SMARTWIRE_OK && dt_eq(&d, -43, 3, 15, 0, 0, 0, 0, 0, 0),
          "DATE 44 BC is year -43 (got %d)", d.year);
    CHECK(smartwire_get_datetime(r, 0, 2, &d, sizeof d) == SMARTWIRE_OK && dt_eq(&d, 0, 0, 0, 12, 34, 56, 789000, 0, 0),
          "TIME 12:34:56.789 (us %d)", d.microsecond);
    CHECK(smartwire_get_datetime(r, 0, 3, &d, sizeof d) == SMARTWIRE_OK && dt_eq(&d, 2026, 12, 11, 12, 34, 56, 1, 0, 0),
          "TIMESTAMP with 1 us");
    CHECK(smartwire_get_datetime(r, 0, 4, &d, sizeof d) == SMARTWIRE_OK && dt_eq(&d, 0, 1, 1, 0, 0, 0, 0, 0, 0),
          "TIMESTAMP 1 BC is year 0");
    CHECK(smartwire_get_datetime(r, 0, 5, &d, sizeof d) == SMARTWIRE_OK && dt_eq(&d, 0, 0, 0, 12, 34, 56, 0, 1, 19800),
          "TIMETZ +05:30 (off %d)", d.offset_seconds);
    CHECK(smartwire_get_datetime(r, 0, 6, &d, sizeof d) == SMARTWIRE_OK && dt_eq(&d, 0, 0, 0, 23, 59, 59, 0, 1, -28800),
          "TIMETZ -08 (off %d)", d.offset_seconds);
    for (int col = 7; col <= 13; col++) {
        if (col == 11) continue;
        smartwire_datetime e;
        memset(&e, 0x5A, sizeof e);
        smartwire_datetime keep = e;
        int rc = smartwire_get_datetime(r, 0, col, &e, sizeof e);
        CHECK(rc == SMARTWIRE_ECONVERT && memcmp(&e, &keep, sizeof e) == 0,
              "datetime [%s] refused, out unchanged (rc %d)", v[col], rc);
    }
    CHECK(smartwire_get_datetime(r, 0, 11, &d, sizeof d) == SMARTWIRE_NULL, "datetime NULL");
    /* a caller with a smaller (older) struct: no byte past out_size changes */
    unsigned char buf[sizeof(smartwire_datetime) + 8];
    memset(buf, 0xEE, sizeof buf);
    size_t small = offsetof(smartwire_datetime, hour);
    CHECK(smartwire_get_datetime(r, 0, 3, (smartwire_datetime *)buf, small) == SMARTWIRE_OK,
          "datetime with a small out_size");
    int y; memcpy(&y, buf, sizeof y);
    int untouched = 1;
    for (size_t k = small; k < sizeof buf; k++) if (buf[k] != 0xEE) untouched = 0;
    CHECK(y == 2026 && untouched, "datetime writes only out_size bytes (year %d)", y);
    CHECK(smartwire_get_datetime(r, 0, 0, &d, 0) == SMARTWIRE_EINDEX, "datetime out_size 0 refused");
    smartwire_result_free(r);
}

/* The dbos decoder writes the text that the accessors read: check the
 * round trip for the table path too. */
static void dbos_text_tests(void)
{
    nz_dbos d; memset(&d, 0, sizeof d);
    int32_t ft, fs = 0, fo = 0, fp = 0, ff = 1;
    d.num_fields = 1; d.ftype = &ft; d.fsize = &fs; d.foffset = &fo; d.fphys = &fp; d.ffixed = &ff;
    unsigned char rec[16];
    nz_buf b = {0};
    /* DOUBLE 0.1 */
    ft = T_DOUBLE; double dv = 0.1; uint64_t u; memcpy(&u, &dv, 8);
    for (int i = 0; i < 8; i++) rec[i] = (unsigned char)(u >> (8 * i));
    CHECK(dbos_decode_field(&d, rec, 8, 0, &b) == 0, "dbos DOUBLE decode");
    double back = 0;
    CHECK(sw_parse_double(b.p, &back) == 0 && back == 0.1, "dbos DOUBLE 0.1 reads back exactly [%s]", b.p);
    free(b.p); b = (nz_buf){0};
    /* INT8 min */
    ft = T_INT8; uint64_t m = (uint64_t)LLONG_MIN;
    for (int i = 0; i < 8; i++) rec[i] = (unsigned char)(m >> (8 * i));
    CHECK(dbos_decode_field(&d, rec, 8, 0, &b) == 0, "dbos INT8 decode");
    long long iv = 0;
    CHECK(sw_parse_int64(b.p, &iv) == 0 && iv == LLONG_MIN, "dbos INT8 min reads back [%s]", b.p);
    free(b.p); b = (nz_buf){0};
    /* DATE -16 Jan 2000 day 0 = 2000-01-01 */
    ft = T_DATE; memset(rec, 0, 4);
    CHECK(dbos_decode_field(&d, rec, 4, 0, &b) == 0, "dbos DATE decode");
    smartwire_datetime dt;
    CHECK(sw_parse_datetime(b.p, &dt) == 0 && dt.year == 2000 && dt.month == 1 && dt.day == 1,
          "dbos DATE 2000-01-01 reads back [%s]", b.p);
    free(b.p);
}

int main(void)
{
    int64_tests();
    double_tests();
    bool_numeric_bytes_tests();
    datetime_tests();
    dbos_text_tests();
    if (failures) { fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    printf("typed_981_test: all passed\n");
    return 0;
}
