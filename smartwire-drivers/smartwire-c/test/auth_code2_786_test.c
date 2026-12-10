/*
 * Regression test for #786: NPS sends auth code 2 (and 7 for another client
 * type) both for a Kerberos user and for a user name that does not exist.
 * The old text said only "use smartwire_connect_kerberos()". The text must
 * also say: check the user name. smartwire_connect() runs against a forked
 * fake appliance on loopback that answers the handshake and sends the code.
 * The text must hold the user and the code, never the password.
 *
 * Unity build (#include the .c), no TLS.
 */
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"

#include <arpa/inet.h>
#include <assert.h>
#include <signal.h>
#include <sys/wait.h>

static int failures;
#define CHECK(cond, ...) do { if (cond) { printf("ok   "); printf(__VA_ARGS__); printf("\n"); } \
    else { failures++; fprintf(stderr, "FAIL "); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

static int rd(int fd, void *buf, size_t n)
{
    while (n) {
        ssize_t r = read(fd, buf, n);
        if (r <= 0) return -1;
        buf = (char *)buf + r; n -= (size_t)r;
    }
    return 0;
}

/* 'N' to each handshake step, then 'R' + code at CLIENT_DONE. */
static void serve(int fd, int code)
{
    unsigned char h[4], p[512];
    for (;;) {
        if (rd(fd, h, 4)) return;
        uint32_t total = be32(h);
        if (total < 6 || total - 4 > sizeof p || rd(fd, p, total - 4)) return;
        unsigned op = (p[0] << 8) | p[1];
        if (op == HSV2_CLIENT_DONE) break;
        if (write(fd, "N", 1) != 1) return;
    }
    unsigned char r[5] = { 'R', 0, 0, 0, (unsigned char)code };
    if (write(fd, r, 5) != 5) return;
    char b[64];
    while (read(fd, b, sizeof b) > 0) {}
}

static void one(int code)
{
    int lfd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a; memset(&a, 0, sizeof a);
    a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    assert(bind(lfd, (struct sockaddr *)&a, sizeof a) == 0 && listen(lfd, 4) == 0);
    socklen_t al = sizeof a;
    assert(getsockname(lfd, (struct sockaddr *)&a, &al) == 0);
    pid_t pid = fork();
    assert(pid >= 0);
    if (pid == 0) {
        alarm(20);
        int fd = accept(lfd, NULL, NULL);
        if (fd >= 0) { serve(fd, code); close(fd); }
        _exit(0);
    }
    close(lfd);
    char err[1024] = "";
    smartwire_conn *c = smartwire_connect("127.0.0.1", ntohs(a.sin_port), "SWTEST", "NOUSER786",
                                          "secretpw786", 0, err, sizeof err);
    CHECK(c == NULL, "code %d: the connect fails", code);
    if (c) smartwire_close(c);
    CHECK(strstr(err, "check the user name, or connect with Kerberos") != NULL,
          "code %d: names both causes [%s]", code, err);
    CHECK(strstr(err, "'NOUSER786'") != NULL && strstr(err, code == 2 ? "code 2" : "code 7") != NULL,
          "code %d: user and code in the text", code);
    CHECK(strstr(err, "secretpw786") == NULL, "code %d: no password in the text", code);
    kill(pid, SIGKILL);
    waitpid(pid, NULL, 0);
}

int main(void)
{
    signal(SIGPIPE, SIG_IGN);
    alarm(30);
    one(2);
    one(7);
    if (failures) { fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    printf("auth_code2_786_test: all passed\n");
    return 0;
}
