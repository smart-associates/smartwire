"""Offline: issue #868 (the sync twin of #752).

ssl_verify/ca_certs at securityLevel 0 never connected: level 0 tells the
server to prefer cleartext, the server answered 'N', and the error blamed
an on-path attacker. At level 1 the options contradict, and the same
attacker text came after a real connection. ssl=True at level 0 or 1 gave
cleartext in silence. Now a TLS request (ssl set, or a certificate check)
at level 0 asks for TLS as level 2 does, and at level 1 it fails before
any network I/O with a clear error. A listening socket stands in for the
server; Handshake.startup is replaced to record the level the driver sends.
Run: python3 test/tls_level_868_test.py
"""
import os
import socket
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
import smartwire  # noqa: E402
from smartwire import handshake  # noqa: E402

# #889: the missing path is inside a fresh temporary directory, so no other
# process on a shared host can have created it.
import atexit as _atexit, tempfile as _tempfile  # noqa: E402
MISSING_DIR = _tempfile.mkdtemp(prefix="sw868_")
_atexit.register(os.rmdir, MISSING_DIR)
MISSING = os.path.join(MISSING_DIR, "ca.pem")

TLS_REQUESTS = (
    True,
    {},
    {"ssl_verify": "ca", "ca_certs": MISSING},
    {"ssl_verify": "full", "ca_certs": MISSING},
    {"ca_certs": MISSING},
)


class _Stop(Exception):
    pass


def _sent_level(ssl, level):
    """The securityLevel that the driver sends to the server, or the
    exception that connect() raises before it."""
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.bind(("127.0.0.1", 0))
    srv.listen(5)
    srv.settimeout(0.3)
    seen = []
    real = handshake.Handshake.startup

    def record(self, database, securityLevel, *a):
        seen.append(securityLevel)
        raise _Stop()

    handshake.Handshake.startup = record
    try:
        try:
            smartwire.connect(user="u", password="p", host="127.0.0.1",
                              port=srv.getsockname()[1], database="d",
                              ssl=ssl, securityLevel=level, timeout=2)
        except _Stop:
            return seen[0], None
        except Exception as exc:
            try:
                c, _ = srv.accept()
                c.close()
                dialled = True
            except socket.timeout:
                dialled = False
            return None, (exc, dialled)
        raise AssertionError("connect returned")
    finally:
        handshake.Handshake.startup = real
        srv.close()


def test_level0_asks_for_tls():
    for ssl in TLS_REQUESTS:
        level, err = _sent_level(ssl, 0)
        assert err is None, "ssl=%r level 0: %r" % (ssl, err)
        assert level == 2, "ssl=%r at level 0 sent level %r, not 2" % (
            ssl, level)
    print("ok   a TLS request at level 0 asks for TLS (level 2)")


def test_level1_refused_before_io():
    for ssl in TLS_REQUESTS:
        level, err = _sent_level(ssl, 1)
        assert err is not None, "ssl=%r at level 1 sent level %r" % (
            ssl, level)
        exc, dialled = err
        text = str(exc)
        assert isinstance(exc, smartwire.InterfaceError), repr(exc)
        assert "securityLevel=1 allows only cleartext" in text, text
        assert "attacker" not in text, text
        assert not dialled, "ssl=%r at level 1 opened a socket" % (ssl,)
    print("ok   a TLS request at level 1: clear error, no socket opened")


def test_no_tls_request_unchanged():
    for level in (0, 1, 2, 3):
        for ssl in (None, False):
            sent, err = _sent_level(ssl, level)
            assert err is None and sent == level, (ssl, level, sent, err)
    for level in (2, 3):
        for ssl in TLS_REQUESTS:
            sent, err = _sent_level(ssl, level)
            assert err is None and sent == level, (ssl, level, sent, err)
    print("ok   no TLS request, and levels 2 and 3: level sent unchanged")


if __name__ == "__main__":
    failed = 0
    for t in (test_level0_asks_for_tls, test_level1_refused_before_io,
              test_no_tls_request_unchanged):
        try:
            t()
        except Exception as exc:
            failed += 1
            print("FAIL %s: %r" % (t.__name__, exc))
    sys.exit(1 if failed else 0)
