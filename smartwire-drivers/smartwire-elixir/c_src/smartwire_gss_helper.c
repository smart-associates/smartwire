/*
 * smartwire-gss-helper: the Kerberos side of the SmartWire Elixir driver (#1072).
 *
 * The Elixir driver starts this program as an Erlang Port. The program makes
 * the Kerberos AP-REQ for the NPS service with the system GSSAPI library and
 * the ticket cache of the user, and checks the AP-REP of the server (mutual
 * authentication). The Elixir driver sends and receives the tokens on its own
 * socket. This program opens no socket and reads no password.
 *
 * WHY a helper: Erlang and Elixir have no maintained GSSAPI initiator that
 * reads an MIT ticket cache. The exchange is the one of libsmartwire
 * (smartwire-c/src/smartwire.c, krb_auth_sendauth): the same GSSAPI calls,
 * the same token surgery, the same hard rule that the server must prove its
 * identity.
 *
 * Protocol on stdin and stdout: frames of a 4-byte big-endian length and a
 * body (Erlang {packet, 4}). The first byte of a body is the command.
 *
 *   request  'I' <host>      make the AP-REQ for the service netezza@<host>
 *   answer   'T' <AP-REQ>    the bare AP-REQ (tag 0x6e), no GSS wrapper
 *   request  'R' <AP-REP>    check the bare AP-REP (tag 0x6f) of the server
 *   answer   'O'             the server proved its identity
 *   answer   'E' <text>      a failure, with the reason; the login must stop
 *
 * Build (no Kerberos headers needed; the library is loaded at run time):
 *   cc -O2 -Wall -Wextra -o smartwire-gss-helper smartwire_gss_helper.c -ldl
 */
#include <dlfcn.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* The GSSAPI v2 C bindings (RFC 2744), restated: no krb5 header is a build
 * dependency. These layouts are those of MIT krb5 and Heimdal. */
typedef uint32_t sw_om32;
typedef struct { size_t length; void *value; } sw_gbuf;
/* Apple's GSS.framework builds with #pragma pack(2) on Intel macOS. */
#if defined(__APPLE__) && defined(__x86_64__)
#pragma pack(push, 2)
#endif
typedef struct { sw_om32 length; void *elements; } sw_goid_desc;
#if defined(__APPLE__) && defined(__x86_64__)
#pragma pack(pop)
#endif
typedef sw_goid_desc *sw_goid;
typedef void *sw_gname;
typedef void *sw_gctx;

enum {
    SW_GSS_MUTUAL_FLAG = 2,
    SW_GSS_CONTINUE_NEEDED = 1,
    SW_GSS_ERROR_MASK = 0xFFFF0000u,
    SW_GSS_CODE = 1, SW_MECH_CODE = 2
};

#define MAX_FRAME (1u << 20)

static const unsigned char SW_OID_KRB5[] =      /* 1.2.840.113554.1.2.2 */
    { 0x2a,0x86,0x48,0x86,0xf7,0x12,0x01,0x02,0x02 };
static const unsigned char SW_OID_HOSTSVC[] =   /* 1.2.840.113554.1.2.1.4 */
    { 0x2a,0x86,0x48,0x86,0xf7,0x12,0x01,0x02,0x01,0x04 };

typedef struct {
    void *lib;
    sw_om32 (*import_name)(sw_om32 *, sw_gbuf *, sw_goid, sw_gname *);
    sw_om32 (*init_sec_context)(sw_om32 *, void *, sw_gctx *, sw_gname, sw_goid,
                                sw_om32, sw_om32, void *, sw_gbuf *, sw_goid *,
                                sw_gbuf *, sw_om32 *, sw_om32 *);
    sw_om32 (*delete_sec_context)(sw_om32 *, sw_gctx *, sw_gbuf *);
    sw_om32 (*release_name)(sw_om32 *, sw_gname *);
    sw_om32 (*release_buffer)(sw_om32 *, sw_gbuf *);
    sw_om32 (*display_status)(sw_om32 *, sw_om32, int, sw_goid, sw_om32 *, sw_gbuf *);
} sw_gssapi;

static sw_gssapi GSSAPI;
static char ERR[1024];

static void set_err(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(ERR, sizeof ERR, fmt, ap);
    va_end(ap);
}

/* Only absolute paths on macOS: dyld searches the current directory for a
 * bare name. glibc never searches the current directory. */
static const char *const candidates[] = {
#if defined(__APPLE__)
    "/System/Library/Frameworks/GSS.framework/GSS",
    "/opt/homebrew/opt/krb5/lib/libgssapi_krb5.2.2.dylib",
    "/usr/local/opt/krb5/lib/libgssapi_krb5.2.2.dylib",
#else
    "/usr/lib64/libgssapi_krb5.so.2",
    "/usr/lib/x86_64-linux-gnu/libgssapi_krb5.so.2",
    "/usr/lib/aarch64-linux-gnu/libgssapi_krb5.so.2",
    "/usr/lib/libgssapi_krb5.so.2",
    "libgssapi_krb5.so.2",
    "libgssapi_krb5.so",
    "libgssapi.so.3",
#endif
    NULL
};

static int krb_load(void)
{
    if (GSSAPI.lib) return 0;
    void *h = NULL;
    for (size_t i = 0; !h && candidates[i]; i++)
        h = dlopen(candidates[i], RTLD_LAZY);
    if (!h) {
        const char *why = dlerror();   /* read once: the call clears it */
        set_err("the system GSSAPI library could not be loaded (%s); install it "
                "(RHEL: krb5-libs; Debian and Ubuntu: libgssapi-krb5-2)",
                why ? why : "dlopen failed");
        return -1;
    }
    sw_gssapi g;
    memset(&g, 0, sizeof g);
    g.lib = h;
    *(void **)&g.import_name        = dlsym(h, "gss_import_name");
    *(void **)&g.init_sec_context   = dlsym(h, "gss_init_sec_context");
    *(void **)&g.delete_sec_context = dlsym(h, "gss_delete_sec_context");
    *(void **)&g.release_name       = dlsym(h, "gss_release_name");
    *(void **)&g.release_buffer     = dlsym(h, "gss_release_buffer");
    *(void **)&g.display_status     = dlsym(h, "gss_display_status");
    if (!g.import_name || !g.init_sec_context || !g.delete_sec_context ||
        !g.release_name || !g.release_buffer || !g.display_status) {
        dlclose(h);
        set_err("the loaded GSSAPI library has no standard gss_* entry points");
        return -1;
    }
    GSSAPI = g;
    return 0;
}

static void status_text(sw_om32 code, int type, char *out, size_t outlen)
{
    sw_om32 ctxid = 0, minor = 0;
    size_t used = 0;
    out[0] = 0;
    do {
        sw_gbuf msg = {0, NULL};
        if (GSSAPI.display_status(&minor, code, type, NULL, &ctxid, &msg) & SW_GSS_ERROR_MASK)
            return;
        if (msg.value && used + msg.length + 2 < outlen) {
            if (used) { out[used++] = ';'; out[used++] = ' '; }
            memcpy(out + used, msg.value, msg.length);
            used += msg.length;
            out[used] = 0;
        }
        GSSAPI.release_buffer(&minor, &msg);
    } while (ctxid);
}

/* The message that an operator needs: the common causes get the action. */
static int krb_fail(const char *what, sw_om32 maj, sw_om32 min)
{
    char gtext[256], mtext[256];
    status_text(maj, SW_GSS_CODE, gtext, sizeof gtext);
    status_text(min, SW_MECH_CODE, mtext, sizeof mtext);
    if (strstr(mtext, "credentials cache") || strstr(mtext, "No credentials") ||
        strstr(gtext, "No credentials") || strstr(mtext, "not found in cache"))
        set_err("no Kerberos ticket: run kinit and try again (%s: %s)", what, mtext);
    else if (strstr(mtext, "expired") || strstr(gtext, "expired"))
        set_err("the Kerberos ticket expired: run kinit and try again (%s: %s)", what, mtext);
    else if (strstr(mtext, "Server not found"))
        set_err("the service principal netezza/<host> is not in the KDC: the host must be "
                "the server name exactly as it is in the keytab of the server (%s: %s)", what, mtext);
    else if (strstr(mtext, "Clock skew"))
        set_err("the clock difference between this host and the KDC is too great (%s: %s)", what, mtext);
    else
        set_err("%s failed: %s / %s", what, gtext, mtext);
    return -1;
}

typedef struct { sw_gctx ctx; sw_gname target; } krb_state;

static int krb_begin(const char *host, krb_state *k)
{
    if (krb_load()) return -1;
    char spn[600];
    snprintf(spn, sizeof spn, "netezza@%s", host);   /* host-based service form */
    sw_gbuf nb;
    nb.value = spn;
    nb.length = strlen(spn);
    sw_goid_desc hostsvc = { (sw_om32)sizeof SW_OID_HOSTSVC, (void *)SW_OID_HOSTSVC };
    sw_om32 maj, min;
    maj = GSSAPI.import_name(&min, &nb, &hostsvc, &k->target);
    if (maj & SW_GSS_ERROR_MASK) return krb_fail("the import of the service name", maj, min);
    return 0;
}

/* One init_sec_context step. *out is malloc'd; the caller frees it. */
static int krb_step(krb_state *k, const unsigned char *in, size_t inlen,
                    unsigned char **out, size_t *outlen, int *complete, sw_om32 *ret_flags)
{
    sw_gbuf inbuf = { inlen, (void *)in }, outbuf = {0, NULL};
    sw_om32 maj, min, flags = 0, ignore;
    sw_goid_desc krb5 = { (sw_om32)sizeof SW_OID_KRB5, (void *)SW_OID_KRB5 };
    *out = NULL; *outlen = 0;
    maj = GSSAPI.init_sec_context(&min, NULL, &k->ctx, k->target, &krb5,
                                  SW_GSS_MUTUAL_FLAG, 0, NULL,
                                  inlen ? &inbuf : NULL, NULL, &outbuf, &flags, NULL);
    if (maj & SW_GSS_ERROR_MASK) {
        if (outbuf.value) GSSAPI.release_buffer(&ignore, &outbuf);
        return krb_fail("the Kerberos context step", maj, min);
    }
    if (outbuf.length) {
        *out = malloc(outbuf.length);
        if (*out) { memcpy(*out, outbuf.value, outbuf.length); *outlen = outbuf.length; }
    }
    if (outbuf.value) GSSAPI.release_buffer(&ignore, &outbuf);
    if (outbuf.length && !*out) { set_err("out of memory"); return -1; }
    *complete = (maj & SW_GSS_CONTINUE_NEEDED) ? 0 : 1;
    if (ret_flags) *ret_flags = flags;
    return 0;
}

static void krb_end(krb_state *k)
{
    sw_om32 ignore;
    if (k->ctx) GSSAPI.delete_sec_context(&ignore, &k->ctx, NULL);
    if (k->target) GSSAPI.release_name(&ignore, &k->target);
    k->ctx = NULL;
    k->target = NULL;
}

/* One BER definite length. -1 for a cut or an indefinite length. */
static long asn1_len(const unsigned char *b, size_t n, size_t *pos)
{
    if (*pos >= n) return -1;
    unsigned first = b[(*pos)++];
    if (!(first & 0x80)) return (long)first;
    unsigned cnt = first & 0x7F;
    if (cnt == 0 || cnt > 4 || *pos + cnt > n) return -1;
    long len = 0;
    while (cnt--) len = (len << 8) | b[(*pos)++];
    return len;
}

/* The bare AP-REQ inside a GSS InitialContextToken:
 *   0x60 <len> 06 <oid len> <mech OID> <2-byte token id> <AP-REQ> */
static int strip_gss(const unsigned char *tok, size_t n, const unsigned char **ap, size_t *aplen)
{
    size_t p = 1;
    if (n < 2 || tok[0] != 0x60) { set_err("the GSS token does not start with 0x60"); return -1; }
    if (asn1_len(tok, n, &p) < 0) { set_err("the GSS token has a bad length"); return -1; }
    if (p >= n || tok[p] != 0x06) { set_err("the GSS token has no mechanism OID"); return -1; }
    p++;
    long oidlen = asn1_len(tok, n, &p);
    if (oidlen < 0 || p + (size_t)oidlen + 2 >= n) { set_err("the GSS token is cut"); return -1; }
    p += (size_t)oidlen + 2;
    if (tok[p] != 0x6e) {
        set_err("the stripped token starts with 0x%02x, not the AP-REQ tag 0x6e", tok[p]);
        return -1;
    }
    *ap = tok + p;
    *aplen = n - p;
    return 0;
}

/* The bare AP-REP of the server as a GSS token, so that init_sec_context can
 * finish the mutual authentication with it. */
static unsigned char *wrap_gss(const unsigned char *ap, size_t n, size_t *outlen)
{
    static const unsigned char tokid[2] = { 0x02, 0x00 };   /* AP-REP, RFC 1964 */
    size_t inner = 2 + sizeof SW_OID_KRB5 + sizeof tokid + n;
    unsigned char lenb[5];
    size_t lenn;
    if (inner < 0x80) { lenb[0] = (unsigned char)inner; lenn = 1; }
    else if (inner <= 0xFF) { lenb[0] = 0x81; lenb[1] = (unsigned char)inner; lenn = 2; }
    else if (inner <= 0xFFFF) { lenb[0] = 0x82; lenb[1] = (unsigned char)(inner >> 8); lenb[2] = (unsigned char)inner; lenn = 3; }
    else { lenb[0] = 0x83; lenb[1] = (unsigned char)(inner >> 16); lenb[2] = (unsigned char)(inner >> 8); lenb[3] = (unsigned char)inner; lenn = 4; }
    unsigned char *out = malloc(1 + lenn + inner);
    if (!out) return NULL;
    size_t p = 0;
    out[p++] = 0x60;
    memcpy(out + p, lenb, lenn); p += lenn;
    out[p++] = 0x06;
    out[p++] = (unsigned char)sizeof SW_OID_KRB5;
    memcpy(out + p, SW_OID_KRB5, sizeof SW_OID_KRB5); p += sizeof SW_OID_KRB5;
    memcpy(out + p, tokid, sizeof tokid); p += sizeof tokid;
    memcpy(out + p, ap, n); p += n;
    *outlen = p;
    return out;
}

/* ---- the frames ---------------------------------------------------------- */

/* A short read on a pipe is not the end: read until n bytes or EOF. */
static int read_all(unsigned char *buf, size_t n)
{
    size_t got = 0;
    while (got < n) {
        ssize_t r = read(0, buf + got, n - got);
        if (r == 0) return -1;
        if (r < 0) return -1;
        got += (size_t)r;
    }
    return 0;
}

static int write_all(const unsigned char *buf, size_t n)
{
    size_t done = 0;
    while (done < n) {
        ssize_t w = write(1, buf + done, n - done);
        if (w <= 0) return -1;
        done += (size_t)w;
    }
    return 0;
}

static int send_frame(char type, const unsigned char *body, size_t n)
{
    unsigned char hdr[5];
    uint32_t len = (uint32_t)(n + 1);
    hdr[0] = (unsigned char)(len >> 24); hdr[1] = (unsigned char)(len >> 16);
    hdr[2] = (unsigned char)(len >> 8);  hdr[3] = (unsigned char)len;
    hdr[4] = (unsigned char)type;
    if (write_all(hdr, 5)) return -1;
    return n ? write_all(body, n) : 0;
}

static int send_err(void)
{
    return send_frame('E', (const unsigned char *)ERR, strlen(ERR));
}

int main(void)
{
    krb_state k;
    int have_ctx = 0;
    memset(&k, 0, sizeof k);

    for (;;) {
        unsigned char hdr[4];
        if (read_all(hdr, 4)) break;                 /* the driver closed the port */
        uint32_t len = ((uint32_t)hdr[0] << 24) | ((uint32_t)hdr[1] << 16) |
                       ((uint32_t)hdr[2] << 8) | hdr[3];
        if (len < 1 || len > MAX_FRAME) return 2;
        unsigned char *body = malloc((size_t)len + 1);
        if (!body) return 2;
        if (read_all(body, len)) { free(body); break; }
        body[len] = 0;

        if (body[0] == 'I') {
            if (have_ctx) { krb_end(&k); have_ctx = 0; }
            const char *host = (const char *)body + 1;
            if (len < 2 || len > 256 || strlen(host) != len - 1) {
                set_err("the host name is empty, too long or holds a NUL byte");
                send_err();
            } else if (krb_begin(host, &k)) {
                send_err();
            } else {
                unsigned char *tok = NULL;
                size_t toklen = 0;
                int complete = 0;
                const unsigned char *ap;
                size_t aplen;
                have_ctx = 1;
                if (krb_step(&k, NULL, 0, &tok, &toklen, &complete, NULL) ||
                    strip_gss(tok, toklen, &ap, &aplen)) {
                    krb_end(&k);
                    have_ctx = 0;
                    send_err();
                } else {
                    send_frame('T', ap, aplen);
                }
                free(tok);
            }
        } else if (body[0] == 'R') {
            /* The AP-REP is the ONLY proof that the peer holds the service
             * key. A failed check, an incomplete context or a missing mutual
             * flag is a failure: the driver must refuse the connection. */
            if (!have_ctx) {
                set_err("an AP-REP came before an AP-REQ was made");
                send_err();
            } else if (len < 2 || body[1] != 0x6f) {
                set_err("the server answer is not a bare AP-REP (tag 0x6f): %u bytes, first byte 0x%02x",
                        (unsigned)(len - 1), len > 1 ? body[1] : 0);
                krb_end(&k);
                have_ctx = 0;
                send_err();
            } else {
                size_t wraplen = 0, morelen = 0;
                unsigned char *more = NULL;
                unsigned char *wrapped = wrap_gss(body + 1, len - 1, &wraplen);
                int complete = 0;
                sw_om32 flags = 0;
                int serr = wrapped ? krb_step(&k, wrapped, wraplen, &more, &morelen, &complete, &flags) : -1;
                if (!wrapped) set_err("out of memory");
                free(more);
                free(wrapped);
                krb_end(&k);
                have_ctx = 0;
                if (serr) {
                    char why[sizeof ERR];
                    memcpy(why, ERR, sizeof why);
                    why[sizeof why - 1] = 0;
                    snprintf(ERR, sizeof ERR, "the AP-REP of the server failed the mutual "
                             "authentication check, so the server did not prove its identity (%.800s)", why);
                    send_err();
                } else if (!complete || !(flags & SW_GSS_MUTUAL_FLAG)) {
                    set_err("mutual authentication did not complete after the AP-REP of the server "
                            "(complete=%d, mutual=%d), so the server did not prove its identity",
                            complete, (flags & SW_GSS_MUTUAL_FLAG) ? 1 : 0);
                    send_err();
                } else {
                    send_frame('O', NULL, 0);
                }
            }
        } else {
            set_err("unknown request 0x%02x", body[0]);
            send_err();
        }
        free(body);
    }
    if (have_ctx) krb_end(&k);
    return 0;
}
