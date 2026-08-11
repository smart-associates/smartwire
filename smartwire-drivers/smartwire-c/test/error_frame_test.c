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

int main(void)
{
    test_surfaces_server_message_and_frame_context();
    test_non_error_frame_falls_back_to_letter_report();
    printf("ALL OK\n");
    return 0;
}
