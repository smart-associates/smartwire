/*
 * Regression test for #275: every public function must accept a NULL handle
 * (and an out-of-range column or row index) and return an error value. A
 * binding that passes a closed (NULL) handle got a segmentation fault from
 * smartwire_error(), smartwire_update_count() and smartwire_col_name().
 *
 * Unity build (#include the .c) so that an empty result can be made without a
 * server. Each case runs in a forked child, so a crash is reported as a
 * failure of that case and the other cases still run. No network.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

#include <arpa/inet.h>
#include <assert.h>
#include <signal.h>
#include <sys/wait.h>

static int failures;

/* Run fn in a child. The child exits 0 when fn returns 1 (the check held). */
static void run_case(const char *name, int (*fn)(void))
{
    fflush(stdout);
    pid_t p = fork();
    if (p == 0) _exit(fn() ? 0 : 1);
    int st = 0;
    waitpid(p, &st, 0);
    if (WIFEXITED(st) && WEXITSTATUS(st) == 0) { printf("ok   %s\n", name); return; }
    failures++;
    if (WIFSIGNALED(st)) fprintf(stderr, "FAIL %s: crashed with signal %d\n", name, WTERMSIG(st));
    else fprintf(stderr, "FAIL %s: wrong value\n", name);
}

static int error_null(void)
{
    const char *e = smartwire_error(NULL);
    return e && strstr(e, "NULL") != NULL;
}
static int update_count_null(void) { return smartwire_update_count(NULL) == -1; }
static int col_name_null(void) { return smartwire_col_name(NULL, 0) == NULL; }
static int col_oid_null(void) { return smartwire_col_oid(NULL, 0) == -1; }
static int value_null(void) { return smartwire_value(NULL, 0, 0) == NULL; }

/* An empty result (0 columns, 0 rows): every index is out of range. */
static int col_name_range(void)
{
    smartwire_result *r = result_new();
    int ok = smartwire_col_name(r, 0) == NULL && smartwire_col_name(r, -1) == NULL;
    smartwire_result_free(r);
    return ok;
}
static int col_oid_range(void)
{
    smartwire_result *r = result_new();
    int ok = smartwire_col_oid(r, 3) == -1 && smartwire_col_oid(r, -1) == -1;
    smartwire_result_free(r);
    return ok;
}
static int value_range(void)
{
    smartwire_result *r = result_new();
    int ok = smartwire_value(r, 0, 0) == NULL && smartwire_value(r, -1, -1) == NULL;
    smartwire_result_free(r);
    return ok;
}

/* The functions that already accepted NULL keep doing so. */
static int others_null(void)
{
    char err[128] = "";
    smartwire_close(NULL);
    smartwire_result_free(NULL);
    smartwire_free_string(NULL);
    smartwire_set_query_timeout(NULL, 5);
    smartwire_set_notice_callback(NULL, NULL, NULL);
    return smartwire_query(NULL, "SELECT 1") == NULL &&
           smartwire_query_multi(NULL, "SELECT 1") == NULL &&
           smartwire_next_result(NULL) == NULL &&
           smartwire_query_params(NULL, "SELECT ?", 0, NULL) == NULL &&
           smartwire_transaction_status(NULL) == SMARTWIRE_TX_IDLE &&
           smartwire_notice_count(NULL) == 0 && smartwire_notices_dropped(NULL) == 0 &&
           smartwire_notice(NULL, 0) == NULL &&
           smartwire_ncols(NULL) == 0 && smartwire_nrows(NULL) == 0 &&
           smartwire_result_tag(NULL) == NULL && smartwire_result_update_count(NULL) == -1 &&
           smartwire_tls_peer_cert_pem(NULL) == NULL && smartwire_tls_protocol(NULL) == NULL &&
           smartwire_tls_cipher(NULL) == NULL && smartwire_tls_forward_secret(NULL) == -1 &&
           smartwire_cancel(NULL, err, sizeof err) == -1 && smartwire_cancel(NULL, NULL, 0) == -1;
}

/* NULL connect arguments fail with an error, before any network I/O. */
static int connect_null_args(void)
{
    char err[256] = "";
    int ok = smartwire_connect(NULL, 5480, "DB", "u", "p", 0, err, sizeof err) == NULL &&
             strstr(err, "NULL") != NULL;
    err[0] = 0;
    ok = ok && smartwire_connect("127.0.0.1", 5480, NULL, "u", "p", 0, err, sizeof err) == NULL &&
         strstr(err, "NULL") != NULL;
    err[0] = 0;
    ok = ok && smartwire_connect("127.0.0.1", 5480, "DB", NULL, "p", 0, err, sizeof err) == NULL &&
         strstr(err, "NULL") != NULL;
    err[0] = 0;
    ok = ok && smartwire_connect_kerberos(NULL, 5480, "DB", "u", 0, err, sizeof err) == NULL &&
         strstr(err, "NULL") != NULL;
    /* no error buffer at all */
    ok = ok && smartwire_connect(NULL, 5480, "DB", "u", "p", 0, NULL, 0) == NULL;
    ok = ok && smartwire_connect_opts(NULL, NULL, 0) == NULL;
    ok = ok && smartwire_connect_opts_flags(NULL, 0, NULL, 16) == NULL;
    return ok;
}

/* A loopback fake that answers 'N' to every handshake step and then asks for
 * a cleartext password (auth code 3). Returns its port. */
static int password_fake(pid_t *pid)
{
    int lfd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a; memset(&a, 0, sizeof a);
    a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    assert(bind(lfd, (struct sockaddr *)&a, sizeof a) == 0 && listen(lfd, 1) == 0);
    socklen_t al = sizeof a;
    assert(getsockname(lfd, (struct sockaddr *)&a, &al) == 0);
    *pid = fork();
    if (*pid == 0) {
        alarm(10);
        int fd = accept(lfd, NULL, NULL);
        unsigned char h[4], p[512];
        for (;;) {
            if (read(fd, h, 4) != 4) _exit(0);
            uint32_t total = be32(h);
            if (total < 6 || total - 4 > sizeof p) _exit(0);
            size_t got = 0;
            while (got < total - 4) { ssize_t r = read(fd, p + got, total - 4 - got); if (r <= 0) _exit(0); got += (size_t)r; }
            if (((p[0] << 8) | p[1]) == 1000) break;
            if (write(fd, "N", 1) != 1) _exit(0);
        }
        unsigned char ask[5] = { 'R', 0, 0, 0, 3 };          /* AUTH_PASSWORD */
        if (write(fd, ask, 5) != 5) _exit(0);
        char sink[64];
        while (read(fd, sink, sizeof sink) > 0) {}
        _exit(0);
    }
    close(lfd);
    return ntohs(a.sin_port);
}

/* The server asks for a password and the caller gave NULL: an error. */
static int connect_null_password(void)
{
    pid_t pid;
    int port = password_fake(&pid);
    char err[256] = "";
    smartwire_conn *c = smartwire_connect("127.0.0.1", port, "DB", "u", NULL, 0, err, sizeof err);
    kill(pid, SIGKILL);
    waitpid(pid, NULL, 0);
    if (!c && !strstr(err, "password is NULL")) fprintf(stderr, "     (%s)\n", err);
    return !c && strstr(err, "password is NULL") != NULL;
}

int main(void)
{
    signal(SIGPIPE, SIG_IGN);
    run_case("smartwire_error(NULL) gives a text", error_null);
    run_case("smartwire_update_count(NULL) gives -1", update_count_null);
    run_case("smartwire_col_name(NULL, 0) gives NULL", col_name_null);
    run_case("smartwire_col_oid(NULL, 0) gives -1", col_oid_null);
    run_case("smartwire_value(NULL, 0, 0) gives NULL", value_null);
    run_case("smartwire_col_name out of range gives NULL", col_name_range);
    run_case("smartwire_col_oid out of range gives -1", col_oid_range);
    run_case("smartwire_value out of range gives NULL", value_range);
    run_case("the other public functions accept NULL", others_null);
    run_case("connect with NULL arguments fails with an error", connect_null_args);
    run_case("connect with a NULL password fails with an error", connect_null_password);
    if (failures) { fprintf(stderr, "null_handle_275_test: %d FAILED\n", failures); return 1; }
    printf("null_handle_275_test: all ok\n");
    return 0;
}
