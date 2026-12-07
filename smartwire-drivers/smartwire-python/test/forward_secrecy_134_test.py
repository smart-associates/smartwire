"""Offline: a TLS session without forward secrecy (issue #134, phase 2).

NPS 7.2 negotiates TLS 1.2 with RSA key exchange (AES256-SHA256): a
recorded session can be decrypted later with the server's RSA key. The
driver must log ONE WARNING per such connection, and
require_forward_secrecy=True must refuse it before any login byte (user
name, password, Kerberos token) leaves the client. ECDHE at TLS 1.2 and
TLS 1.3 give no warning and connect with the option. Without TLS the
option does nothing.

A fake NPS server in a thread answers the handshake up to SSL_CONNECT,
runs the TLS server side with a chosen cipher, then records every byte
that the client sends inside TLS. The certificate is made at run time
with the openssl command line tool.
Run: python3 test/forward_secrecy_134_test.py
"""
import logging
import os
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import threading

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402

REFUSAL = ("TLS session has no forward secrecy (protocol TLSv1.2, cipher "
           "AES256-SHA256); require_forward_secrecy refuses it, so the "
           "connection was closed before authentication.")
CLEARTEXT_REFUSAL = (
    "require_forward_secrecy needs a TLS session, but the server declined "
    "TLS (or the security level allows cleartext); the connection was "
    "closed before authentication.")
checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError("FAILED: %s" % msg)


def make_cert(d):
    key, crt = os.path.join(d, "k.pem"), os.path.join(d, "c.pem")
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048",
                    "-nodes", "-keyout", key, "-out", crt,
                    "-subj", "/CN=fake-nps", "-days", "1"], check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return crt, key


def server_ctx(crt, key, mode):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(crt, key)
    if mode == "tls13":
        ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    else:
        ctx.maximum_version = ssl.TLSVersion.TLSv1_2
        ctx.set_ciphers("AES256-SHA256:@SECLEVEL=0" if mode == "rsa"
                        else "ECDHE-RSA-AES256-GCM-SHA384")
    return ctx


class FakeNpsTls(threading.Thread):
    """The NPS handshake up to SSL_CONNECT, then TLS. ctx None: the server
    answers SSL_NEGOTIATE with 'N' (no TLS) and records the next bytes."""

    def __init__(self, ctx):
        super().__init__(daemon=True)
        self.ctx = ctx
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(1)
        self.port = self.sock.getsockname()[1]
        self.after = b""
        self.eof = False          # the client closed the TCP session
        self.level = None         # the securityLevel the client asked for
        self.tls_info = None
        self.error = None

    @staticmethod
    def _exact(c, n):
        b = b""
        while len(b) < n:
            x = c.recv(n - len(b))
            if not x:
                raise ConnectionError("eof after %r" % b)
            b += x
        return b

    def frame(self, c):
        n = struct.unpack(">i", self._exact(c, 4))[0]
        return self._exact(c, n - 4)

    def _record(self, s):
        s.settimeout(2)
        try:
            while b"DUMMYUSER" not in self.after:
                x = s.recv(4096)
                if not x:
                    self.eof = True
                    break
                self.after += x
        except socket.timeout:
            pass                          # still open: no EOF
        except (ssl.SSLEOFError, ConnectionError):
            self.eof = True               # reset, broken pipe, aborted
        except ssl.SSLError as e:
            self.eof = self.eof or "EOF" in str(e).upper()
        except OSError:
            pass

    def run(self):
        c, _ = self.sock.accept()
        try:
            self.frame(c)                 # handshake version
            c.sendall(b"N")
            self.frame(c)                 # database
            c.sendall(b"N")
            body = self.frame(c)          # SSL_NEGOTIATE: opcode, level
            self.level = struct.unpack(">hi", body[:6])[1]
            # As NPS: TLS when the client asks for it (level 2 or 3).
            if self.ctx is None or self.level < 2:
                c.sendall(b"N")           # no TLS
                self._record(c)
                c.close()
                return
            c.sendall(b"S")
            try:
                self.frame(c)             # SSL_CONNECT
            except ConnectionError:
                self.eof = True           # the client closed before TLS
                c.close()
                return
            t = self.ctx.wrap_socket(c, server_side=True)
            self.tls_info = (t.version(), t.cipher()[0])
            try:
                t.sendall(b"N")           # the last answer, inside TLS
            except (ssl.SSLEOFError, ConnectionError):
                self.eof = True           # the client refused and closed
            except OSError:
                pass
            self._record(t)
            t.close()
        except Exception as e:            # reported by the test
            self.error = e
            c.close()
        finally:
            self.sock.close()


class Capture(logging.Handler):
    def __init__(self):
        super().__init__(logging.WARNING)
        self.records = []

    def emit(self, record):
        self.records.append(record.getMessage())


CLIENT_OFFERS_RSA = "AES256-SHA256" in [
    c["name"] for c in ssl.create_default_context().get_ciphers()]
_default_context = ssl.create_default_context


def _context_with_rsa(*args, **kwargs):
    """Stock Python 3.10+ builds (not a distribution build that follows
    the system crypto policy) drop RSA key exchange from the default
    client cipher list. Such a client cannot negotiate AES256-SHA256 at
    all, so the test adds it back to reach the check after the
    handshake. The driver itself does not change the cipher list."""
    ctx = _default_context(*args, **kwargs)
    ctx.set_ciphers("DEFAULT:AES256-SHA256:@SECLEVEL=0")
    return ctx


def attempt(ctx, level=3, **kw):
    before = ssl.create_default_context
    # Only when a test has not replaced the factory itself.
    if not CLIENT_OFFERS_RSA and before is _default_context:
        ssl.create_default_context = _context_with_rsa
    srv = FakeNpsTls(ctx)
    srv.start()
    cap = Capture()
    root = logging.getLogger("smartwire")
    root.addHandler(cap)
    err = None
    try:
        smartwire.connect(user="DUMMYUSER", host="127.0.0.1", port=srv.port,
                          database="db", password="pw", securityLevel=level,
                          timeout=10, logLevel=logging.WARNING, **kw)
    except Exception as e:    # the fake stops after TLS: a later error is ok
        err = e
    finally:
        root.removeHandler(cap)
        ssl.create_default_context = before
    srv.join(10)
    check(srv.error is None, "fake server: %r" % (srv.error,))
    fs = [m for m in cap.records if "forward secrecy" in m]
    return srv, fs, err


def main():
    print("client default cipher list offers AES256-SHA256: %s"
          % CLIENT_OFFERS_RSA)
    with tempfile.TemporaryDirectory() as d:
        crt, key = make_cert(d)
        rsa, ecdhe, tls13 = (server_ctx(crt, key, m)
                             for m in ("rsa", "ecdhe", "tls13"))

        srv, fs, err = attempt(rsa)
        check(srv.tls_info == ("TLSv1.2", "AES256-SHA256"),
              "the fake server negotiated %s" % (srv.tls_info,))
        check(len(fs) == 1, "one WARNING for RSA key exchange: %r" % fs)
        check("TLSv1.2 AES256-SHA256" in fs[0]
              and "require_forward_secrecy" in fs[0]
              and "pw" not in fs[0].split(":")[-1].split(), fs[0])
        check(b"DUMMYUSER" in srv.after, "the default still connects")
        print("ok   RSA key exchange: one WARNING, the default connects")

        for opt in (True, "true", "1"):
            srv, fs, err = attempt(rsa, require_forward_secrecy=opt)
            check(isinstance(err, core.InterfaceError)
                  and str(err) == REFUSAL, "refused: %r" % (err,))
            check(srv.after == b"",
                  "no byte after the TLS handshake: %r" % (srv.after,))
            check(srv.eof is True, "the refused TCP session is closed")
        print("ok   require_forward_secrecy: refused, 0 bytes after TLS")

        srv, fs, err = attempt(rsa, require_forward_secrecy="false")
        check(fs and b"DUMMYUSER" in srv.after, "'false' is False")
        try:
            smartwire.connect(user="u", host="127.0.0.1", port=1,
                              database="db", password="pw",
                              require_forward_secrecy="maybe")
        except core.ProgrammingError as e:
            check("require_forward_secrecy" in str(e), str(e))
        else:
            check(False, "an invalid require_forward_secrecy was accepted")
        print("ok   string values: 'true'/'1' refuse, 'false' connects, "
              "'maybe' raises")

        for name, ctx in (("ECDHE TLS 1.2", ecdhe), ("TLS 1.3", tls13)):
            for kw in ({}, {"require_forward_secrecy": True}):
                srv, fs, err = attempt(ctx, **kw)
                check(fs == [], "%s: no forward-secrecy WARNING: %r"
                      % (name, fs))
                check(b"DUMMYUSER" in srv.after,
                      "%s %s: connects (%s)" % (name, kw, srv.tls_info))
            print("ok   %s (%s): no warning, the option connects"
                  % (name, srv.tls_info[1]))

        # Amendment: the option demands TLS. A server that declines TLS
        # must not lead to a cleartext login.
        for level in (0, 2):
            srv, fs, err = attempt(None, level=level,
                                   require_forward_secrecy=True)
            check(isinstance(err, core.InterfaceError)
                  and str(err) == CLEARTEXT_REFUSAL,
                  "level %d, server declines TLS: %r" % (level, err))
            check(srv.after == b"", "level %d: login bytes reached the "
                  "server: %r" % (level, srv.after))
            check(srv.eof is True, "level %d: the refused TCP session is "
                  "closed" % level)
            srv, fs, err = attempt(None, level=level)
            check(fs == [] and b"DUMMYUSER" in srv.after,
                  "level %d without the option: cleartext as before (%r)"
                  % (level, err))
        print("ok   server declines TLS: the option refuses, no login byte; "
              "without it, unchanged")
        # Amendment 2: at "prefer unsecured" (0, the default) the option
        # asks for TLS, so a server that offers TLS is used.
        srv, fs, err = attempt(ecdhe, level=0, require_forward_secrecy=True)
        check(srv.level == 2 and srv.tls_info is not None
              and b"DUMMYUSER" in srv.after,
              "level 0 + option: TLS requested and used (%r %r %r)"
              % (srv.level, srv.tls_info, err))
        srv, fs, err = attempt(ecdhe, level=0)
        check(srv.level == 0 and srv.tls_info is None
              and b"DUMMYUSER" in srv.after,
              "level 0 without the option: unchanged (%r)" % (srv.level,))
        print("ok   default level 0 + option: asks for TLS and connects over "
              "TLS; without the option, unchanged")

        # Level 2 when the TLS setup fails: the driver would fall back to
        # cleartext. With the option it must refuse.
        real = ssl.create_default_context

        def broken(*args, **kwargs):
            raise ssl.SSLError("test: TLS setup failed")
        ssl.create_default_context = broken
        try:
            srv, fs, err = attempt(ecdhe, level=2,
                                   require_forward_secrecy=True)
        finally:
            ssl.create_default_context = real
        check(isinstance(err, core.InterfaceError)
              and "require_forward_secrecy" in str(err),
              "level 2 fallback with the option: %r" % (err,))
        check(srv.after == b"" and srv.eof is True,
              "level 2 fallback: login bytes %r, eof %r"
              % (srv.after, srv.eof))
        print("ok   level 2, TLS setup fails: the option refuses the "
              "cleartext fallback; socket closed")

        srv, fs, err = attempt(rsa, require_forward_secrecy=None)
        check(len(fs) == 1 and b"DUMMYUSER" in srv.after,
              "None means not set: %r %r" % (fs, err))
        print("ok   require_forward_secrecy=None means not set")

        try:
            smartwire.connect(user="u", host="127.0.0.1", port=1,
                              database="db", password="pw", securityLevel=1,
                              require_forward_secrecy=True)
        except core.InterfaceError as e:
            check(str(e) == CLEARTEXT_REFUSAL, "level 1: %r" % (e,))
        else:
            check(False, "level 1 with the option connected")
        print("ok   securityLevel 1 (never TLS): refused before any network "
              "I/O")

    print("[OK] forward_secrecy_134_test: %d checks passed" % checks)


if __name__ == "__main__":
    main()
