/*
 * Regression test for the "auth error swallowed to a frame letter" defect
 * (see PROTOCOL.md / project history: GSS auth against a user pinned to
 * AUTH LOCAL reported "expected 'R' continuation, got 'E'" and threw away
 * the server's actual ErrorResponse text, turning a one-round diagnosis
 * into four rounds of guessing).
 *
 * This is a unity build (#include the .c directly) so the test can reach
 * the static nz_report_unexpected_frame() helper and a raw smartwire_conn
 * without standing up a real appliance or even a fake TCP listener — a
 * socketpair is enough to exercise the actual byte-reading code path
 * (read_body/read_byte) against a synthetic ErrorResponse frame.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

#include <assert.h>
#include <string.h>
#include <sys/socket.h>

/* Write one ErrorResponse body: [int32 len][text]\0, no leading frame byte
 * (the caller already consumed 'E' before calling nz_report_unexpected_frame,
 * matching every real call site in nz_connect/krb_auth_gss/expect_n). */
static void write_error_body(int fd, const char *msg)
{
    int32_t len = (int32_t)strlen(msg) + 1;   /* NUL included, as the server sends it */
    unsigned char hdr[4] = {
        (unsigned char)(len >> 24), (unsigned char)(len >> 16),
        (unsigned char)(len >> 8), (unsigned char)len
    };
    ssize_t w1 = write(fd, hdr, 4);
    ssize_t w2 = write(fd, msg, (size_t)len);
    assert(w1 == 4 && w2 == len);
}

static void test_surfaces_server_message_and_frame_context(void)
{
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);

    smartwire_conn c;
    memset(&c, 0, sizeof c);
    c.fd = sv[0];

    /* Simulate exactly what the appliance sent live: the AUTH LOCAL refusal
     * text, as the body of an ErrorResponse the driver receives instead of
     * the 'R' continuation it was expecting mid-GSS-auth. */
    const char *server_msg = "authentication method 'GSSAPI' not permitted for user; "
                              "account is pinned to AUTH LOCAL";
    write_error_body(sv[1], server_msg);
    close(sv[1]);

    nz_report_unexpected_frame(&c, "GSS auth", 'R', 'E');

    /* The fix: c->err must contain the SERVER'S OWN WORDING, not just the
     * frame letter 'E'. This is the exact regression — before the fix,
     * every call site here printed only "expected 'R', got 0x45" and threw
     * the message body away unread. */
    assert(strstr(c.err, "AUTH LOCAL") != NULL);
    assert(strstr(c.err, "authentication failed") != NULL);
    /* Frame letter kept as secondary context, per the fix's contract. */
    assert(strstr(c.err, "'E'") != NULL);

    close(sv[0]);
    printf("ok test_surfaces_server_message_and_frame_context: %s\n", c.err);
}

static void test_non_error_frame_falls_back_to_letter_report(void)
{
    /* Any other unexpected byte (not 'E') has no message body to read —
     * confirm the old frame-letter report still applies unchanged, so this
     * fix doesn't regress the "genuinely wrong frame" case. */
    smartwire_conn c;
    memset(&c, 0, sizeof c);
    c.fd = -1;   /* not read from in this branch */

    nz_report_unexpected_frame(&c, "auth", 'R', 'Z');

    assert(strstr(c.err, "expected 'R'") != NULL);
    assert(strstr(c.err, "0x5a") != NULL || strstr(c.err, "0x5A") != NULL);
    printf("ok test_non_error_frame_falls_back_to_letter_report: %s\n", c.err);
}

/* (#29) A load from a missing client file must answer the server with
 * ERROR + int16-length message + int16-length object, then close. */
static void test_load_missing_file_sends_error_frame(void)
{
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    smartwire_conn c;
    memset(&c, 0, sizeof c);
    c.fd = sv[0];

    const char *fname = "/tmp/sw29_no_such_dir/missing.dat";
    unsigned char in[256]; size_t n = 0;
    memset(in, 0, 4); n = 4;                                  /* pad */
    memcpy(in + n, fname, strlen(fname) + 1); n += strlen(fname) + 1;
    unsigned char hv[4] = {0, 0, 0, 1};                       /* host version */
    memcpy(in + n, hv, 4); n += 4;
    unsigned char fmt[4] = {0, 0, 0, 0};                      /* format */
    memcpy(in + n, fmt, 4); n += 4;
    unsigned char bs[4] = {0, 0, 0x40, 0};                    /* block size */
    memcpy(in + n, bs, 4); n += 4;
    assert(write(sv[1], in, n) == (ssize_t)n);
    shutdown(sv[1], SHUT_WR);        /* the server ends the session */

    assert(ext_load_file(&c) == -1);
    assert(c.closed == 1 && c.fd == -1);
    assert(strstr(c.err, "No such file") != NULL);

    unsigned char ver[4], out[512];                           /* client version first */
    assert(read(sv[1], ver, 4) == 4 && memcmp(ver, "\0\0\0\1", 4) == 0);
    ssize_t got = read(sv[1], out, sizeof out);
    assert(got > 0);
    assert(memcmp(out, "\0\0\0\2", 4) == 0);                 /* EXTAB_SOCK_ERROR */
    size_t ml = (size_t)((out[4] << 8) | out[5]);
    assert(ml == strlen(strerror(ENOENT)) && memcmp(out + 6, strerror(ENOENT), ml) == 0);
    size_t ol = (size_t)((out[6 + ml] << 8) | out[7 + ml]);
    assert(ol == strlen(fname) && memcmp(out + 8 + ml, fname, ol) == 0);
    assert((size_t)got == 8 + ml + ol);                       /* nothing else written */

    /* the next call fails at once, not with a hang or a socket error */
    assert(smartwire_query(&c, "SELECT 1") == NULL);
    assert(strstr(c.err, "connection closed") != NULL);
    close(sv[1]);
    printf("ok test_load_missing_file_sends_error_frame: %s\n", c.err);
}

int main(void)
{
    test_surfaces_server_message_and_frame_context();
    test_non_error_frame_falls_back_to_letter_report();
    test_load_missing_file_sends_error_frame();
    printf("ALL OK\n");
    return 0;
}
