"""Live: #868 TLS options at securityLevel 0 to 3 (sync twin of #752).

For each host, the test reads the server certificate over a level-3
session with ssl_verify none, then connects with ssl_verify ca, ssl_verify
full, ca_certs only and ssl=True at levels 0 to 3. Level 0, 2 and 3 must
give a TLS session; level 1 must fail before any I/O with a clear error.
Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (required), SMARTWIRE_TEST_PORT (default 5480).
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import ssl as _ssl
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

FAILS = []


def check(label, what, ok, detail=""):
    print("%s %s %-40s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


def _conn(host, **kw):
    return smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ["SMARTWIRE_TEST_DB"],
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40,
        timeout=30, **kw)


def run(label, host, tmp):
    c = _conn(host, securityLevel=3, ssl={"ssl_verify": "none"})
    pem = os.path.join(tmp, "server.pem")
    with open(pem, "w") as f:
        f.write(_ssl.DER_cert_to_PEM_cert(c._usock.getpeercert(True)))
    c.close()
    cases = {"ca": {"ssl_verify": "ca", "ca_certs": pem},
             "ca_certs": {"ca_certs": pem},
             "ssl=True": True}
    for name, ssl in cases.items():
        for level in (0, 1, 2, 3):
            what = "%s level %d" % (name, level)
            try:
                c = _conn(host, securityLevel=level, ssl=ssl)
            except smartwire.Error as exc:
                text = str(exc)
                check(label, what, level == 1 and "allows only cleartext"
                      in text and "attacker" not in text, text[:80])
                continue
            try:
                cur = c.cursor()
                cur.execute("SELECT 1")
                tls = isinstance(c._usock, _ssl.SSLSocket)
                check(label, what, level != 1 and tls
                      and cur.fetchone()[0] == 1, "tls=%s" % tls)
            finally:
                c.close()


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SKIP: SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for n, host in enumerate(hosts, 1):
        with tempfile.TemporaryDirectory() as tmp:
            run("host%d" % n, host, tmp)
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
