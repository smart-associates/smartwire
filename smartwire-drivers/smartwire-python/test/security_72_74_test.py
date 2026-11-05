"""Offline regression tests for #72, #73 and #74 (security audit run 3).

#72  CTable_i_varFieldPtr bounds the server-chosen varying index and needs
     each length word >= 2; the descriptor rejects a field size outside
     0..65536 and a field count the body cannot hold.
#73  _ExactFile.read refuses a negative or > 1 GiB server length before it
     allocates, and reads large bodies in pieces.
#74  ssl={'ssl_verify': 'full'} checks the dialled host name; 'ca' and a
     bare ca_certs check the chain only. A loopback TLS server presents a
     certificate for other.invalid, signed by a throwaway test CA.

No appliance and no network beyond 127.0.0.1.
Run: python3 test/security_72_74_test.py
"""
import logging
import os
import shutil
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core, handshake  # noqa: E402

LOG = logging.getLogger("security-72-74-test")
FAILS = []


def check(ok, msg):
    if not ok:
        FAILS.append(msg)
        print("FAIL " + msg)


def _conn():
    c = core.Connection.__new__(core.Connection)
    c.close = lambda: None
    return c


# ---- #72 ----------------------------------------------------------------

def test_varying_walk_bounded():
    c = _conn()
    rec = b"\x00" * 8                      # zero length word at offset 4
    for idx in (2147483647, 10 ** 7, -1):
        t = time.time()
        try:
            c.CTable_i_varFieldPtr(rec, 4, idx, 1)
            check(False, "#72 index %d: accepted" % idx)
        except core.InterfaceError as e:
            check("malformed" in str(e), "#72 index %d: %s" % (idx, e))
        check(time.time() - t < 1, "#72 index %d: took %.1f s" % (idx, time.time() - t))
    # zero length word inside the index range is refused too
    try:
        c.CTable_i_varFieldPtr(rec, 4, 1, 1)
        check(False, "#72 zero length word accepted")
    except core.InterfaceError:
        pass
    # control: one 4-byte varying field, then the second field
    ok = b"\x00\x00\x00\x00" + struct.pack("<H", 4) + b"ab" + b"\x05\x00xyz"
    got = c.CTable_i_varFieldPtr(ok, 4, 1, 2)
    check(got[:2] == b"\x05\x00", "#72 control walk: %r" % got)
    print("ok   #72 varying index walk bounded")


def _desc(num_fields, fsize, present):
    body = struct.pack(">9i", 1, 0, 0, 0, 0, 1, 4, 64, num_fields)
    for _ in range(present):
        body += struct.pack(">9i", 16, fsize, fsize, 0, 0, 0, 0, 0, 0)
    return body + struct.pack(">2i", 0, 0)


class _Desc(object):
    def __init__(self):
        for k in ("field_type", "field_size", "field_trueSize", "field_offset",
                  "field_physField", "field_logField", "field_nullAllowed",
                  "field_fixedSize", "field_springField"):
            setattr(self, k, [])


def test_descriptor_bounds():
    c = _conn()
    for nf, fs, present, what in ((2147483647, 10, 1, "field count"),
                                  (-1, 10, 1, "negative field count"),
                                  (1, 65537, 1, "field size 65537"),
                                  (1, 2147483647, 1, "field size 2^31-1")):
        try:
            c.Res_get_dbos_column_descriptions(_desc(nf, fs, present), _Desc())
            check(False, "#72 %s accepted" % what)
        except core.InterfaceError as e:
            check("malformed" in str(e), "#72 %s: %s" % (what, e))
    d = _Desc()
    c.Res_get_dbos_column_descriptions(_desc(1, 65536, 1), d)
    check(d.field_size == [65536], "#72 control descriptor")
    print("ok   #72 descriptor field count and size bounded")


# ---- #73 ----------------------------------------------------------------

def test_read_length_capped():
    a, b = socket.socketpair()
    f = core._ExactFile(a.makefile("rwb"))
    b.sendall(b"0123456789")
    t = time.time()
    try:
        f.read(2000000000)
        check(False, "#73 2 GB length accepted")
    except core.ConnectionClosedError as e:
        check("malformed" in str(e), "#73 2 GB: %s" % e)
    check(time.time() - t < 1, "#73 refusal was slow")
    for n in (-1, -2):
        a2, b2 = socket.socketpair()
        try:
            core._ExactFile(a2.makefile("rwb")).read(n)
            check(False, "#73 negative %d accepted" % n)
        except core.ConnectionClosedError:
            pass
        a2.close(); b2.close()
    # control: a 5 MiB body arrives in pieces and is returned whole
    a3, b3 = socket.socketpair()
    f3 = core._ExactFile(a3.makefile("rwb"))
    data = os.urandom(5 << 20)
    th = threading.Thread(target=b3.sendall, args=(data,))
    th.start()
    got = f3.read(len(data))
    th.join()
    check(got == data, "#73 5 MiB chunked read")
    a.close(); b.close(); a3.close(); b3.close()
    print("ok   #73 server lengths capped before allocation")


# ---- #74 ----------------------------------------------------------------

def _make_certs(d):
    def run(*a):
        subprocess.run(a, cwd=d, check=True, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL)
    run("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
        "-subj", "/CN=test-ca", "-keyout", "ca.key", "-out", "ca.pem",
        "-addext", "basicConstraints=critical,CA:TRUE",
        "-addext", "keyUsage=critical,keyCertSign,cRLSign")
    run("openssl", "req", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=other.invalid",
        "-keyout", "leaf.key", "-out", "leaf.csr")
    with open(os.path.join(d, "ext.cnf"), "w") as e:
        e.write("subjectAltName=DNS:other.invalid\n")
    run("openssl", "x509", "-req", "-in", "leaf.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
        "-CAcreateserial", "-days", "2", "-extfile", "ext.cnf", "-out", "leaf.pem")


def _rframe(f):
    n = struct.unpack("!i", f.read(4))[0]
    return f.read(n - 4)


def _tls_session(d, ssl_params):
    """Return (result-or-exception, server_saw_tls)."""
    ls = socket.socket()
    ls.bind(("127.0.0.1", 0))
    ls.listen(1)
    seen = {}

    def server():
        c, _ = ls.accept()
        c.settimeout(5)
        try:
            f = c.makefile("rwb")
            _rframe(f)
            f.write(b"S")
            f.flush()
            _rframe(f)
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.load_cert_chain(os.path.join(d, "leaf.pem"), os.path.join(d, "leaf.key"))
            t = ctx.wrap_socket(c, server_side=True)
            seen["tls"] = True
            t.sendall(b"N")
            time.sleep(0.3)
            t.close()
        except Exception:
            pass
        finally:
            ls.close()

    th = threading.Thread(target=server)
    th.start()
    us = socket.create_connection(("127.0.0.1", ls.getsockname()[1]))
    us.settimeout(5)
    hs = handshake.Handshake(us, core._ExactFile(us.makefile("rwb")), ssl_params,
                             LOG, host="127.0.0.1")
    try:
        r = hs.conn_secure_session(2)
    except Exception as e:  # noqa: BLE001 - the test inspects it
        r = e
    th.join()
    us.close()
    return r, seen.get("tls", False)


def test_hostname_verification():
    if not shutil.which("openssl"):
        print("SKIP #74: openssl CLI not available")
        return
    d = tempfile.mkdtemp(prefix="sw74-")
    try:
        _make_certs(d)
        ca = os.path.join(d, "ca.pem")
        r, _ = _tls_session(d, {"ssl_verify": "full", "ca_certs": ca})
        check(r is not True, "#74 full accepted a certificate for other.invalid")
        for params in ({"ssl_verify": "ca", "ca_certs": ca}, {"ca_certs": ca}):
            r, tls = _tls_session(d, params)
            check(r is True and tls, "#74 %r: chain-only mode should connect, got %r" % (params, r))
        try:
            handshake.Handshake(None, None, {"ssl_verify": "bogus"}, LOG)._ssl_verify_mode()
            check(False, "#74 bad ssl_verify accepted")
        except core.InterfaceError:
            pass
        # ssl_verify alone also makes a cleartext 'N' fatal
        class _S(object):
            def __init__(self): self.b = b"N"
            def read(self, n):
                x, self.b = self.b[:n], self.b[n:]
                return x
            def write(self, b): pass
            def flush(self): pass
        hs = handshake.Handshake(None, _S(), {"ssl_verify": "full"}, LOG, host="h")
        try:
            hs.conn_secure_session(1)
            check(False, "#74 'N' accepted with ssl_verify=full")
        except core.InterfaceError:
            pass
    finally:
        shutil.rmtree(d, ignore_errors=True)
    print("ok   #74 ssl_verify=full checks the host name; ca checks the chain")


if __name__ == "__main__":
    test_varying_walk_bounded()
    test_descriptor_bounds()
    test_read_length_capped()
    test_hostname_verification()
    if FAILS:
        print("%d failure(s)" % len(FAILS))
        sys.exit(1)
    print("all passed")
