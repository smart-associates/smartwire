/*
 * Regression test for #42: when the caller asks for Kerberos, the server
 * must prove its identity.
 *   1. sendauth (code 2): an AP-REP that fails verification is fatal.
 *   2. GSS (code 7): AUTH_OK is accepted only once the context is complete
 *      with the mutual flag.
 *   3. AUTH_OK (code 0) with no Kerberos exchange at all is fatal.
 *
 * Unity build (#include the .c). No KDC is needed: the process-wide GSSAPI
 * function table is preloaded with stubs, so krb_load() never dlopens the
 * real library, and the stub init_sec_context plays the client mechanism.
 * The server side is a socketpair (cases 1, 2) or a forked loopback fake
 * server (case 3, through the public smartwire_connect_kerberos entry point).
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

#include <arpa/inet.h>
#include <assert.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/wait.h>

/* ---- GSSAPI stubs ---------------------------------------------------------- */

enum { STEP_GOOD, STEP_BAD_APREP, STEP_NO_MUTUAL };
static int g_mode;
static int g_calls;

static sw_om32 st_import_name(sw_om32 *min, sw_gbuf *b, sw_goid o, sw_gname *n)
{ (void)b; (void)o; *min = 0; *n = (sw_gname)1; return 0; }

/* First leg: a GSS InitialContextToken around a bare AP-REQ (0x6e), with
 * CONTINUE_NEEDED. Second leg (the server's token): per g_mode. */
static sw_om32 st_init_sec_context(sw_om32 *min, void *cred, sw_gctx *ctx, sw_gname t,
                                   sw_goid mech, sw_om32 req, sw_om32 tr, void *chan,
                                   sw_gbuf *in, sw_goid *amech, sw_gbuf *out,
                                   sw_om32 *flags, sw_om32 *trec)
{
    (void)cred; (void)t; (void)mech; (void)req; (void)tr; (void)chan; (void)amech; (void)trec;
    *min = 0; *ctx = (sw_gctx)1; out->length = 0; out->value = NULL;
    g_calls++;
    if (!in) {
        static const unsigned char tok[] = { 0x60, 0x0f, 0x06, 0x09,
            0x2a, 0x86, 0x48, 0x86, 0xf7, 0x12, 0x01, 0x02, 0x02, 0x01, 0x00, 0x6e, 0x00 };
        out->value = malloc(sizeof tok); memcpy(out->value, tok, sizeof tok);
        out->length = sizeof tok;
        *flags = 0;
        return SW_GSS_CONTINUE_NEEDED;
    }
    if (g_mode == STEP_BAD_APREP) { *min = 0; return 0x00090000u; }  /* GSS_S_DEFECTIVE_TOKEN */
    *flags = g_mode == STEP_GOOD ? SW_GSS_MUTUAL_FLAG : 0;
    return 0;                                                       /* GSS_S_COMPLETE */
}
static sw_om32 st_delete(sw_om32 *min, sw_gctx *c, sw_gbuf *b) { (void)b; *min = 0; *c = NULL; return 0; }
static sw_om32 st_release_name(sw_om32 *min, sw_gname *n) { *min = 0; *n = NULL; return 0; }
static sw_om32 st_release_buffer(sw_om32 *min, sw_gbuf *b)
{ *min = 0; free(b->value); b->value = NULL; b->length = 0; return 0; }
static sw_om32 st_display(sw_om32 *min, sw_om32 code, int type, sw_goid m, sw_om32 *ctx, sw_gbuf *msg)
{
    (void)code; (void)m;
    *min = 0; *ctx = 0;
    const char *t = type == SW_GSS_CODE ? "A token was invalid" : "stub AP-REP rejected";
    msg->value = strdup(t); msg->length = strlen(t);
    return 0;
}

static void install_stubs(void)
{
    GSSAPI.lib = (void *)1;           /* krb_load(): "already loaded" */
    GSSAPI.import_name = st_import_name;
    GSSAPI.init_sec_context = st_init_sec_context;
    GSSAPI.delete_sec_context = st_delete;
    GSSAPI.release_name = st_release_name;
    GSSAPI.release_buffer = st_release_buffer;
    GSSAPI.display_status = st_display;
}

/* ---- helpers ----------------------------------------------------------------- */

static void put32(unsigned char *p, uint32_t v)
{ p[0] = (unsigned char)(v >> 24); p[1] = (unsigned char)(v >> 16); p[2] = (unsigned char)(v >> 8); p[3] = (unsigned char)v; }

static void wr(int fd, const void *b, size_t n) { assert(write(fd, b, n) == (ssize_t)n); }

static void begin(smartwire_conn *c, int sv[2])
{
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    memset(c, 0, sizeof *c);
    c->fd = sv[0];
    g_calls = 0;
}

/* sendauth server replies: ack 0, status 0, AP-REP (any 0x6f blob) */
static int run_sendauth(int mode, smartwire_conn *c)
{
    int sv[2];
    begin(c, sv);
    g_mode = mode;
    unsigned char b[16] = { 0 };                 /* ack byte, status int32 */
    wr(sv[1], b, 5);
    unsigned char lp[4]; put32(lp, 4); wr(sv[1], lp, 4);
    unsigned char aprep[4] = { 0x6f, 0x02, 0x30, 0x00 };
    wr(sv[1], aprep, 4);
    shutdown(sv[1], SHUT_WR);
    int r = krb_auth_sendauth(c, "nps.example.com");
    close(sv[0]); close(sv[1]);
    return r;
}

static void test_sendauth(void)
{
    smartwire_conn c;
    assert(run_sendauth(STEP_GOOD, &c) == 0);
    assert(g_calls == 2);                       /* the AP-REP was really processed */
    printf("ok sendauth_good_aprep_accepted\n");

    assert(run_sendauth(STEP_BAD_APREP, &c) == -1);
    assert(strstr(c.err, "AP-REP failed mutual-authentication verification"));
    printf("ok sendauth_bad_aprep_refused: %s\n", c.err);

    assert(run_sendauth(STEP_NO_MUTUAL, &c) == -1);
    assert(strstr(c.err, "mutual authentication did not complete"));
    printf("ok sendauth_no_mutual_flag_refused: %s\n", c.err);
}

/* GSS server: optional ['R' 8 token] leg, then ['R' 0] */
static int run_gss(int mode, int with_continue, smartwire_conn *c)
{
    int sv[2];
    begin(c, sv);
    g_mode = mode;
    if (with_continue) {
        unsigned char r8[5] = { 'R', 0, 0, 0, AUTH_GSS_CONTINUE }; wr(sv[1], r8, 5);
        unsigned char lp[4]; put32(lp, 3); wr(sv[1], lp, 4);
        wr(sv[1], "tok", 3);
    }
    unsigned char r0[5] = { 'R', 0, 0, 0, AUTH_OK }; wr(sv[1], r0, 5);
    shutdown(sv[1], SHUT_WR);
    int r = krb_auth_gss(c, "nps.example.com");
    close(sv[0]); close(sv[1]);
    return r;
}

static void test_gss(void)
{
    smartwire_conn c;
    assert(run_gss(STEP_GOOD, 1, &c) == 0);
    printf("ok gss_complete_mutual_accepted\n");

    assert(run_gss(STEP_GOOD, 0, &c) == -1);    /* AUTH_OK straight after our first token */
    assert(strstr(c.err, "AUTH_OK before mutual authentication completed (complete=0"));
    printf("ok gss_early_auth_ok_refused: %s\n", c.err);

    assert(run_gss(STEP_NO_MUTUAL, 1, &c) == -1);
    assert(strstr(c.err, "complete=1, mutual=0"));
    printf("ok gss_no_mutual_flag_refused: %s\n", c.err);
}

/* ---- case 3: bare AUTH_OK through the public Kerberos connect ------------------- */

static int read_full(int fd, void *buf, size_t n)
{
    while (n) {
        ssize_t r = read(fd, buf, n);
        if (r <= 0) return -1;
        buf = (char *)buf + r; n -= (size_t)r;
    }
    return 0;
}

static void test_bare_auth_ok(void)
{
    int lfd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a; memset(&a, 0, sizeof a);
    a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    assert(bind(lfd, (struct sockaddr *)&a, sizeof a) == 0 && listen(lfd, 1) == 0);
    socklen_t al = sizeof a;
    assert(getsockname(lfd, (struct sockaddr *)&a, &al) == 0);
    pid_t pid = fork();
    if (pid == 0) {
        alarm(10);
        int fd = accept(lfd, NULL, NULL);
        for (;;) {
            unsigned char h[4], p[512];
            if (read_full(fd, h, 4)) _exit(1);
            uint32_t total = ((uint32_t)h[0] << 24) | (h[1] << 16) | (h[2] << 8) | h[3];
            if (total < 6 || total - 4 > sizeof p || read_full(fd, p, total - 4)) _exit(1);
            if (((p[0] << 8) | p[1]) != 1000) { if (write(fd, "N", 1) != 1) _exit(1); continue; }
            /* CLIENT_DONE: 'R' + AUTH_OK, then a full post-auth stream to 'Z' */
            unsigned char ok[] = { 'R', 0, 0, 0, 0,
                                   'K', 0, 0, 0, 0, 0, 0, 0, 0,
                                   'Z', 0, 0, 0, 0, 0, 0, 0, 0 };
            if (write(fd, ok, sizeof ok) != (ssize_t)sizeof ok) _exit(1);
            break;
        }
        char sink[256];
        while (read(fd, sink, sizeof sink) > 0) {}   /* until the client closes */
        _exit(0);
    }
    close(lfd);
    char err[512] = "";
    g_calls = 0;
    smartwire_conn *c = smartwire_connect_kerberos("127.0.0.1", ntohs(a.sin_port), "DB",
                                                   "u42", 0, err, sizeof err);
    int st; kill(pid, SIGTERM); waitpid(pid, &st, 0);
    if (c) { fprintf(stderr, "FAIL bare_auth_ok: connected without Kerberos\n"); exit(1); }
    assert(g_calls == 0);                        /* no Kerberos exchange ran */
    if (!strstr(err, "AUTH_OK without any Kerberos exchange")) {
        fprintf(stderr, "FAIL bare_auth_ok: err=[%s]\n", err); exit(1);
    }
    printf("ok bare_auth_ok_refused: %s\n", err);
}

int main(void)
{
    signal(SIGPIPE, SIG_IGN);
    install_stubs();
    test_sendauth();
    test_gss();
    test_bare_auth_ok();
    printf("ALL OK\n");
    return 0;
}
