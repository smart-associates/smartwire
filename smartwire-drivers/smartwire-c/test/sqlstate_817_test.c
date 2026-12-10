/*
 * Regression test for #817: smartwire_sqlstate() gives the SQLSTATE of the
 * last error. A server error gets it from the rules of error-rules.json
 * (copied into smartwire.c); a driver-made code ("(SQLSTATE 25P02)") keeps
 * working; a text that matches no rule and a client error give "". The
 * error text stays unchanged.
 *
 * Unity build, socketpair fake server, no network.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

#include <assert.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/wait.h>

static void fr(int fd, char type, const char *s)
{
    size_t n = s ? strlen(s) + 1 : 0;
    unsigned char h[9] = { (unsigned char)type, 0xFF, 0xFF, 0xFF, 0xFF,
        (unsigned char)(n >> 24), (unsigned char)(n >> 16), (unsigned char)(n >> 8), (unsigned char)n };
    if (write(fd, h, 9) != 9 || (n && write(fd, s, n) != (ssize_t)n)) _exit(1);
}

static void serve(int fd)
{
    for (;;) {
        char sql[1024]; size_t n = 0; unsigned char h[5];
        if (read(fd, h, 5) != 5) _exit(0);
        while (read(fd, sql + n, 1) == 1 && sql[n]) if (n < sizeof sql - 2) n++;
        sql[n] = 0;
        if (!strcmp(sql, "MISSING"))
            fr(fd, 'E', "ERROR:  relation does not exist SWTEST.ADMIN.NO_SUCH_TAB_XYZ\n");
        else if (!strcmp(sql, "DIV"))
            fr(fd, 'E', "ERROR:  Divide by 0\n");
        else if (!strcmp(sql, "USERDATA"))
            fr(fd, 'E', "ERROR:  bad value 'x (SQLSTATE 25P02)'\n");
        else if (!strcmp(sql, "UNKNOWN"))
            fr(fd, 'E', "ERROR:  something no rule knows\n");
        else if (!strcmp(sql, "BEGIN"))
            fr(fd, 'C', "BEGIN");
        else if (!strcmp(sql, "ROLLBACK"))
            fr(fd, 'C', "ROLLBACK");
        else
            fr(fd, 'C', "SELECT");
        fr(fd, 'Z', NULL);
    }
}

static int failures;
#define CHECK(cond, ...) do { if (cond) printf("ok   " __VA_ARGS__); \
    else { printf("FAIL " __VA_ARGS__); failures++; } printf("\n"); } while (0)

int main(void)
{
    signal(SIGPIPE, SIG_IGN);
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    pid_t child = fork();
    if (child == 0) { close(sv[0]); serve(sv[1]); _exit(0); }
    close(sv[1]);
    smartwire_conn *c = calloc(1, sizeof *c);
    c->fd = sv[0];

    CHECK(strcmp(smartwire_sqlstate(c), "") == 0, "no error yet: empty");
    CHECK(strcmp(smartwire_sqlstate(NULL), "") == 0, "NULL handle: empty");

    CHECK(smartwire_query(c, "MISSING") == NULL, "missing table fails");
    CHECK(strcmp(smartwire_sqlstate(c), "42P01") == 0, "missing table: 42P01 (%s)", smartwire_sqlstate(c));
    CHECK(strcmp(smartwire_error(c), "ERROR:  relation does not exist SWTEST.ADMIN.NO_SUCH_TAB_XYZ") == 0,
          "missing table: the error text is unchanged (%s)", smartwire_error(c));

    smartwire_stream *s = smartwire_stream_open(c, "DIV");
    CHECK(s == NULL && strcmp(smartwire_sqlstate(c), "22012") == 0,
          "stream: divide by 0 gives 22012 (%s)", smartwire_sqlstate(c));

    CHECK(smartwire_query(c, "UNKNOWN") == NULL && strcmp(smartwire_sqlstate(c), "") == 0,
          "no rule matches: empty, never a guess (%s)", smartwire_sqlstate(c));

    CHECK(smartwire_query(c, "USERDATA") == NULL && strcmp(smartwire_sqlstate(c), "") == 0,
          "a code inside the server text (user data) never counts (%s)", smartwire_sqlstate(c));

    smartwire_result *r = smartwire_query(c, "SELECT 1");
    CHECK(r && strcmp(smartwire_sqlstate(c), "") == 0, "success clears the code");
    smartwire_result_free(r);

    /* c->err has a fixed size: a long library prefix cuts the server text
     * at the end of the buffer. The code must stay. */
    {
        char srv[400], pre[400];
        snprintf(srv, sizeof srv, "ERROR:  relation does not exist %0300d", 7);
        memset(pre, 'p', 380); pre[380] = 0;
        sw_note_server_error(c, srv);
        nz_set_err(c, "%s: %s", pre, srv);
        CHECK(strlen(smartwire_error(c)) == sizeof c->err - 1 &&
              strcmp(smartwire_sqlstate(c), "42P01") == 0,
              "a server text cut at the end of the error buffer keeps 42P01 (%s)", smartwire_sqlstate(c));
    }

    /* a client error whose text has a rule word ("out of range") */
    nz_set_err(c, "row value length -1 out of range");
    CHECK(strcmp(smartwire_sqlstate(c), "") == 0, "client error text: empty (%s)", smartwire_sqlstate(c));

    /* driver-made code: a statement after a failed one in a transaction */
    smartwire_result_free(smartwire_query(c, "BEGIN"));
    CHECK(smartwire_query(c, "DIV") == NULL, "DIV in a transaction fails");
    CHECK(smartwire_query(c, "SELECT 2") == NULL && strcmp(smartwire_sqlstate(c), "25P02") == 0,
          "driver-made code 25P02 still works (%s)", smartwire_sqlstate(c));
    smartwire_result_free(smartwire_query(c, "ROLLBACK"));

    smartwire_close(c);
    waitpid(child, NULL, 0);
    if (failures) { printf("sqlstate_817_test: %d FAILED\n", failures); return 1; }
    printf("sqlstate_817_test: all passed\n");
    return 0;
}
