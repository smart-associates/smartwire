"""Offline: the TLS 1.2 minimum (issue #179).

The owner decided that every driver refuses TLS 1.0 and TLS 1.1. Python
3.9 sets no protocol minimum of its own (RHEL gets one from the system
crypto policy, other builds do not), so the driver must set it. The test
makes the client context as permissive as such a build (minimum TLS 1.0,
OpenSSL security level 0) and checks:

- a server that offers only TLS 1.0, or only TLS 1.1, is refused with an
  error that names the fix (enable_tls_v12 in postgresql.conf);
- no byte follows the failed handshake and the TCP session is closed, at
  securityLevel 3 and 2 (no cleartext fallback);
- an ssl={'ciphers': ...} override that permits old suites does not lower
  the protocol floor;
- a TLS 1.2 server still connects;
- a server that answers 'S' and then sends non-TLS bytes (a plaintext
  error, a proxy, the wrong port) does NOT get the enable_tls_v12 text:
  OpenSSL reports WRONG_VERSION_NUMBER for it (#205 review).

Uses the fake NPS TLS server of forward_secrecy_134_test.py.
Run: python3 test/tls_floor_179_test.py
"""
import os
import socket
import ssl
import sys
import tempfile
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import forward_secrecy_134_test as fs  # noqa: E402
from forward_secrecy_134_test import check, core  # noqa: E402
from tls_ciphers_202_test import attempt, server  # noqa: E402

FIX = "set enable_tls_v12 = true in postgresql.conf (NPS 7.x) and restart"
OLD_OK = "DEFAULT:@SECLEVEL=0"
_orig = ssl.create_default_context


def _permissive(*args, **kwargs):
    """A client context like Python 3.9 without a system crypto policy."""
    ctx = _orig(*args, **kwargs)
    ctx.minimum_version = ssl.TLSVersion.TLSv1
    ctx.set_ciphers(OLD_OK)
    return ctx


# RHEL 9 OpenSSL refuses SHA1 signatures in its default provider, so a
# TLS 1.0 or 1.1 server fails with "internal error" before the client can
# refuse the version. The probe detects that, and the test then runs again
# with a minimal OpenSSL config that allows them (no system crypto policy,
# as on the Python 3.9 builds the floor is for).
_CNF = ("openssl_conf = d\n[d]\nalg_section = a\n[a]\n"
        "rh-allow-sha1-signatures = yes\n")


def _old_server_works(crt, key):
    srv_ctx = server(crt, key, OLD_OK, max_version=ssl.TLSVersion.TLSv1,
                     min_version=ssl.TLSVersion.TLSv1)
    cli = _permissive()
    cli.check_hostname = False
    cli.verify_mode = ssl.CERT_NONE
    a, b = socket.socketpair()
    out = []

    def run():
        try:
            srv_ctx.wrap_socket(a, server_side=True).close()
        except (ssl.SSLError, OSError) as e:
            out.append(e)
    t = threading.Thread(target=run)
    t.start()
    try:
        cli.wrap_socket(b).close()
    except (ssl.SSLError, OSError) as e:
        out.append(e)
    t.join(10)
    a.close()
    b.close()
    return not out


def _reexec_if_needed(crt, key):
    if _old_server_works(crt, key):
        if os.environ.get("SW179_OPENSSL_CONF"):
            # OpenSSL in this process has read the file. Child processes
            # (openssl req) use the system config; remove the copy.
            cnf = os.environ.pop("OPENSSL_CONF")
            os.remove(cnf)
            os.rmdir(os.path.dirname(cnf))
        return
    if os.environ.get("SW179_OPENSSL_CONF"):
        check(False, "a TLS 1.0 server cannot run here, also with %s"
              % os.environ["OPENSSL_CONF"])
    cnf = os.path.join(tempfile.mkdtemp(), "openssl.cnf")
    with open(cnf, "w") as f:
        f.write(_CNF)
    os.environ["OPENSSL_CONF"] = cnf
    os.environ["SW179_OPENSSL_CONF"] = "1"
    print("note this OpenSSL refuses TLS 1.0 signatures; running again "
          "with OPENSSL_CONF=%s" % cnf)
    sys.stdout.flush()
    os.execv(sys.executable, [sys.executable, os.path.abspath(__file__)]
             + sys.argv[1:])


class NonTlsAfterS(fs.FakeNpsTls):
    """Answers SSL_NEGOTIATE with 'S', then sends a plaintext error frame
    instead of a TLS ServerHello."""
    REPLY = b"EFATAL:  no pg_hba.conf entry for host 127.0.0.1\x00"

    def __init__(self):
        super().__init__(None)

    def run(self):
        c, _ = self.sock.accept()
        try:
            self.frame(c)                 # handshake version
            c.sendall(b"N")
            self.frame(c)                 # database
            c.sendall(b"N")
            body = self.frame(c)          # SSL_NEGOTIATE
            self.level = fs.struct.unpack(">hi", body[:6])[1]
            c.sendall(b"S")
            self.frame(c)                 # SSL_CONNECT
            c.recv(4096)                  # the ClientHello
            c.sendall(self.REPLY)
            self._record(c)
        except Exception as e:            # reported by the test
            self.error = e
        finally:
            c.close()
            self.sock.close()


def non_tls(level):
    srv = NonTlsAfterS()
    srv.start()
    err = None
    try:
        fs.smartwire.connect(user="DUMMYUSER", host="127.0.0.1",
                             port=srv.port, database="db", password="pw",
                             timeout=10, securityLevel=level)
    except Exception as e:
        err = e
    srv.join(10)
    return srv, err


def check_non_tls():
    for level in (3, 2):
        srv, err = non_tls(level)
        text = str(err)
        check(isinstance(err, core.InterfaceError)
              and "enable_tls_v12" not in text
              and "non-TLS bytes" in text,
              "non-TLS server, level %d: no enable_tls_v12 advice: %r"
              % (level, err))
        # How many bytes OpenSSL reads before it fails depends on its
        # version, so the unread bytes are shown when there are some.
        if "unread server bytes" in text:
            check("pg_hba.conf" in text, "non-TLS server, level %d: the "
                  "shown bytes are the server's: %r" % (level, err))
        check(b"DUMMYUSER" not in srv.after and srv.eof is True,
              "non-TLS server, level %d: no login byte, closed: %r eof=%r"
              % (level, srv.after, srv.eof))
    print("ok   non-TLS bytes after 'S': no enable_tls_v12 advice, no "
          "login byte, closed: %s" % err)

    # The OpenSSL of the Ubuntu CI runner gives no reason code for the
    # same answer, only the text (seen in CI run 47914831621).
    from smartwire import handshake
    bare = ssl.SSLError(1, "[SSL] record layer failure (_ssl.c:1018)")
    cause = handshake.tls_failure_cause(bare, b"L:  no pg_hba.conf entry")
    check("non-TLS bytes" in cause and "enable_tls_v12" not in cause
          and "pg_hba.conf" in cause,
          "no reason code, 'record layer failure': %r" % cause)
    old = ssl.SSLError(1, "[SSL: TLSV1_ALERT_PROTOCOL_VERSION] tlsv1 alert")
    old.reason = "TLSV1_ALERT_PROTOCOL_VERSION"
    check("enable_tls_v12" in handshake.tls_failure_cause(old),
          "a protocol-version alert keeps the enable_tls_v12 advice")
    print("ok   'record layer failure' without a reason code is a non-TLS "
          "answer")


def main():
    with tempfile.TemporaryDirectory() as d:
        _reexec_if_needed(*fs.make_cert(d))
    ssl.create_default_context = _permissive
    try:
        with tempfile.TemporaryDirectory() as d:
            crt, key = fs.make_cert(d)
            for label, ver in (("TLS 1.0", ssl.TLSVersion.TLSv1),
                               ("TLS 1.1", ssl.TLSVersion.TLSv1_1)):
                old = server(crt, key, OLD_OK, max_version=ver,
                             min_version=ver)
                for level in (3, 2):
                    # The override permits the old suites; only the
                    # protocol floor refuses the server.
                    srv, warn, err = attempt(old, securityLevel=level,
                                             ssl={"ciphers": OLD_OK})
                    check(isinstance(err, core.InterfaceError)
                          and FIX in str(err),
                          "%s server, level %d: refused with the fix: %r "
                          "(server saw %r)" % (label, level, err,
                                               srv.tls_info))
                    check(srv.tls_info is None, "%s server, level %d: no "
                          "TLS session: %r" % (label, level, srv.tls_info))
                    check(srv.after == b"", "%s server, level %d: bytes "
                          "after the failed handshake: %r"
                          % (label, level, srv.after))
                    check(srv.eof is True, "%s server, level %d: the TCP "
                          "session is closed" % (label, level))
                print("ok   %s-only server refused at levels 3 and 2, "
                      "nothing sent after: %s" % (label, err))

            tls12 = server(crt, key, "ECDHE-RSA-AES256-GCM-SHA384")
            srv, warn, err = attempt(tls12, securityLevel=3,
                                     ssl={"ciphers": OLD_OK})
            check(srv.tls_info == (
                "TLSv1.2", "ECDHE-RSA-AES256-GCM-SHA384")
                and b"DUMMYUSER" in srv.after,
                "TLS 1.2 server connects: %r %r" % (err, srv.tls_info))
            print("ok   a TLS 1.2 server still connects")
    finally:
        ssl.create_default_context = _orig

    check_non_tls()

    from smartwire import handshake
    check(handshake.TLS_MIN_VERSION == ssl.TLSVersion.TLSv1_2,
          "the floor is TLS 1.2: %r" % handshake.TLS_MIN_VERSION)
    print("[OK] tls_floor_179_test: %d checks passed" % fs.checks)


if __name__ == "__main__":
    main()
