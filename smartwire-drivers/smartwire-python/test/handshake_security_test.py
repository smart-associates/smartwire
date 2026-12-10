"""Offline: TLS-strip and Kerberos mutual-auth guards (issues #39, #42).

Runs the REAL Handshake methods against in-memory streams. The GSS context
is replaced by a fake, so no KDC or libgssapi is necessary.
Run: python3 test/handshake_security_test.py
"""
import io
import logging
import os
import sys
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core, handshake, kerberos  # noqa: E402

# #889: the missing path is inside a fresh temporary directory, so no other
# process on a shared host can have created it.
import atexit as _atexit, tempfile as _tempfile  # noqa: E402
MISSING_DIR = _tempfile.mkdtemp(prefix="swhs_")
_atexit.register(os.rmdir, MISSING_DIR)
MISSING = os.path.join(MISSING_DIR, "pin.pem")

i32 = core.i_pack
LOG = logging.getLogger("handshake-security-test")


class _Sock(object):
    def __init__(self, server_bytes):
        self.inp = io.BytesIO(server_bytes)
        self.out = bytearray()

    def read(self, n):
        return self.inp.read(n)

    def write(self, b):
        self.out.extend(b)

    def flush(self):
        pass


def _hs(server_bytes, ssl=None, kerberos_on=False):
    sock = _Sock(server_bytes)
    hs = handshake.Handshake(mock.MagicMock(), sock, ssl, LOG,
                             host="h", kerberos=kerberos_on)
    return hs, sock


# ---- #39 ------------------------------------------------------------------

def test_n_with_ca_certs_is_fatal():
    for level in (0, 1, 2):
        hs, _ = _hs(b"N", ssl={"ca_certs": MISSING})
        try:
            hs.conn_secure_session(level)
        except core.InterfaceError as exc:
            assert "ca_certs" in str(exc), exc
            continue
        raise AssertionError("level %d: 'N' accepted with ca_certs" % level)
    print("ok   'N' with ca_certs at securityLevel 0-2: refused")


def test_n_without_verification_still_allowed():
    hs, _ = _hs(b"N", ssl=None)
    assert hs.conn_secure_session(2) is True
    hs, _ = _hs(b"N", ssl=False)
    assert hs.conn_secure_session(2) is True
    print("ok   'N' with no ssl option: allowed (unchanged)")


def test_n_with_ssl_set_is_fatal_868():
    # #868 review: ssl=True or an ssl dict asks for TLS; 'N' must never
    # give a cleartext session in silence.
    for ssl in (True, {}, {"ca_certs": None}, {"ciphers": "HIGH"}):
        for level in (0, 2):
            hs, _ = _hs(b"N", ssl=ssl)
            try:
                hs.conn_secure_session(level)
            except core.InterfaceError as exc:
                assert "requests a TLS session" in str(exc), exc
                continue
            raise AssertionError("ssl=%r level %d: 'N' accepted" % (ssl, level))
    print("ok   'N' with ssl set: refused (#868)")


def test_no_password_after_stripped_tls():
    # The full attack: 'N', then AUTH_REQ_PASSWORD. The guard must fire
    # before any password byte is written.
    hs, sock = _hs(b"N" + b"R" + i32(3), ssl={"ca_certs": "/x.pem"})
    try:
        hs.conn_secure_session(2)
        hs.conn_authenticate(sock.write, sock.read, sock.flush, "S3cretDummy")
    except core.InterfaceError:
        pass
    assert b"S3cretDummy" not in sock.out, sock.out
    print("ok   stripped TLS with ca_certs: no password sent")


# ---- #42 ------------------------------------------------------------------

def _auth(server_bytes, kerberos_on):
    hs, sock = _hs(server_bytes, kerberos_on=kerberos_on)
    return hs.conn_authenticate(sock.write, sock.read, sock.flush, None), sock


def test_bare_auth_ok_with_kerberos_is_fatal():
    try:
        _auth(b"R" + i32(0), True)
    except core.InterfaceError as exc:
        assert "AUTH_OK" in str(exc), exc
    else:
        raise AssertionError("bare AUTH_OK accepted with kerberos=True")
    ok, _ = _auth(b"R" + i32(0), False)
    assert ok is True
    print("ok   bare AUTH_OK: refused with kerberos=True, allowed without")


class _FakeCtx(object):
    """Stands in for kerberos._Context. Each step returns the next result."""

    def __init__(self, results):
        self.results = list(results)

    def __call__(self, host):
        return self

    def step(self, token_in):
        res = self.results.pop(0)
        if isinstance(res, Exception):
            raise res
        token, complete, flags = res
        self.ret_flags = flags
        return token, complete

    def close(self):
        pass


# A GSS InitialContextToken that _strip_gss accepts: 0x60 len 06 len OID
# 2-byte token id, then the AP-REQ tag 0x6e.
_OID = kerberos._OID_KRB5
_INNER = bytes([0x06, len(_OID)]) + _OID + b"\x01\x00" + b"\x6e\x00"
GSS_TOKEN = bytes([0x60, len(_INNER)]) + _INNER
# Server side of sendauth: ack 0, status 0, AP-REP that starts with 0x6f.
SENDAUTH_REPLY = b"\x00" + i32(0) + (3).to_bytes(4, "big") + b"\x6f\x01\x02"
MUTUAL = kerberos.GSS_C_MUTUAL_FLAG


def _sendauth(results):
    sock = _Sock(SENDAUTH_REPLY)
    with mock.patch.object(kerberos, "_Context", _FakeCtx(results)):
        return kerberos.sendauth_exchange(sock.write, sock.read, sock.flush,
                                          "h")


def test_sendauth_bad_ap_rep_is_fatal():
    for second in (kerberos.KerberosError("bad AP-REP"),
                   (None, True, 0),          # complete, no mutual flag
                   (None, False, MUTUAL)):   # not complete
        try:
            _sendauth([(GSS_TOKEN, False, 0), second])
        except kerberos.KerberosError:
            continue
        raise AssertionError("sendauth accepted %r" % (second,))
    assert _sendauth([(GSS_TOKEN, False, 0), (None, True, MUTUAL)]) is True
    print("ok   sendauth: unverified AP-REP refused; verified accepted")


def _gss(results, server_bytes):
    sock = _Sock(server_bytes)

    def read_i32():
        return core.i_unpack(sock.read(4))[0]

    with mock.patch.object(kerberos, "_Context", _FakeCtx(results)):
        return kerberos.gss_exchange(sock.write, sock.read, sock.flush, "h",
                                     read_i32, sock.write)


def test_gss_auth_ok_needs_mutual():
    # The server answers the first token with AUTH_OK at once.
    for first in ((b"tok", False, MUTUAL), (b"tok", True, 0)):
        try:
            _gss([first], b"R" + i32(0))
        except kerberos.KerberosError:
            continue
        raise AssertionError("GSS AUTH_OK accepted after %r" % (first,))
    reply = b"R" + i32(8) + (2).to_bytes(4, "big") + b"ok" + b"R" + i32(0)
    assert _gss([(b"tok", False, 0), (None, True, MUTUAL)], reply) is True
    print("ok   GSS: AUTH_OK refused until the context is mutual and complete")


if __name__ == "__main__":
    test_n_with_ca_certs_is_fatal()
    test_n_without_verification_still_allowed()
    test_n_with_ssl_set_is_fatal_868()
    test_no_password_after_stripped_tls()
    test_bare_auth_ok_with_kerberos_is_fatal()
    test_sendauth_bad_ap_rep_is_fatal()
    test_gss_auth_ok_needs_mutual()
    print("all handshake security tests passed")
