"""Live: issue #257. Read the TCP keepalive options back after a real
connect (Linux only).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
Creates no database object.
Run: python3 test/tcp_keepalive_257_live.py
Exit codes: 0 = pass; 1 = a check failed; 2 = no host is set.
"""
import os
import socket
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402


def opts(conn):
    s = conn._usock
    g = s.getsockopt
    return (g(socket.SOL_SOCKET, socket.SO_KEEPALIVE) != 0,
            g(socket.IPPROTO_TCP, socket.TCP_KEEPIDLE),
            g(socket.IPPROTO_TCP, socket.TCP_KEEPINTVL),
            g(socket.IPPROTO_TCP, socket.TCP_KEEPCNT))


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
             if h.strip()]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    bad = 0
    for host in hosts:
        base = dict(host=host.strip(),
                    port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
                    database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
                    user=os.environ["SMARTWIRE_TEST_USER"],
                    password=os.environ["SMARTWIRE_TEST_PASSWORD"],
                    logLevel=50)
        for kw, want in (({}, (True, 60, 15, 4)),
                         (dict(tcp_keepalive_idle=30, tcp_keepalive_interval=5,
                               tcp_keepalive_count=3), (True, 30, 5, 3)),
                         (dict(securityLevel=2), (True, 60, 15, 4))):
            c = smartwire.connect(**dict(base, **kw))
            try:
                got = opts(c)
                cur = c.cursor()
                cur.execute("SELECT 1")
                cur.fetchall()
            finally:
                c.close()
            ok = got == want
            bad += not ok
            print("%s %s %r: %r" % ("ok  " if ok else "FAIL", host[:6], kw, got))
        c = smartwire.connect(**dict(base, tcp_keepalive=False))
        try:
            got = opts(c)[0]
        finally:
            c.close()
        bad += got
        print("%s %s tcp_keepalive=False: SO_KEEPALIVE %r"
              % ("ok  " if not got else "FAIL", host[:6], got))
    print("tcp_keepalive_257_live: %s" % ("PASS" if not bad else "FAILED"))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
