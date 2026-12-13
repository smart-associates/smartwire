/*
 * decode.c: the compiled batch decoder of dbos data rows ('Y' messages) of
 * the SmartWire R driver.
 *
 * The R function .dbos_decode() in R/smartwire.R is the reference. This file
 * gives EXACTLY the same R value for each row: a character vector with one
 * element for each column, NA_character_ for SQL NULL, the same text for
 * each type, and the same encoding mark. test/decode_batch_test.R compares
 * the two on the same bytes with identical().
 *
 * The rule of this file: when it is not sure that it gives the value of the
 * R code, it does not guess. It stops at that row and gives its index back,
 * and the R code decodes that row with .dbos_decode(). That covers every
 * error (a bad UTF-8 byte, a malformed row: the R code makes the error text
 * with the column and the row), every read past the end of the record (the R
 * code reads zero bytes there), a NUL byte in a text value (rawToChar() stops
 * or cuts there), and a time of day whose hours do not fit an R integer.
 * So a fault in this file can make the decode slower, but never make a value
 * or an error different, if the conditions below are right.
 *
 * The file needs no system library: a build without OpenSSL or krb5 has it.
 */
#define R_NO_REMAP
#define STRICT_R_HEADERS
#include <R.h>
#include <Rinternals.h>
#include <R_ext/Utils.h>

#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

/* The dbos type codes (.SW$T_* in R/smartwire.R). */
#define T_DOUBLE 2
#define T_INT 3
#define T_FLOAT 4
#define T_DATE 6
#define T_NUMERIC 7
#define T_TIME 8
#define T_TIMESTAMP 9
#define T_INTERVAL 10
#define T_TIMETZ 11
#define T_BOOL 12
#define T_INT1 13
#define T_BINARY 14
#define T_CHAR 15
#define T_VARCHAR 16
#define T_UNKNOWN 18
#define T_INT2 19
#define T_INT8 20
#define T_VARFIXEDCHAR 21
#define T_GEOMETRY 22
#define T_VARBINARY 23
#define T_NCHAR 25
#define T_NVARCHAR 26
#define T_JSON 30
#define T_JSONB 31
#define T_JSONPATH 32

/* The encodings of CHAR and VARCHAR (con$char_enc) and of JSON (con$json_enc). */
#define ENC_LATIN9 0
#define ENC_LATIN1 1
#define ENC_UTF8 2
#define ENC_AUTO 3

/* The result of the decode of one value. */
#define V_OK 0
#define V_NULL 1
#define V_FALLBACK 2   /* the R code must decode this row */

/* The scratch buffer of one value. The largest value is the hex text of a
 * 64 KiB binary value, or a NCHAR(65536) value: 4 bytes a character plus the
 * pad. A value that would not fit goes to the R code. */
#define SW_SCRATCH (512 * 1024)

typedef struct {
    int nulls;            /* nulls_allowed != 0 */
    int ffs;              /* fixed_fields_size */
    int nf;               /* num_fields */
    int *type, *size, *offset, *phys, *fixed;
} sw_desc;

typedef struct {
    char *buf;
    int len;
    cetype_t ce;
} sw_out;

/* ---- small helpers ------------------------------------------------------- */

static uint32_t le32u(const unsigned char *b) {
    return (uint32_t)b[0] | ((uint32_t)b[1] << 8) | ((uint32_t)b[2] << 16) | ((uint32_t)b[3] << 24);
}
static int32_t le32s(const unsigned char *b) { return (int32_t)le32u(b); }
static int le16u(const unsigned char *b) { return (int)b[0] | ((int)b[1] << 8); }
static int64_t le64s(const unsigned char *b) {
    uint64_t v = (uint64_t)le32u(b) | ((uint64_t)le32u(b + 4) << 32);
    return (int64_t)v;
}
/* Floor division and the matching modulo, as R's %/% and %%. */
static int64_t sw_floordiv(int64_t a, int64_t b) {
    int64_t q = a / b, r = a % b;
    if (r != 0 && ((r < 0) != (b < 0))) q--;
    return q;
}
static int64_t sw_floormod(int64_t a, int64_t b) { return a - sw_floordiv(a, b) * b; }

/* The decimal text of a signed 64-bit integer, with at least `width` digits
 * (zero padded), as sprintf("%0<width>d") gives it. Gives the length. */
static int put_int(char *o, int64_t v, int width) {
    char tmp[32];
    int n = 0, neg = v < 0;
    uint64_t u = neg ? (uint64_t)0 - (uint64_t)v : (uint64_t)v;
    do { tmp[n++] = (char)('0' + (int)(u % 10)); u /= 10; } while (u);
    int len = 0;
    if (neg) o[len++] = '-';
    /* sprintf("%02d", -5) is "-5": the width counts the sign. */
    for (int pad = width - n - neg; pad > 0; pad--) o[len++] = '0';
    while (n) o[len++] = tmp[--n];
    return len;
}

/* ---- text: LATIN9, LATIN1 and strict UTF-8 -------------------------------- */

/* 1 when the bytes are valid UTF-8 (RFC 3629: no overlong form, no surrogate,
 * nothing above U+10FFFF) and hold no NUL byte; *nchar gets the number of
 * characters. R's validUTF8() accepts every such text (the differential test
 * checks that); a text that this function refuses goes to the R code. */
static int utf8_ok(const unsigned char *s, int n, int *nchar) {
    int i = 0, c = 0;
    while (i < n) {
        unsigned b = s[i];
        if (b == 0) return 0;
        if (b < 0x80) { i++; c++; continue; }
        int need;
        unsigned lo = 0x80, hi = 0xBF;
        if (b >= 0xC2 && b <= 0xDF) need = 1;
        else if (b >= 0xE0 && b <= 0xEF) {
            need = 2;
            if (b == 0xE0) lo = 0xA0;
            else if (b == 0xED) hi = 0x9F;
        } else if (b >= 0xF0 && b <= 0xF4) {
            need = 3;
            if (b == 0xF0) lo = 0x90;
            else if (b == 0xF4) hi = 0x8F;
        } else return 0;
        if (i + need >= n) return 0;     /* the sequence ends past the text */
        unsigned b1 = s[i + 1];
        if (b1 < lo || b1 > hi) return 0;
        for (int k = 2; k <= need; k++)
            if ((s[i + k] & 0xC0) != 0x80) return 0;
        i += need + 1;
        c++;
    }
    *nchar = c;
    return 1;
}

/* The UTF-8 form of LATIN9 (ISO 8859-15) or LATIN1 byte b >= 0x80. */
static int latin_high(unsigned b, int latin1, char *o) {
    if (!latin1) {
        unsigned cp = 0;
        switch (b) {
        case 0xA4: o[0] = (char)0xE2; o[1] = (char)0x82; o[2] = (char)0xAC; return 3;
        case 0xA6: cp = 0x160; break;
        case 0xA8: cp = 0x161; break;
        case 0xB4: cp = 0x17D; break;
        case 0xB8: cp = 0x17E; break;
        case 0xBC: cp = 0x152; break;
        case 0xBD: cp = 0x153; break;
        case 0xBE: cp = 0x178; break;
        default: break;
        }
        if (cp) {
            o[0] = (char)(0xC0 | (cp >> 6));
            o[1] = (char)(0x80 | (cp & 0x3F));
            return 2;
        }
    }
    o[0] = (char)(0xC0 | (b >> 6));
    o[1] = (char)(0x80 | (b & 0x3F));
    return 2;
}

/* LATIN9 or LATIN1 bytes as UTF-8 text (.latin9()). A NUL byte goes to the
 * R code (rawToChar() stops or cuts there). *nchar = one character a byte. */
static int latin_text(const unsigned char *s, int n, int latin1, sw_out *out, int *nchar) {
    if (n * 3 > SW_SCRATCH - 8) return V_FALLBACK;
    char *o = out->buf;
    int len = 0;
    for (int i = 0; i < n; i++) {
        unsigned b = s[i];
        if (b == 0) return V_FALLBACK;
        if (b < 0x80) o[len++] = (char)b;
        else len += latin_high(b, latin1, o + len);
    }
    out->len = len;
    out->ce = CE_UTF8;
    *nchar = n;
    return V_OK;
}

/* Strict UTF-8 bytes as text (.sw_utf8_strict()). Not valid: the R code
 * makes the 22021 error with the column and the offset. */
static int utf8_text(const unsigned char *s, int n, sw_out *out, int *nchar) {
    if (n > SW_SCRATCH - 8) return V_FALLBACK;
    if (!utf8_ok(s, n, nchar)) return V_FALLBACK;
    memcpy(out->buf, s, (size_t)n);
    out->len = n;
    out->ce = CE_UTF8;
    return V_OK;
}

/* .sw_char_decode(): CHAR, VARCHAR, VARFIXEDCHAR and the untyped literal. */
static int char_text(const unsigned char *s, int n, int enc, sw_out *out, int *nchar) {
    if (enc == ENC_UTF8) return utf8_text(s, n, out, nchar);
    return latin_text(s, n, enc == ENC_LATIN1, out, nchar);
}

/* .sw_json_decode(). auto: UTF-8 when valid; a text that this file does not
 * accept as UTF-8 goes to the R code, which then picks LATIN9 or UTF-8 by
 * its own check. */
static int json_text(const unsigned char *s, int n, int jenc, sw_out *out) {
    int nc;
    if (jenc == ENC_LATIN9) return latin_text(s, n, 0, out, &nc);
    return utf8_text(s, n, out, &nc);
}

/* Pad the text to `want` characters with spaces (paste0(s, strrep(" ", k))). */
static int pad_to(sw_out *out, int nchar, int want) {
    if (nchar >= want) return V_OK;
    int k = want - nchar;
    if (out->len + k > SW_SCRATCH) return V_FALLBACK;
    memset(out->buf + out->len, ' ', (size_t)k);
    out->len += k;
    return V_OK;
}

/* ---- numbers ---------------------------------------------------------------- */

/* .trim_float(): the shortest "%.<d>g" text that R reads back as the same
 * number (as.numeric(), which is R_strtod()); 17 digits at most for a
 * double, 9 for a single (then the text must read back as the same float).
 * Plain notation between 1e-4 and 1e15: there an exponent form only comes
 * when the number has fewer digits than its integer part, so the plain text
 * is the integer that the text reads back as (format(back, digits = d,
 * scientific = FALSE)). Not finite: format() gives "NA", "NaN", "Inf", "-Inf". */
static int float_text(double v, int single, sw_out *out) {
    char *o = out->buf;
    out->ce = CE_NATIVE;
    if (!R_FINITE(v)) {
        const char *t = R_IsNA(v) ? "NA" : ISNAN(v) ? "NaN" : v > 0 ? "Inf" : "-Inf";
        out->len = (int)strlen(t);
        memcpy(o, t, (size_t)out->len);
        return V_OK;
    }
    int maxd = single ? 9 : 17;
    double back = 0;
    int n = 0;
    for (int d = 1; d <= maxd; d++) {
        n = snprintf(o, 64, "%.*g", d, v);
        if (n <= 0 || n >= 64) return V_FALLBACK;
        back = R_strtod(o, NULL);
        if (single ? ((double)(float)back == v) : (back == v)) break;
    }
    /* A value below 1e-4 that rounds up to 1e-4: C99 prints "0.0001", but
     * R's sprintf() on Windows prints "1e-04". R decodes it on each platform. */
    if (v != 0 && fabs(v) < 1e-4 && !memchr(o, 'e', (size_t)n)) return V_FALLBACK;
    if (memchr(o, 'e', (size_t)n) && fabs(v) >= 1e-4 && fabs(v) < 1e15) {
        if (back != floor(back) || fabs(back) >= 1e16) return V_FALLBACK;
        n = snprintf(o, 64, "%.0f", back);
        if (n <= 0 || n >= 64) return V_FALLBACK;
    }
    out->len = n;
    return V_OK;
}

/* The decimal text of a magnitude in 32-bit words, most significant first
 * (.big_from_words()). Gives the length. */
static int big_text(uint32_t *w, int nw, char *o) {
    char tmp[64];
    int n = 0;
    uint32_t x[4];
    memcpy(x, w, sizeof(uint32_t) * (size_t)nw);
    for (;;) {
        int zero = 1;
        uint64_t rem = 0;
        for (int i = 0; i < nw; i++) {
            uint64_t cur = (rem << 32) | x[i];
            x[i] = (uint32_t)(cur / 1000000000u);
            rem = cur % 1000000000u;
            if (x[i]) zero = 0;
        }
        /* nine digits of this group; the last group has no leading zeros */
        for (int k = 0; k < 9; k++) {
            tmp[n++] = (char)('0' + (int)(rem % 10));
            rem /= 10;
            if (zero && rem == 0) break;
        }
        if (zero) break;
    }
    for (int i = 0; i < n; i++) o[i] = tmp[n - 1 - i];
    return n;
}

/* NUMERIC (.fmt_decimal() of .big_from_words()). */
static int numeric_text(const unsigned char *p, int size, sw_out *out) {
    int prec = (size >> 8) & 0x7F, scale = size & 0xFF;
    int nw = prec <= 9 ? 1 : prec <= 18 ? 2 : 4;
    uint32_t w[4];
    for (int i = 0; i < nw; i++) w[i] = le32u(p + 4 * i);
    int neg = w[0] >= 0x80000000u;
    if (neg) {
        for (int i = 0; i < nw; i++) w[i] = ~w[i];
        for (int i = nw - 1; i >= 0; i--) { w[i] += 1; if (w[i] != 0) break; }
    }
    char digits[64];
    int nd = big_text(w, nw, digits);
    char *o = out->buf;
    int len = 0;
    if (neg) o[len++] = '-';
    if (scale == 0) {
        memcpy(o + len, digits, (size_t)nd);
        len += nd;
    } else {
        /* scale + 1 digits at least: "0.005" */
        int zeros = nd <= scale ? scale + 1 - nd : 0;
        int total = nd + zeros, split = total - scale;
        for (int i = 0; i < total; i++) {
            if (i == split) o[len++] = '.';
            o[len++] = i < zeros ? '0' : digits[i - zeros];
        }
    }
    out->len = len;
    out->ce = CE_NATIVE;
    return V_OK;
}

/* ---- dates and times ---------------------------------------------------------- */

/* PostgreSQL's j2date(), with C division (truncation), as .j2date(). */
static void j2date(int64_t jd, int64_t *y, int64_t *m, int64_t *d) {
    int64_t l = jd + 68569;
    int64_t n = (4 * l) / 146097;
    l = l - (146097 * n + 3) / 4;
    int64_t i = (4000 * (l + 1)) / 1461001;
    l = l + 31 - (1461 * i) / 4;
    int64_t j = (80 * l) / 2447;
    *d = l - (2447 * j) / 80;
    l = j / 11;
    *m = j + 2 - 12 * l;
    *y = 100 * (n - 49) + i + l;
}
#define DATE2J_2000 2451545   /* .date2j(2000, 1, 1) */

/* .fmt_date() without the " BC" (the caller adds it after the time). */
static int date_text(int64_t jd, char *o, int *bc) {
    int64_t y, m, d;
    j2date(jd, &y, &m, &d);
    *bc = y <= 0;
    int len = put_int(o, *bc ? 1 - y : y, 4);
    o[len++] = '-';
    len += put_int(o + len, m, 2);
    o[len++] = '-';
    len += put_int(o + len, d, 2);
    return len;
}

/* .fmt_time_sm(): "HH:MM:SS[.ffffff without trailing zeros]". The hours go
 * through sprintf("%02d") in R, which fails (or gives "NA") outside the R
 * integer range: then -1, and the R code decides. */
static int time_text(int64_t sec, int64_t micro, char *o) {
    int64_t h = sw_floordiv(sec, 3600), mm = sw_floordiv(sw_floormod(sec, 3600), 60), s = sw_floormod(sec, 60);
    if (h > 2147483647 || h < -2147483647) return -1;
    int len = put_int(o, h, 2);
    o[len++] = ':';
    len += put_int(o + len, mm, 2);
    o[len++] = ':';
    len += put_int(o + len, s, 2);
    if (micro != 0) {
        char f[8];
        int64_t u = micro;
        for (int k = 5; k >= 0; k--) { f[k] = (char)('0' + (int)(u % 10)); u /= 10; }
        int keep = 6;
        while (keep > 0 && f[keep - 1] == '0') keep--;
        o[len++] = '.';
        memcpy(o + len, f, (size_t)keep);
        len += keep;
    }
    return len;
}

/* .le64_sm(): microseconds as whole seconds (floor) and microseconds. */
static void le64_sm(const unsigned char *p, int64_t *sec, int64_t *micro) {
    int64_t v = le64s(p);
    *sec = sw_floordiv(v, 1000000);
    *micro = v - *sec * 1000000;
}

static int plural(char *o, int64_t v, const char *one, const char *many, int is_one) {
    int len = put_int(o, v, 0);
    o[len++] = ' ';
    const char *w = is_one ? one : many;
    size_t wl = strlen(w);
    memcpy(o + len, w, wl);
    return len + (int)wl;
}

/* .fmt_interval_sm() */
static int interval_text(int64_t sec, int64_t micro, int32_t months, char *o) {
    int neg = sec < 0;
    if (neg) {
        if (micro > 0) { sec = -sec - 1; micro = 1000000 - micro; }
        else sec = -sec;
    }
    int len = 0, parts = 0;
    if (months != 0) {
        int64_t y = (int64_t)months / 12, m = (int64_t)months - y * 12;
        if (y != 0) { len += plural(o + len, y, "year", "years", y == 1 || y == -1); parts++; }
        if (m != 0) {
            if (parts) o[len++] = ' ';
            len += plural(o + len, m, "mon", "mons", m == 1 || m == -1);
            parts++;
        }
    }
    int64_t days = sw_floordiv(sec, 86400), rem = sec - days * 86400;
    if (days != 0) {
        if (parts) o[len++] = ' ';
        len += plural(o + len, neg ? -days : days, "day", "days", days == 1);
        parts++;
    }
    if (rem != 0 || micro != 0 || !parts) {
        if (parts) o[len++] = ' ';
        if (neg) o[len++] = '-';
        int t = time_text(rem, micro, o + len);
        if (t < 0) return -1;
        len += t;
    }
    return len;
}

/* ---- one row -------------------------------------------------------------------- */

/* .dbos_field_pos(): the record offset of field i, or -1 (the R code then
 * raises its "malformed row" error). */
static int64_t field_pos(const sw_desc *d, const unsigned char *rec, int rl, int i) {
    if (d->fixed[i]) return d->offset[i];
    int64_t p = d->ffs;
    int k = d->offset[i];
    if (k < 0 || k > d->nf) return -1;
    while (k > 0) {
        if (p < 0 || p + 2 > rl) return -1;
        int len = le16u(rec + p);
        if (len < 2) return -1;
        p += (len % 2 == 0) ? len : len + 1;
        k--;
    }
    return p;
}

/* The bytes of a varying value at pos: [u16 length incl. itself][bytes].
 * *n < 0 means "empty" in the R code too (len <= 0 gives ""). */
#define NEED(k) do { if (pos < 0 || pos + (int64_t)(k) > rl) return V_FALLBACK; } while (0)

static int decode_value(const sw_desc *d, const unsigned char *rec, int rl, int i,
                        int enc, int jenc, sw_out *out) {
    int t = d->type[i];
    int flen = d->size[i];
    if (d->nulls) {
        int ph = d->phys[i];
        if (ph < 0 || 2 + ph / 8 >= rl) return V_FALLBACK;
        if ((rec[2 + ph / 8] >> (ph % 8)) & 1) return V_NULL;
    }
    int64_t pos = field_pos(d, rec, rl, i);
    if (pos < 0) return V_FALLBACK;
    const unsigned char *p = rec + pos;
    char *o = out->buf;
    out->ce = CE_NATIVE;
    int nc = 0, r;
    switch (t) {
    case T_INT1: {
        NEED(1);
        out->len = put_int(o, (int8_t)p[0], 0);
        return V_OK;
    }
    case T_INT2: {
        NEED(2);
        out->len = put_int(o, (int16_t)le16u(p), 0);
        return V_OK;
    }
    case T_INT: {
        NEED(4);
        out->len = put_int(o, le32s(p), 0);
        return V_OK;
    }
    case T_INT8: {
        NEED(8);
        out->len = put_int(o, le64s(p), 0);
        return V_OK;
    }
    case T_DOUBLE: {
        NEED(8);
        uint64_t u = (uint64_t)le32u(p) | ((uint64_t)le32u(p + 4) << 32);
        double v;
        memcpy(&v, &u, sizeof v);
        return float_text(v, 0, out);
    }
    case T_FLOAT: {
        NEED(4);
        uint32_t u = le32u(p);
        float f;
        memcpy(&f, &u, sizeof f);
        return float_text((double)f, 1, out);
    }
    case T_BOOL: {
        NEED(1);
        const char *s = p[0] == 0 ? "false" : "true";
        out->len = (int)strlen(s);
        memcpy(o, s, (size_t)out->len);
        return V_OK;
    }
    case T_CHAR: {
        /* R slices pos+1 .. pos+flen; flen 0 would slice backwards. */
        if (flen < 1) return V_FALLBACK;
        NEED(flen);
        return char_text(p, flen, enc, out, &nc);
    }
    case T_DATE:
    case T_NUMERIC:
    case T_TIME:
    case T_TIMESTAMP:
    case T_INTERVAL:
    case T_TIMETZ:
        break;   /* fixed types: below */
    case T_VARCHAR:
    case T_VARFIXEDCHAR:
    case T_UNKNOWN:
    case T_JSON:
    case T_JSONB:
    case T_JSONPATH:
    case T_NCHAR:
    case T_NVARCHAR:
    case T_BINARY:
    case T_VARBINARY:
    case T_GEOMETRY:
    default: {
        NEED(2);
        int len = le16u(p) - 2;
        const unsigned char *v = p + 2;
        if (len > 0) NEED(2 + len);
        if (t == T_VARCHAR || t == T_VARFIXEDCHAR || t == T_UNKNOWN) {
            if (len > 0) {
                r = char_text(v, len, enc, out, &nc);
                if (r != V_OK) return r;
            } else { out->len = 0; nc = 0; }
            if (t == T_VARFIXEDCHAR) return pad_to(out, nc, flen);
            return V_OK;
        }
        if (t == T_JSON || t == T_JSONB || t == T_JSONPATH) {
            if (len <= 0) { out->len = 0; return V_OK; }
            return json_text(v, len, jenc, out);
        }
        if (t == T_BINARY || t == T_VARBINARY || t == T_GEOMETRY) {
            if (len <= 0) { out->len = 0; return V_OK; }
            if (2 * len > SW_SCRATCH) return V_FALLBACK;
            static const char hx[] = "0123456789abcdef";
            for (int k = 0; k < len; k++) {
                o[2 * k] = hx[v[k] >> 4];
                o[2 * k + 1] = hx[v[k] & 15];
            }
            out->len = 2 * len;
            return V_OK;
        }
        /* NCHAR, NVARCHAR and any other type code: strict UTF-8 */
        if (len > 0) {
            r = utf8_text(v, len, out, &nc);
            if (r != V_OK) return r;
        } else { out->len = 0; nc = 0; }
        if (t == T_NCHAR) return pad_to(out, nc, flen);
        return V_OK;
    }
    }
    /* the fixed types of dates, times and numbers */
    int bc = 0, len = 0;
    int64_t sec, micro;
    switch (t) {
    case T_DATE:
        NEED(4);
        len = date_text((int64_t)le32s(p) + DATE2J_2000, o, &bc);
        if (bc) { memcpy(o + len, " BC", 3); len += 3; }
        break;
    case T_TIME:
        NEED(8);
        le64_sm(p, &sec, &micro);
        len = time_text(sec, micro, o);
        if (len < 0) return V_FALLBACK;
        break;
    case T_TIMESTAMP: {
        NEED(8);
        le64_sm(p, &sec, &micro);
        int64_t days = sw_floordiv(sec, 86400);
        len = date_text(days + DATE2J_2000, o, &bc);
        o[len++] = ' ';
        int tl = time_text(sec - days * 86400, micro, o + len);
        if (tl < 0) return V_FALLBACK;
        len += tl;
        if (bc) { memcpy(o + len, " BC", 3); len += 3; }
        break;
    }
    case T_INTERVAL:
        NEED(12);
        le64_sm(p, &sec, &micro);
        len = interval_text(sec, micro, le32s(p + 8), o);
        if (len < 0) return V_FALLBACK;
        break;
    case T_TIMETZ: {
        NEED(12);
        le64_sm(p, &sec, &micro);
        int64_t zone = le32s(p + 8);
        len = time_text(sec, micro, o);
        if (len < 0) return V_FALLBACK;
        int64_t az = zone < 0 ? -zone : zone;
        o[len++] = zone <= 0 ? '+' : '-';
        len += put_int(o + len, az / 3600, 2);
        int64_t zm = (az % 3600) / 60;
        if (zm != 0) { o[len++] = ':'; len += put_int(o + len, zm, 2); }
        break;
    }
    case T_NUMERIC: {
        int prec = (flen >> 8) & 0x7F;
        NEED(prec <= 9 ? 4 : prec <= 18 ? 8 : 16);
        return numeric_text(p, flen, out);
    }
    default:
        return V_FALLBACK;
    }
    out->len = len;
    return V_OK;
}

/* ---- the R entry point ---------------------------------------------------------- */

static int *int_field(SEXP d, const char *name, int n, int is_logical) {
    SEXP names = Rf_getAttrib(d, R_NamesSymbol);
    for (R_xlen_t k = 0; k < XLENGTH(d); k++) {
        if (strcmp(CHAR(STRING_ELT(names, k)), name) != 0) continue;
        SEXP x = VECTOR_ELT(d, k);
        if (XLENGTH(x) != n) Rf_error("smartwire internal: descriptor field %s has the wrong length", name);
        int *o = (int *)R_alloc((size_t)(n > 0 ? n : 1), sizeof(int));
        for (int i = 0; i < n; i++) {
            double v;
            if (TYPEOF(x) == INTSXP || (is_logical && TYPEOF(x) == LGLSXP))
                v = TYPEOF(x) == INTSXP ? INTEGER(x)[i] : LOGICAL(x)[i];
            else if (TYPEOF(x) == REALSXP) v = REAL(x)[i];
            else Rf_error("smartwire internal: descriptor field %s has the wrong type", name);
            if (ISNAN(v) || v < -2147483647.0 || v > 2147483647.0 || v != floor(v))
                Rf_error("smartwire internal: descriptor field %s is not a whole number", name);
            o[i] = (int)v;
        }
        return o;
    }
    Rf_error("smartwire internal: descriptor field %s is missing", name);
    return NULL;
}

static double num_field(SEXP d, const char *name) {
    SEXP names = Rf_getAttrib(d, R_NamesSymbol);
    for (R_xlen_t k = 0; k < XLENGTH(d); k++)
        if (strcmp(CHAR(STRING_ELT(names, k)), name) == 0) return Rf_asReal(VECTOR_ELT(d, k));
    Rf_error("smartwire internal: descriptor field %s is missing", name);
    return 0;
}

static int enc_code(SEXP x, int json) {
    if (x == R_NilValue) return json ? ENC_AUTO : ENC_LATIN9;   /* the R defaults */
    if (TYPEOF(x) != STRSXP || XLENGTH(x) != 1) Rf_error("smartwire internal: bad encoding");
    const char *s = CHAR(STRING_ELT(x, 0));
    if (strcmp(s, "latin9") == 0) return ENC_LATIN9;
    if (!json && strcmp(s, "latin1") == 0) return ENC_LATIN1;
    if (strcmp(s, "utf8") == 0) return ENC_UTF8;
    if (json && strcmp(s, "auto") == 0) return ENC_AUTO;
    return -1;   /* the R code raises its "internal error" text */
}

/* sw_r_dbos_rows(desc, bodies, from, ncols, enc, json_enc): decode the 'Y'
 * message bodies bodies[[from]], bodies[[from + 1]], ... (a list of raw
 * vectors). The result is list(rows, stop): rows holds one character vector
 * a row; stop is NA when every row is decoded, else the index (in bodies) of
 * the row that the R code must decode (.dbos_decode()); rows then holds the
 * rows before it. The rows after `stop` are not decoded. */
SEXP sw_r_dbos_rows(SEXP desc, SEXP bodies, SEXP from_, SEXP ncols_, SEXP enc_, SEXP jenc_)
{
    if (TYPEOF(desc) != VECSXP) Rf_error("smartwire internal: desc must be a list");
    if (TYPEOF(bodies) != VECSXP) Rf_error("smartwire internal: bodies must be a list");
    int from = Rf_asInteger(from_), cols = Rf_asInteger(ncols_);
    R_xlen_t nb = XLENGTH(bodies);
    if (from == NA_INTEGER || from < 1 || cols == NA_INTEGER || cols < 0)
        Rf_error("smartwire internal: bad from or ncols");
    sw_desc d;
    d.nf = (int)num_field(desc, "num_fields");
    if (d.nf < 0) d.nf = 0;
    d.nulls = num_field(desc, "nulls_allowed") != 0;
    d.ffs = (int)num_field(desc, "fixed_fields_size");
    d.type = int_field(desc, "type", d.nf, 0);
    d.size = int_field(desc, "size", d.nf, 0);
    d.offset = int_field(desc, "offset", d.nf, 0);
    d.phys = int_field(desc, "phys", d.nf, 0);
    d.fixed = int_field(desc, "fixed", d.nf, 1);
    int enc = enc_code(enc_, 0), jenc = enc_code(jenc_, 1);
    int ndec = cols < d.nf ? cols : d.nf;
    sw_out out;
    out.buf = R_alloc(SW_SCRATCH + 64, 1);

    R_xlen_t want = from <= nb ? nb - from + 1 : 0;
    SEXP rows = PROTECT(Rf_allocVector(VECSXP, want));
    R_xlen_t done = 0, stop = -1;
    /* An unknown encoding value: every row goes to the R code, which raises. */
    if (enc < 0 || jenc < 0) stop = from;
    for (R_xlen_t b = from - 1; stop < 0 && b < nb; b++) {
        SEXP body = VECTOR_ELT(bodies, b);
        if (TYPEOF(body) != RAWSXP) Rf_error("smartwire internal: a body is not raw");
        const unsigned char *bp = RAW(body);
        R_xlen_t bl = XLENGTH(body);
        if (bl < 4) { stop = b + 1; break; }
        int64_t rl = ((int64_t)bp[0] << 24) | ((int64_t)bp[1] << 16) | ((int64_t)bp[2] << 8) | bp[3];
        if (rl >= 2147483648LL) rl -= 4294967296LL;
        if (rl < 1 || rl > bl - 4) { stop = b + 1; break; }
        const unsigned char *rec = bp + 4;
        SEXP row = PROTECT(Rf_allocVector(STRSXP, cols));
        for (int i = 0; i < cols; i++) SET_STRING_ELT(row, i, NA_STRING);
        int ok = 1;
        for (int i = 0; i < ndec; i++) {
            int r = decode_value(&d, rec, (int)rl, i, enc, jenc, &out);
            if (r == V_NULL) continue;
            if (r != V_OK) { ok = 0; break; }
            SET_STRING_ELT(row, i, Rf_mkCharLenCE(out.buf, out.len, out.ce));
        }
        if (!ok) { UNPROTECT(1); stop = b + 1; break; }
        SET_VECTOR_ELT(rows, done++, row);
        UNPROTECT(1);
    }
    if (done < want) rows = Rf_xlengthgets(rows, done);
    PROTECT(rows);
    SEXP res = PROTECT(Rf_allocVector(VECSXP, 2));
    SET_VECTOR_ELT(res, 0, rows);
    SET_VECTOR_ELT(res, 1, Rf_ScalarInteger(stop < 0 ? NA_INTEGER : (int)stop));
    SEXP nm = PROTECT(Rf_allocVector(STRSXP, 2));
    SET_STRING_ELT(nm, 0, Rf_mkChar("rows"));
    SET_STRING_ELT(nm, 1, Rf_mkChar("stop"));
    Rf_setAttrib(res, R_NamesSymbol, nm);
    UNPROTECT(4);
    return res;
}

/* sw_r_rows_frame(rows, ncol): the columns of a data frame from a list of
 * row vectors (.sw_frame()): a list of ncol character vectors. NULL when a
 * row is not a character vector of ncol elements: .sw_frame() then takes
 * its R path (rbind() recycles such a row). */
SEXP sw_r_rows_frame(SEXP rows, SEXP ncol_)
{
    if (TYPEOF(rows) != VECSXP) return R_NilValue;
    int ncol = Rf_asInteger(ncol_);
    if (ncol == NA_INTEGER || ncol < 1) return R_NilValue;
    R_xlen_t n = XLENGTH(rows);
    for (R_xlen_t r = 0; r < n; r++) {
        SEXP row = VECTOR_ELT(rows, r);
        if (TYPEOF(row) != STRSXP || XLENGTH(row) != ncol) return R_NilValue;
    }
    SEXP cols = PROTECT(Rf_allocVector(VECSXP, ncol));
    for (int c = 0; c < ncol; c++) SET_VECTOR_ELT(cols, c, Rf_allocVector(STRSXP, n));
    for (R_xlen_t r = 0; r < n; r++) {
        SEXP row = VECTOR_ELT(rows, r);
        for (int c = 0; c < ncol; c++)
            SET_STRING_ELT(VECTOR_ELT(cols, c), r, STRING_ELT(row, c));
    }
    UNPROTECT(1);
    return cols;
}
