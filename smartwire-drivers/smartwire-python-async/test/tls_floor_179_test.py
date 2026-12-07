"""Offline test for issue #179 (owner decision 2026-12-07): the TLS floor
is TLS 1.2 and the OpenSSL security level is 1, never 0.

- The ClientHello offers no version below TLS 1.2 (legacy_version and the
  supported_versions extension are read from the raw bytes).
- A server that offers only TLS 1.0, or only TLS 1.1, is refused with an
  error that names the fix (enable_tls_v12 = true in postgresql.conf).
  The driver never goes on in cleartext.
- The static-RSA suite AES256-SHA256 that NPS 7.2 needs is still offered.

Run: python3 test/tls_floor_179_test.py
"""
import asyncio
import os
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import threading

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
sys.path.insert(0, os.path.dirname(__file__))

import smartwire_async  # noqa: E402
from smartwire_async import SmartWireError  # noqa: E402
from forward_secrecy_134_test import FakeNpsTls, make_cert  # noqa: E402

checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


def hello_versions(raw: bytes):
    """(legacy_version, [supported_versions]) of a TLS ClientHello record."""
    p = 5 + 4                                  # record header, handshake header
    legacy = struct.unpack(">H", raw[p:p + 2])[0]
    p += 2 + 32
    p += 1 + raw[p]                            # session id
    p += 2 + struct.unpack(">H", raw[p:p + 2])[0]   # cipher suites
    p += 1 + raw[p]                            # compression
    end = p + 2 + struct.unpack(">H", raw[p:p + 2])[0]
    p += 2
    versions = []
    while p < end:
        etype, elen = struct.unpack(">HH", raw[p:p + 4])
        body = raw[p + 4:p + 4 + elen]
        if etype == 0x002B:
            versions = [struct.unpack(">H", body[1 + i:3 + i])[0] for i in range(0, body[0], 2)]
        p += 4 + elen
    return legacy, versions


class FloorServer(FakeNpsTls):
    """Records the raw ClientHello, then runs the TLS server side."""

    def __init__(self, ctx):
        super().__init__(ctx)
        self.hello = b""
        self.handshake_error = None

    def run(self):
        c, _ = self.sock.accept()
        try:
            self.frame(c)
            c.sendall(b"N")
            self.frame(c)
            c.sendall(b"N")
            self.level = struct.unpack(">hi", self.frame(c))[1]
            c.sendall(b"S")
            self.frame(c)                       # SSL_CONNECT
            c.settimeout(5)
            while len(self.hello) < 5 or len(self.hello) < 5 + struct.unpack(">H", self.hello[3:5])[0]:
                self.hello = c.recv(65536, socket.MSG_PEEK)
            try:
                t = self.ctx.wrap_socket(c, server_side=True)
                self.tls_info = (t.version(), t.cipher()[0])
                try:
                    while b"DUMMYUSER" not in self.after_tls:
                        x = t.recv(4096)
                        if not x:
                            break
                        self.after_tls += x
                except OSError:
                    pass
                t.close()
            except (ssl.SSLError, OSError) as e:
                self.handshake_error = e
                c.close()
        except Exception as e:
            self.error = e
        finally:
            self.sock.close()


def old_ctx(crt, key, version):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(crt, key)
    ctx.set_ciphers("DEFAULT:@SECLEVEL=0")
    ctx.minimum_version = version
    ctx.maximum_version = version
    return ctx


async def attempt(ctx, **kw):
    srv = FloorServer(ctx)
    srv.start()
    err = None
    try:
        await asyncio.wait_for(smartwire_async.connect(
            host="127.0.0.1", port=srv.port, database="db", user="DUMMYUSER",
            password="pw", security_level=3, **kw), 10)
    except Exception as e:
        err = e
    await asyncio.get_running_loop().run_in_executor(None, srv.join, 5)
    check(srv.error is None, f"fake server: {srv.error!r}")
    return srv, err


class NonTlsServer(threading.Thread):
    """Answers 'S', then plaintext bytes (an 'E' frame) instead of TLS."""

    def __init__(self):
        super().__init__(daemon=True)
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(1)
        self.port = self.sock.getsockname()[1]

    def run(self):
        c, _ = self.sock.accept()
        try:
            for answer in (b"N", b"N", b"S"):
                n = struct.unpack(">i", FakeNpsTls._exact(c, 4))[0]
                FakeNpsTls._exact(c, n - 4)
                c.sendall(answer)
            n = struct.unpack(">i", FakeNpsTls._exact(c, 4))[0]   # SSL_CONNECT
            FakeNpsTls._exact(c, n - 4)
            c.recv(65536)                                          # the ClientHello
            c.sendall(b"EFATAL:  this is not a TLS server\n\0" + b"\0" * 64)
        except OSError:
            pass
        finally:
            c.close()
            self.sock.close()


async def main():
    ctx = smartwire_async._build_ssl_context("none", None)
    names = [c["name"] for c in ctx.get_ciphers()]
    check(ctx.minimum_version == ssl.TLSVersion.TLSv1_2, f"minimum version: {ctx.minimum_version}")
    check("AES256-SHA256" in names, "AES256-SHA256 (NPS 7.2) is still offered")
    print("ok   context: minimum TLS 1.2, AES256-SHA256 offered")

    with tempfile.TemporaryDirectory() as d:
        crt, key = make_cert(d)
        ok = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ok.load_cert_chain(crt, key)
        ok.maximum_version = ssl.TLSVersion.TLSv1_2
        ok.set_ciphers("AES256-SHA256:@SECLEVEL=0")
        srv, err = await attempt(ok)
        legacy, versions = hello_versions(srv.hello)
        check(legacy == 0x0303, f"ClientHello legacy_version is TLS 1.2: {legacy:#06x}")
        check(versions and min(versions) >= 0x0303, f"supported_versions has nothing below TLS 1.2: "
              f"{[hex(v) for v in versions]}")
        check(srv.tls_info == ("TLSv1.2", "AES256-SHA256") and b"DUMMYUSER" in srv.after_tls,
              f"a TLS 1.2 AES256-SHA256 server (NPS 7.2) still connects: {srv.tls_info} {err!r}")
        print(f"ok   ClientHello offers {[hex(v) for v in versions]}; NPS 7.2 suite connects")

        for name, version in (("TLS 1.0", ssl.TLSVersion.TLSv1), ("TLS 1.1", ssl.TLSVersion.TLSv1_1)):
            srv, err = await attempt(old_ctx(crt, key, version))
            check(isinstance(err, SmartWireError) and "enable_tls_v12 = true" in str(err)
                  and "postgresql.conf" in str(err), f"{name}-only server: refused with the fix: {err!r}")
            check(srv.tls_info is None and b"DUMMYUSER" not in srv.after_tls,
                  f"{name}: no session, nothing of the login sent")
            print(f"ok   {name}-only server refused: {err}")

    # OpenSSL 3.2+ (CI Ubuntu) gives no e.reason for "record layer failure";
    # the reason must come from the message text.
    bare = ssl.SSLError(1, "[SSL] record layer failure (_ssl.c:1018)")
    check(smartwire_async._ssl_reason(bare) in smartwire_async._TLS_NOT_TLS_REASONS,
          f"reason from message text: {smartwire_async._ssl_reason(bare)!r}")
    bare = ssl.SSLError(1, "[SSL] tlsv1 alert protocol version (_ssl.c:1018)")
    check(smartwire_async._ssl_reason(bare) in smartwire_async._TLS_VERSION_REASONS,
          f"version reason from message text: {smartwire_async._ssl_reason(bare)!r}")

    # A non-TLS answer after 'S' is not a protocol-version refusal.
    srv = NonTlsServer()
    srv.start()
    err = None
    try:
        await asyncio.wait_for(smartwire_async.connect(
            host="127.0.0.1", port=srv.port, database="db", user="DUMMYUSER",
            password="pw", security_level=3), 10)
    except Exception as e:
        err = e
    check(isinstance(err, SmartWireError) and "enable_tls_v12" not in str(err)
          and "non-TLS" in str(err), f"non-TLS reply: no enable_tls_v12 advice: {err!r}")
    print(f"ok   non-TLS reply after 'S': {err}")

    # The host's OpenSSL policy can hide a missing floor (RHEL sets
    # MinProtocol TLSv1.2). Run the test once more with an empty OpenSSL
    # configuration, so it fires on any host.
    if not os.environ.get("SW_FLOOR_MINIMAL_CONF"):
        with tempfile.TemporaryDirectory() as d:
            conf = os.path.join(d, "openssl.cnf")
            open(conf, "w").close()
            env = dict(os.environ, OPENSSL_CONF=conf, SW_FLOOR_MINIMAL_CONF="1")
            rc = subprocess.run([sys.executable, os.path.abspath(__file__)], env=env).returncode
            check(rc == 0, "the floor test also passes under an empty OpenSSL configuration")

    print(f"[OK] tls_floor_179_test: {checks} checks passed")


if __name__ == "__main__":
    asyncio.run(main())
