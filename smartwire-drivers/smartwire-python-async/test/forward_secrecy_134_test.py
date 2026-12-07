"""Offline test for issue #134 phase 2: a TLS session without forward
secrecy (TLS 1.2 with RSA key exchange, as NPS 7.2 negotiates:
AES256-SHA256) logs ONE WARNING per connection, and
require_forward_secrecy=True refuses it before any authentication byte
(the USER message, a password or a Kerberos token) leaves the client.
ECDHE at TLS 1.2 and TLS 1.3 give no warning.

A fake NPS server in a thread answers the handshake up to SSL_CONNECT,
runs the TLS server side with a chosen cipher, then records every byte
the client sends inside TLS. The certificate is made at run time with
the openssl command line tool.

Run: python3 test/forward_secrecy_134_test.py
"""
import asyncio
import logging
import os
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import threading

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import smartwire_async  # noqa: E402
from smartwire_async import SmartWireError  # noqa: E402

checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


def make_cert(d):
    key, crt = os.path.join(d, "k.pem"), os.path.join(d, "c.pem")
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key,
                    "-out", crt, "-subj", "/CN=fake-nps", "-days", "1"],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return crt, key


def server_ctx(crt, key, mode):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(crt, key)
    if mode == "tls13":
        ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    else:
        ctx.maximum_version = ssl.TLSVersion.TLSv1_2
        ctx.set_ciphers("AES256-SHA256:@SECLEVEL=0" if mode == "rsa" else "ECDHE-RSA-AES256-GCM-SHA384")
    return ctx


class FakeNpsTls(threading.Thread):
    def __init__(self, ctx):
        super().__init__(daemon=True)
        self.ctx = ctx
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(1)
        self.port = self.sock.getsockname()[1]
        self.after_tls = b""
        self.tls_info = None
        self.error = None
        self.level = None       # the security level the client asked for
        self.eof = False        # the client closed its socket

    def frame(self, c):
        n = struct.unpack(">i", self._exact(c, 4))[0]
        return self._exact(c, n - 4)

    @staticmethod
    def _exact(c, n):
        b = b""
        while len(b) < n:
            x = c.recv(n - len(b))
            if not x:
                raise ConnectionError("eof")
            b += x
        return b

    def run(self):
        c, _ = self.sock.accept()
        try:
            self.frame(c)            # CLIENT_BEGIN
            c.sendall(b"N")
            self.frame(c)            # DB
            c.sendall(b"N")
            self.level = struct.unpack(">hi", self.frame(c))[1]   # SSL_NEGOTIATE
            if self.level < 2:
                # Like NPS: a client that prefers or demands cleartext gets 'N'.
                c.sendall(b"N")
                c.settimeout(2)
                try:
                    while True:
                        x = c.recv(4096)
                        if not x:
                            self.eof = True
                            break
                        self.after_tls += x
                        if b"DUMMYUSER" in self.after_tls:
                            break
                except OSError:
                    pass
                c.close()
                return
            c.sendall(b"S")
            self.frame(c)            # SSL_CONNECT
            t = self.ctx.wrap_socket(c, server_side=True)
            self.tls_info = (t.version(), t.cipher()[0])
            t.settimeout(2)
            try:
                while True:
                    x = t.recv(4096)
                    if not x:
                        self.eof = True
                        break
                    self.after_tls += x
                    if b"DUMMYUSER" in self.after_tls:
                        break    # the client went on to the login
            except (socket.timeout, ssl.SSLError, OSError):
                # An unwrap error at the close also means the client closed.
                self.eof = self.eof or b"DUMMYUSER" not in self.after_tls
            t.close()
        except Exception as e:   # reported by the test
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


async def attempt(ctx, level=3, **kw):
    srv = FakeNpsTls(ctx)
    srv.start()
    cap = Capture()
    log = logging.getLogger("smartwire_async")
    log.addHandler(cap)
    err = None
    try:
        await asyncio.wait_for(smartwire_async.connect(
            host="127.0.0.1", port=srv.port, database="db", user="DUMMYUSER",
            password="pw", security_level=level, **kw), 10)
    except Exception as e:      # the fake server stops after TLS: a later error is expected
        err = e
    finally:
        log.removeHandler(cap)
    await asyncio.get_running_loop().run_in_executor(None, srv.join, 5)
    check(srv.error is None, f"fake server: {srv.error!r}")
    fs = [m for m in cap.records if "forward secrecy" in m]
    return srv, fs, err


async def cleartext_attempt(level, **kw):
    """A fake server that declines TLS: it answers 'N' to every frame and
    records what the client sends."""
    seen = []
    conns = []
    eof = []

    async def server(r, w):
        conns.append(1)
        try:
            for _ in range(5):          # BEGIN, DB, SSL_NEGOTIATE, then USER ...
                data = await asyncio.wait_for(r.read(4096), 2)
                if not data:
                    eof.append(1)
                    break
                seen.append(data)
                w.write(b"N")
                await w.drain()
        except Exception:
            pass
        finally:
            w.close()

    srv = await asyncio.start_server(server, "127.0.0.1", 0)
    port = srv.sockets[0].getsockname()[1]
    err = None
    try:
        await asyncio.wait_for(smartwire_async.connect(
            host="127.0.0.1", port=port, database="db", user="DUMMYUSER",
            password="pw", security_level=level, **kw), 5)
    except Exception as e:      # without the option: a later cleartext failure
        err = e
    await asyncio.sleep(0.1)
    srv.close()
    await srv.wait_closed()
    return err, any(b"DUMMYUSER" in d for d in seen), len(conns), bool(eof)


async def test_cleartext():
    # Amendment of 2026-12-07: the option demands TLS.
    for level in (0, 2):
        err, sent_user, _, eof = await cleartext_attempt(level, require_forward_secrecy=True)
        check(eof, f"level {level}: the refusal closed the real socket (EOF at the server)")
        check(isinstance(err, SmartWireError) and "require_forward_secrecy needs a TLS session" in str(err),
              f"level {level}, server declines TLS: refused: {err!r}")
        check(not sent_user, f"level {level}: no login byte in cleartext")
        err, sent_user, _, _ = await cleartext_attempt(level)
        check(sent_user, f"level {level} without the option: unchanged, goes on to USER ({err!r})")
    err, sent_user, nconn, _ = await cleartext_attempt(1, require_forward_secrecy=True)
    check(isinstance(err, SmartWireError) and "require_forward_secrecy needs a TLS session" in str(err),
          f"level 1 (never TLS): refused: {err!r}")
    check(nconn == 0, "level 1: refused before any network I/O")
    print("ok   require_forward_secrecy refuses a cleartext session before any login byte")


async def main():
    await test_cleartext()
    with tempfile.TemporaryDirectory() as d:
        crt, key = make_cert(d)
        rsa, ecdhe, tls13 = (server_ctx(crt, key, m) for m in ("rsa", "ecdhe", "tls13"))

        srv, fs, err = await attempt(rsa)
        check(srv.tls_info == ("TLSv1.2", "AES256-SHA256"), f"the fake server negotiated {srv.tls_info}")
        check(len(fs) == 1, f"one WARNING for RSA key exchange: {fs}")
        check("TLSv1.2 AES256-SHA256" in fs[0] and "require_forward_secrecy" in fs[0], fs[0])
        check(b"DUMMYUSER" in srv.after_tls, "the default still connects (USER sent)")
        print("ok   RSA key exchange: one WARNING, the default connects")

        srv, fs, err = await attempt(rsa, require_forward_secrecy=True)
        check(isinstance(err, SmartWireError) and "forward secrecy" in str(err)
              and "AES256-SHA256" in str(err), f"refused with a clear error: {err!r}")
        check(srv.after_tls == b"", f"no byte after TLS, so no USER or password: {srv.after_tls!r}")
        check(srv.eof, "the refusal closed the real socket (EOF at the server)")
        print("ok   require_forward_secrecy=True: refused before any auth byte")

        # Amendment 2: at the default level 0 ("prefer unsecured") the option
        # asks for TLS, so a server that offers TLS is used, not refused.
        srv, fs, err = await attempt(ecdhe, level=0, require_forward_secrecy=True)
        check(srv.level == 2, f"level 0 with the option asks for TLS: sent level {srv.level}")
        check(srv.tls_info is not None and b"DUMMYUSER" in srv.after_tls,
              f"level 0 with the option connects over TLS: {srv.tls_info} {err!r}")
        srv, fs, err = await attempt(ecdhe, level=0)
        check(srv.level == 0 and srv.tls_info is None, "level 0 without the option is unchanged")
        srv, fs, err = await attempt(rsa, level=0, require_forward_secrecy=True)
        check(isinstance(err, SmartWireError) and "forward secrecy" in str(err) and srv.eof
              and srv.after_tls == b"", f"level 0, RSA key exchange: refused, socket closed: {err!r}")
        print("ok   level 0 with the option: asks for TLS; connects with ECDHE, refuses RSA")

        for name, ctx in (("ECDHE TLS 1.2", ecdhe), ("TLS 1.3", tls13)):
            for kw in ({}, {"require_forward_secrecy": True}):
                srv, fs, err = await attempt(ctx, **kw)
                check(fs == [], f"{name}: no forward-secrecy WARNING: {fs}")
                check(b"DUMMYUSER" in srv.after_tls, f"{name} {kw}: connects ({srv.tls_info})")
            print(f"ok   {name} ({srv.tls_info[1]}): no warning, the option connects")

    print(f"[OK] forward_secrecy_134_test: {checks} checks passed")


if __name__ == "__main__":
    asyncio.run(main())
