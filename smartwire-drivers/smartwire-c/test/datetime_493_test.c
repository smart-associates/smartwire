/*
 * Regression test for #493: BC dates, BC timestamps and negative intervals.
 * The old decoder printed "-043-03-15" for 44 BC, "0000-12-31" for 1 BC and
 * dropped the sign of the time part of a negative interval.
 * Unity build, as nchar_pad_376_test.c.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

static int failures;

static void put64(unsigned char *p, long long v)
{ for (int i = 0; i < 8; i++) p[i] = (unsigned char)((unsigned long long)v >> (8 * i)); }
static void put32(unsigned char *p, int v)
{ for (int i = 0; i < 4; i++) p[i] = (unsigned char)((unsigned int)v >> (8 * i)); }

static void check(int type, int size, const unsigned char *rec, size_t len, const char *want)
{
    int32_t ft = type, fs = size, fo = 0, fp = 0, ff = 1;
    nz_dbos d; memset(&d, 0, sizeof d);
    d.num_fields = 1; d.ftype = &ft; d.fsize = &fs; d.foffset = &fo; d.fphys = &fp; d.ffixed = &ff;
    nz_buf b = {0};
    int rc = dbos_decode_field(&d, rec, len, 0, &b);
    const char *got = rc == 0 && b.p ? b.p : "(error)";
    if (strcmp(got, want) == 0) printf("ok   [%s]\n", got);
    else { failures++; fprintf(stderr, "FAIL [%s], want [%s]\n", got, want); }
    free(b.p);
}

static void date(long y, long m, long d, const char *want)
{
    unsigned char rec[8] = {0};
    put32(rec, (int)(date2j(y, m, d) - date2j(2000, 1, 1)));
    check(T_DATE, 4, rec, 4, want);
}
static void ts(long y, long m, long d, long long us, const char *want)
{
    unsigned char rec[8];
    put64(rec, (date2j(y, m, d) - date2j(2000, 1, 1)) * 86400000000LL + us);
    check(T_TIMESTAMP, 8, rec, 8, want);
}
static void iv(long long us, int months, const char *want)
{
    unsigned char rec[16] = {0};
    put64(rec, us); put32(rec + 8, months);
    check(T_INTERVAL, 12, rec, 12, want);
}

int main(void)
{
    date(2024, 2, 29, "2024-02-29");
    date(1, 1, 1, "0001-01-01");
    date(0, 12, 31, "0001-12-31 BC");     /* astronomical year 0 = 1 BC */
    date(-43, 3, 15, "0044-03-15 BC");
    date(-4712, 1, 1, "4713-01-01 BC");
    ts(-43, 3, 15, 3723500000LL, "0044-03-15 01:02:03.5 BC");
    ts(2024, 2, 29, 3723500000LL, "2024-02-29 01:02:03.5");
    iv(-1000000LL, 0, "-00:00:01");
    iv(-500000LL, 0, "-00:00:00.5");
    iv(-(2 * 86400000000LL + 1000000LL), -12, "-1 year -2 days -00:00:01");
    iv(86400000000LL + 3600000000LL, 14, "1 year 2 mons 1 day 01:00:00");
    iv(0, -1, "-1 mon");
    iv(0, 0, "00:00:00");
    iv(2 * 86400000000LL, 24, "2 years 2 days");
    if (failures) { fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    printf("datetime_493_test: all passed\n");
    return 0;
}
