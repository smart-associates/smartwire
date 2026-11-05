"""Offline regression test for #64: the MD5 and SHA-256 auth branches must not
log the salt or the salted password digest, even at DEBUG (logLevel 0, the
default). Runs the real Handshake.conn_authenticate on in-memory streams.
Run: python3 test/auth_digest_log_test.py
"""
import base64
import hashlib
import io
import logging
import os
import sys
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core, handshake  # noqa: E402

i32 = core.i_pack


class _Sock(object):
    def __init__(self, b):
        self.inp, self.out = io.BytesIO(b), bytearray()

    def read(self, n):
        return self.inp.read(n)

    def write(self, b):
        self.out.extend(b)

    def flush(self):
        pass


def check(code, fn, label):
    log = logging.getLogger("digest-log-test-%d" % code)
    log.setLevel(logging.DEBUG)
    buf = io.StringIO()
    h = logging.StreamHandler(buf)
    h.setLevel(logging.DEBUG)
    log.addHandler(h)
    salt, pw = b"Zq", b"S3cretDummy"
    sock = _Sock(b"R" + i32(code) + salt + b"R" + i32(0))
    hs = handshake.Handshake(mock.MagicMock(), sock, None, log, host="h")
    try:
        hs.conn_authenticate(sock.write, sock.read, sock.flush, pw)
    except Exception:
        pass
    digest = base64.standard_b64encode(fn(salt + pw).digest()).rstrip(b"=")
    assert digest in bytes(sock.out), "%s: digest not sent; test did not reach the branch" % label
    text = buf.getvalue()
    assert digest.decode() not in text, "%s: digest logged: %r" % (label, text)
    assert repr(salt) not in text and "Salt" not in text, "%s: salt logged: %r" % (label, text)
    print("ok   %s: digest sent, no digest or salt in DEBUG log" % label)


check(handshake.AUTH_REQ_MD5, hashlib.md5, "MD5")
check(handshake.AUTH_REQ_SHA256, hashlib.sha256, "SHA-256")
