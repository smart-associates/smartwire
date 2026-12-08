/*
 * Regression test for #257: TCP keepalive is on by default (idle 60 s,
 * interval 15 s, count 4), the three values are options, and an option turns
 * it off. The test connects to a fake appliance and reads the socket options
 * back with getsockopt(), so it proves what the kernel holds, not what the
 * code meant to set. Unity build WITH TLS; the fake is in fake_tls_appliance.h
 * (cleartext mode: the options are on the login socket either way).
 */
#define _GNU_SOURCE
#include "../src/smartwire.c"
#include "fake_tls_appliance.h"
#include <sys/mman.h>

static int failures;
#define CHECK(cond, ...) do { if (cond) { printf("ok   "); printf(__VA_ARGS__); printf("\n"); } \
    else { failures++; fprintf(stderr, "FAIL "); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

static const fake_cfg NO_TLS = { 0, 0, 0, NULL, 2048, NULL, NULL };

static int sockopt(int fd, int level, int name)
{
    int v = -12345; socklen_t l = sizeof v;
    if (getsockopt(fd, level, name, &v, &l) < 0) return -9999;
    return v;
}

#if defined(TCP_KEEPIDLE)
#define IDLE_OPT TCP_KEEPIDLE
#elif defined(TCP_KEEPALIVE)
#define IDLE_OPT TCP_KEEPALIVE
#endif

/* Connect with opts (or the positional call when opts is NULL), return the
 * four values read back, -1 in all when the connect failed. */
static void run(const char *label, const smartwire_opts *base, int positional,
                int want_on, int want_idle, int want_intvl, int want_cnt)
{
    fake_srv s;
    fake_start(&s, &NO_TLS);
    smartwire_opts o; memset(&o, 0, sizeof o);
    if (base) o = *base;
    o.host = "127.0.0.1"; o.port = s.port; o.database = "DB";
    o.user = "u257"; o.password = "dummy";
    char err[512] = "";
    smartwire_conn *c = positional
        ? smartwire_connect("127.0.0.1", s.port, "DB", "u257", "dummy", 0, err, sizeof err)
        : smartwire_connect_opts2(&o, sizeof o, 0, err, sizeof err);
    CHECK(c != NULL, "%s: connects (err=[%s])", label, err);
    if (c) {
        CHECK(sockopt(c->fd, SOL_SOCKET, SO_KEEPALIVE) == want_on, "%s: SO_KEEPALIVE is %d", label, want_on);
        if (want_on) {
#ifdef IDLE_OPT
            CHECK(sockopt(c->fd, IPPROTO_TCP, IDLE_OPT) == want_idle, "%s: idle is %d (got %d)", label,
                  want_idle, sockopt(c->fd, IPPROTO_TCP, IDLE_OPT));
#endif
#ifdef TCP_KEEPINTVL
            CHECK(sockopt(c->fd, IPPROTO_TCP, TCP_KEEPINTVL) == want_intvl, "%s: interval is %d (got %d)",
                  label, want_intvl, sockopt(c->fd, IPPROTO_TCP, TCP_KEEPINTVL));
#endif
#ifdef TCP_KEEPCNT
            CHECK(sockopt(c->fd, IPPROTO_TCP, TCP_KEEPCNT) == want_cnt, "%s: count is %d (got %d)",
                  label, want_cnt, sockopt(c->fd, IPPROTO_TCP, TCP_KEEPCNT));
#endif
        }
        smartwire_close(c);
    }
    fake_finish(&s);
}

static void refused(const char *label, smartwire_opts o, const char *needle)
{
    fake_srv s;
    fake_start(&s, &NO_TLS);
    o.host = "127.0.0.1"; o.port = s.port; o.database = "DB";
    o.user = "u257"; o.password = "dummy";
    char err[512] = "";
    smartwire_conn *c = smartwire_connect_opts2(&o, sizeof o, 0, err, sizeof err);
    CHECK(c == NULL && strstr(err, needle) != NULL, "%s: the connect fails with [%s]", label, err);
    if (c) smartwire_close(c);
    kill(s.pid, SIGTERM);
    fake_finish(&s);
}

/* (#257 ABI) 0.2.8 is released: a caller built against its header passes a
 * smartwire_opts that ends before the keepalive fields. Put such a struct at
 * the END of a page, with a PROT_NONE page after it: a read past its end
 * kills the test with SIGSEGV. Then call the old entry points and opts2 with
 * the small size, and read the socket options back (they must be defaults). */
static void old_layout(const char *label, int which)
{
    size_t sz = offsetof(smartwire_opts, tcp_keepalive);
    long pg = sysconf(_SC_PAGESIZE);
    char *m = mmap(NULL, 2 * (size_t)pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    assert(m != MAP_FAILED);
    assert(mprotect(m + pg, (size_t)pg, PROT_NONE) == 0);
    smartwire_opts *o = (smartwire_opts *)(m + pg - sz);
    memset(o, 0, sz);
    fake_srv s;
    fake_start(&s, &NO_TLS);
    o->host = "127.0.0.1"; o->port = s.port; o->database = "DB";
    o->user = "u257"; o->password = "dummy";
    char err[512] = "";
    smartwire_conn *c = which == 0 ? smartwire_connect_opts(o, err, sizeof err)
        : which == 1 ? smartwire_connect_opts_flags(o, 0, err, sizeof err)
        : smartwire_connect_opts2(o, sz, 0, err, sizeof err);
    CHECK(c != NULL, "%s: connects with a 0.2.8-sized struct, no read past it (err=[%s])", label, err);
    if (c) {
        CHECK(sockopt(c->fd, SOL_SOCKET, SO_KEEPALIVE) == 1, "%s: keepalive defaults on", label);
#ifdef IDLE_OPT
        CHECK(sockopt(c->fd, IPPROTO_TCP, IDLE_OPT) == 60, "%s: idle default 60", label);
#endif
        smartwire_close(c);
    }
    fake_finish(&s);
    munmap(m, 2 * (size_t)pg);
}

/* opts2 with a size that ends inside the keepalive group: the group is not
 * read (the fields hold values that would be refused if read). */
static void partial_group(void)
{
    smartwire_opts o; memset(&o, 0, sizeof o);
    o.tcp_keepalive_idle = 99999;                 /* out of range if it were read */
    fake_srv s;
    fake_start(&s, &NO_TLS);
    o.host = "127.0.0.1"; o.port = s.port; o.database = "DB"; o.user = "u257"; o.password = "dummy";
    char err[512] = "";
    smartwire_conn *c = smartwire_connect_opts2(&o, offsetof(smartwire_opts, tcp_keepalive_count), 0,
                                                err, sizeof err);
    CHECK(c != NULL, "a size that ends inside the keepalive group: group ignored (err=[%s])", err);
    if (c) smartwire_close(c);
    fake_finish(&s);
}

int main(void)
{
    signal(SIGPIPE, SIG_IGN);
    smartwire_opts z; memset(&z, 0, sizeof z);

    run("defaults (opts)", &z, 0, 1, 60, 15, 4);
    run("defaults (positional connect)", NULL, 1, 1, 60, 15, 4);
    smartwire_opts v = z; v.tcp_keepalive_idle = 30; v.tcp_keepalive_interval = 10; v.tcp_keepalive_count = 3;
    run("custom values", &v, 0, 1, 30, 10, 3);
    smartwire_opts one = z; one.tcp_keepalive_count = 9;
    run("one value set, the others default", &one, 0, 1, 60, 15, 9);
    smartwire_opts off = z; off.tcp_keepalive = -1;
    run("turned off", &off, 0, 0, 0, 0, 0);

    smartwire_opts bad = z; bad.tcp_keepalive_idle = 40000;
    refused("idle too large", bad, "tcp_keepalive_idle");
    bad = z; bad.tcp_keepalive_interval = -5;
    refused("interval negative", bad, "tcp_keepalive_interval");
    bad = z; bad.tcp_keepalive_count = 200;
    refused("count too large", bad, "tcp_keepalive_count");

    old_layout("smartwire_connect_opts", 0);
    old_layout("smartwire_connect_opts_flags", 1);
    old_layout("smartwire_connect_opts2 (small size)", 2);
    partial_group();

    printf(failures ? "FAILED\n" : "all ok\n");
    return failures != 0;
}
