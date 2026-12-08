/*
 * Regression test for #307 N2: sw_poll_until on POLLNVAL/POLLERR with no
 * ready event must set a clear errno, not keep a stale one. Unity build.
 */
#define _GNU_SOURCE
#include "../src/smartwire.c"

int main(void)
{
    int fails = 0;
    int sp[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sp)) return 2;
    int bad = dup(sp[0]);
    close(bad);                         /* a closed fd: poll gives POLLNVAL */
    errno = ENOENT;                     /* a stale errno that must not survive */
    int r = sw_poll_until(bad, POLLOUT | POLLIN, sw_now_ms() + 1000);
    if (r != -1 || errno != EBADF) {
        fprintf(stderr, "FAIL POLLNVAL: r=%d errno=%d (%s)\n", r, errno, strerror(errno));
        fails++;
    } else printf("ok   POLLNVAL gives EBADF\n");
    close(sp[0]); close(sp[1]);
    return fails;
}
