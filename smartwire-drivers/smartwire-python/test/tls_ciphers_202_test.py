"""Offline: TLS to NPS 7.2 on stock Python 3.10+ (issue #202).

Stock CPython 3.10+ (python.org, Ubuntu, Windows, macOS builds) sets its
own default client cipher string, which has no static-RSA key exchange.
NPS 7.2 offers only static-RSA suites (it negotiates AES256-SHA256), so
the driver failed with "Error in handshake". The test forces that stock
string as the process default and checks:

- a server that offers only AES256-SHA256 connects, with the #134
  forward-secrecy WARNING;
- a server with ECDHE connects with no warning;
- a handshake with no shared cipher, or no shared protocol version, gives
  an error that names the cause, and no byte follows the failed handshake
  (no cleartext fallback, no login byte).

Uses the fake NPS TLS server of forward_secrecy_134_test.py.
Run: python3 test/tls_ciphers_202_test.py
"""
import logging
import os
import ssl
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import forward_secrecy_134_test as fs  # noqa: E402
from forward_secrecy_134_test import check, core  # noqa: E402

# CPython 3.10+ Modules/_ssl.c PY_SSL_DEFAULT_CIPHER_STRING.
STOCK = ("@SECLEVEL=2:ECDH+AESGCM:ECDH+CHACHA20:ECDH+AES:DHE+AES:!aNULL:"
         "!eNULL:!aDSS:!SHA1:!AESCCM")
_orig = ssl.create_default_context


def _stock_default(*args, **kwargs):
    ctx = _orig(*args, **kwargs)
    ctx.set_ciphers(STOCK)
    return ctx


def server(crt, key, ciphers, max_version=ssl.TLSVersion.TLSv1_2,
           min_version=None):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(crt, key)
    ctx.maximum_version = max_version
    if min_version is not None:
        ctx.minimum_version = min_version
    ctx.set_ciphers(ciphers)
    return ctx


def attempt(ctx, **kw):
    srv = fs.FakeNpsTls(ctx)
    srv.start()
    cap = fs.Capture()
    root = logging.getLogger("smartwire")
    root.addHandler(cap)
    err = None
    try:
        fs.smartwire.connect(user="DUMMYUSER", host="127.0.0.1",
                             port=srv.port, database="db", password="pw",
                             timeout=10, logLevel=logging.WARNING, **kw)
    except Exception as e:
        err = e
    finally:
        root.removeHandler(cap)
    srv.join(10)
    return srv, [m for m in cap.records if "forward secrecy" in m], err


def main():
    ssl.create_default_context = _stock_default
    try:
        with tempfile.TemporaryDirectory() as d:
            crt, key = fs.make_cert(d)

            rsa = server(crt, key, "AES256-SHA256:@SECLEVEL=0")
            srv, warn, err = attempt(rsa, securityLevel=3)
            check(srv.error is None and srv.tls_info == (
                "TLSv1.2", "AES256-SHA256"),
                "stock 3.10+ client to an AES256-SHA256 server: %r %r %r"
                % (srv.error, srv.tls_info, err))
            check(b"DUMMYUSER" in srv.after, "the login follows the TLS "
                  "handshake")
            check(len(warn) == 1, "one #134 WARNING: %r" % warn)
            print("ok   stock 3.10+ cipher string: AES256-SHA256 (NPS 7.2) "
                  "connects, with the #134 warning")

            ecdhe = server(crt, key, "ECDHE-RSA-AES256-GCM-SHA384")
            srv, warn, err = attempt(ecdhe, securityLevel=3)
            check(srv.tls_info == ("TLSv1.2", "ECDHE-RSA-AES256-GCM-SHA384")
                  and b"DUMMYUSER" in srv.after and warn == [],
                  "ECDHE (NPS 11.2): %r %r" % (srv.tls_info, warn))
            print("ok   ECDHE-RSA-AES256-GCM-SHA384 (NPS 11.2) connects, no "
                  "warning")

            sha1 = server(crt, key, "AES256-SHA:@SECLEVEL=0")
            for level in (3, 2):
                srv, warn, err = attempt(sha1, securityLevel=level)
                check(isinstance(err, core.InterfaceError)
                      and "no shared cipher or other handshake parameter"
                      in str(err),
                      "level %d, no shared cipher: %r" % (level, err))
                check(srv.after == b"", "level %d: bytes after the failed "
                      "handshake: %r" % (level, srv.after))
                check(srv.eof is True, "level %d: the TCP session is "
                      "closed after the failed handshake" % level)
            print("ok   no shared cipher: a clear error, nothing sent after "
                  "(levels 3 and 2): %s" % err)

            old = server(crt, key, "DEFAULT:@SECLEVEL=0",
                         max_version=ssl.TLSVersion.TLSv1_1,
                         min_version=ssl.TLSVersion.TLSv1)
            srv, warn, err = attempt(old, securityLevel=3)
            check(isinstance(err, core.InterfaceError)
                  and "no shared TLS protocol version" in str(err),
                  "no shared protocol: %r" % (err,))
            check(srv.after == b"", "bytes after the failed handshake: %r"
                  % (srv.after,))
            check(srv.eof is True, "the TCP session is closed after the "
                  "failed handshake")
            print("ok   no shared protocol version: a clear error: %s" % err)

            # ssl={'ciphers': ...} overrides the driver's list.
            srv, warn, err = attempt(rsa, securityLevel=3, ssl={
                "ciphers": "ECDHE-RSA-AES256-GCM-SHA384"})
            check(isinstance(err, core.InterfaceError)
                  and "no shared cipher" in str(err),
                  "the override is used (no RSA suite left): %r" % (err,))
            srv, warn, err = attempt(rsa, securityLevel=3,
                                     ssl={"ciphers": "AES256-SHA256"})
            check(srv.tls_info == ("TLSv1.2", "AES256-SHA256")
                  and b"DUMMYUSER" in srv.after,
                  "override AES256-SHA256 connects: %r" % (err,))
            print("ok   ssl={'ciphers': ...} overrides the cipher list")

            # A bad cipher string is an error, never a cleartext fallback
            # (level 2 could fall back before).
            srv, warn, err = attempt(ecdhe, securityLevel=2,
                                     ssl={"ciphers": "NO-SUCH-CIPHER"})
            check(isinstance(err, core.InterfaceError)
                  and "ciphers" in str(err) and srv.after == b""
                  and srv.eof is True,
                  "bad cipher string at level 2: %r after=%r eof=%r"
                  % (err, srv.after, srv.eof))
            print("ok   a bad cipher string raises, no cleartext fallback: "
                  "%s" % err)
    finally:
        ssl.create_default_context = _orig

    # The list excludes what the stock list excludes.
    from smartwire import handshake
    for name, ctx in (("stock", _stock_default()),
                      ("system", ssl.create_default_context())):
        ctx.set_ciphers(handshake.TLS_CIPHERS)
        names = [c["name"] for c in ctx.get_ciphers()
                 if not c["name"].startswith("TLS_")]
        bad = [n for n in names if n.endswith("-SHA") or "DSS" in n
               or "CCM" in n]
        check(bad == [], "%s: SHA1-MAC, DSS or CCM suites: %s" % (name, bad))
        check("AES256-SHA256" in names, "%s: AES256-SHA256 is in the list"
              % name)
    print("ok   the cipher list has no SHA1-MAC, DSS or CCM suite, and has "
          "AES256-SHA256")
    print("[OK] tls_ciphers_202_test: %d checks passed" % fs.checks)


if __name__ == "__main__":
    main()
