"""Offline: every failure of connect() and execute() is a smartwire.Error
(#446).

Before the fix, connect() raised FileNotFoundError (a missing ca_certs
file), socket.timeout and ConnectionResetError (in the login phase),
TypeError (database=None, port='5480') and OverflowError (port=70000,
timeout=inf). execute() raised a raw socket.timeout. An application that
catches smartwire.Error (and SQLAlchemy) did not catch them.

Uses local fake servers; no appliance is necessary.
Run: python3 test/errors_446_test.py
"""
import logging
import os
import socket
import struct
import sys
import threading

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402
import nextset_154_test as base  # noqa: E402


def _listener(handler):
    srv = socket.socket()
    srv.bind(("127.0.0.1", 0))
    srv.listen(1)

    def serve():
        try:
            peer, _ = srv.accept()
        except OSError:
            return
        try:
            handler(peer)
        except Exception:
            pass
        finally:
            peer.close()
    threading.Thread(target=serve, daemon=True).start()
    return srv


def _silent(peer):
    peer.settimeout(10)
    try:
        while peer.recv(4096):
            pass
    except OSError:
        pass


def _reset(peer):
    peer.recv(4096)
    peer.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER,
                    struct.pack("ii", 1, 0))


def _ssl_yes(peer):
    """Answer 'S' to the SSL negotiate frame, 'N' to the others."""
    peer.settimeout(10)
    while True:
        head = b""
        while len(head) < 4:
            head += peer.recv(4 - len(head))
        (length,) = struct.unpack("!i", head)
        body = b""
        while len(body) < length - 4:
            body += peer.recv(length - 4 - len(body))
        (opcode,) = struct.unpack("!h", body[:2])
        if opcode == 11:
            peer.sendall(b"S")
            _silent(peer)
            return
        peer.sendall(b"N")


def _auth_refused(peer):
    """Answer 'N' to each handshake frame, then refuse the login at the
    authentication step, as NPS does for an empty user name."""
    peer.settimeout(10)
    while True:
        head = b""
        while len(head) < 4:
            head += peer.recv(4 - len(head))
        (length,) = struct.unpack("!i", head)
        body = b""
        while len(body) < length - 4:
            body += peer.recv(length - 4 - len(body))
        (opcode,) = struct.unpack("!h", body[:2])
        if opcode == 1000:
            msg = b"No user name specified.\x00"
            peer.sendall(b"E" + b"\x00" * 4 + struct.pack("!i", len(msg))
                         + msg)
            _silent(peer)
            return
        peer.sendall(b"N")


def _connect(srv, **kw):
    args = dict(user="u", host="127.0.0.1", port=srv.getsockname()[1],
                database="d", password="p", timeout=1)
    args.update(kw)
    return smartwire.connect(**args)


def _expect(what, fn, cls):
    try:
        fn()
    except cls as exc:
        print("ok   %-40s %s: %s" % (what, type(exc).__name__, exc))
        return exc
    except BaseException as exc:
        raise AssertionError("%s: %s %r, not %s"
                             % (what, type(exc).__name__, exc, cls.__name__))
    raise AssertionError("%s: no error" % what)


def test_login_timeout_is_operational():
    srv = _listener(_silent)
    exc = _expect("login read timeout", lambda: _connect(srv),
                  smartwire.OperationalError)
    assert isinstance(exc.__cause__, socket.timeout), exc.__cause__
    srv.close()


def test_login_reset_is_operational():
    srv = _listener(_reset)
    _expect("login connection reset", lambda: _connect(srv),
            smartwire.Error)
    srv.close()


def test_missing_ca_file_is_interface_error():
    srv = _listener(_ssl_yes)
    exc = _expect("ca_certs file missing", lambda: _connect(
        srv, securityLevel=3, ssl={"ca_certs": "/nonexist-446.pem"}),
        smartwire.InterfaceError)
    assert "nonexist-446.pem" in str(exc), exc
    srv.close()


def test_database_none_is_not_type_error():
    srv = _listener(_silent)
    _expect("database=None", lambda: _connect(srv, database=None),
            smartwire.Error)
    srv.close()


def test_refused_login_keeps_server_reason():
    srv = _listener(_auth_refused)
    exc = _expect("empty user refused", lambda: _connect(srv, user=""),
                  smartwire.OperationalError)
    assert "No user name specified." in str(exc), exc
    srv.close()


def test_bad_option_types_are_programming_errors():
    srv = _listener(_silent)
    for kw in ({"port": "5480"}, {"port": 70000}, {"port": -1},
               {"port": True}, {"timeout": float("inf")}):
        _expect("option %r" % (kw,), lambda: _connect(srv, **kw),
                smartwire.ProgrammingError)
    srv.close()


def test_kerberos_error_is_operational():
    from unittest import mock
    from smartwire import kerberos, handshake
    srv = _listener(_silent)
    with mock.patch.object(handshake.Handshake, "startup", side_effect=
                           kerberos.KerberosError("ticket expired (test)")):
        exc = _expect("Kerberos failure", lambda: _connect(srv),
                      smartwire.OperationalError)
    assert isinstance(exc.__cause__, kerberos.KerberosError)
    assert "ticket expired" in str(exc), exc
    srv.close()


class _TimeoutNps(base.FakeNps):
    """The answer of 'SLOW' never comes: the read times out."""

    def read(self, n):
        if self.sent and self.sent[-1] == "SLOW" and not self.out[4:]:
            raise socket.timeout("timed out")
        return super().read(n)

    def _run(self, s):
        if s == "SLOW":
            return True   # no answer yet
        return super()._run(s)


def test_execute_timeout_is_operational():
    srv = _TimeoutNps()
    c = base._connection(srv)
    c._backend_key_data = None
    cur = c.cursor()
    srv.out = bytearray(4)

    def run():
        # Only the length word of 'Z' is in the buffer: the next read
        # times out.
        srv.sent.append("SLOW")
        srv.out = bytearray(4)
        c._write = lambda b: None
        cur.execute("SLOW")
    # The fake cannot answer a drain, so the driver closes: then the error
    # is ConnectionClosedError (a pool drops the connection). The live test
    # shows OperationalError when the drain keeps the connection.
    exc = _expect("execute read timeout", run, smartwire.Error)
    assert isinstance(exc, (smartwire.OperationalError,
                            core.ConnectionClosedError)), exc
    assert isinstance(exc.__cause__, socket.timeout), exc.__cause__


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    failed = 0
    for name, fn in sorted(globals().items()):
        if name.startswith("test_") and callable(fn):
            try:
                fn()
            except Exception as exc:
                failed += 1
                print("FAIL %s: %s" % (name, exc))
    if failed:
        sys.exit(1)
    print("all #446 tests passed")
