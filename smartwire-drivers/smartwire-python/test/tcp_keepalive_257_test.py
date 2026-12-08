"""Offline: TCP keepalive on by default, with idle, interval and count
(issue #257).

NPS sends no signal when a connection dies. With SO_KEEPALIVE alone, Linux
waits 7200 s before the first probe, so a dead peer on an idle connection
stayed unknown for more than 2 hours. The driver now sets idle 60 s,
interval 15 s and count 4 by default: a dead peer is found in about 2
minutes.

The test connects the REAL Connection to a local TCP listener and reads
the socket options back before the handshake (a fake Handshake stops the
connect there). No appliance is necessary.
Run: python3 test/tcp_keepalive_257_test.py
"""
import logging
import os
import socket
import sys
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
import smartwire  # noqa: E402
from smartwire import core, handshake  # noqa: E402


class _Stop(Exception):
    pass


def _options(**kw):
    """connect() to a local listener; return the keepalive options of the
    socket as the handshake would get it."""
    lst = socket.socket()
    lst.bind(("127.0.0.1", 0))
    lst.listen(1)
    seen = {}

    class FakeHandshake:
        def __init__(self, usock, *a, **k):
            g = usock.getsockopt
            seen["keepalive"] = g(socket.SOL_SOCKET, socket.SO_KEEPALIVE)
            if sys.platform.startswith("linux"):
                seen["idle"] = g(socket.IPPROTO_TCP, socket.TCP_KEEPIDLE)
                seen["interval"] = g(socket.IPPROTO_TCP, socket.TCP_KEEPINTVL)
                seen["count"] = g(socket.IPPROTO_TCP, socket.TCP_KEEPCNT)

        def startup(self, *a, **k):
            raise _Stop()

        def close_hard(self):
            pass
    try:
        with mock.patch.object(handshake, "Handshake", FakeHandshake):
            try:
                smartwire.connect(user="u", host="127.0.0.1",
                                  port=lst.getsockname()[1], database="d",
                                  password="p", **kw)
            except _Stop:
                pass
    finally:
        lst.close()
    return seen


def test_defaults():
    got = _options()
    assert got["keepalive"] != 0, got
    if sys.platform.startswith("linux"):
        assert (got["idle"], got["interval"], got["count"]) == (60, 15, 4), got
    print("ok   default: SO_KEEPALIVE on, idle 60, interval 15, count 4")


def test_custom_values():
    got = _options(tcp_keepalive_idle=30, tcp_keepalive_interval=5,
                   tcp_keepalive_count=3)
    assert got["keepalive"] != 0, got
    if sys.platform.startswith("linux"):
        assert (got["idle"], got["interval"], got["count"]) == (30, 5, 3), got
    print("ok   tcp_keepalive_idle/interval/count reach the socket")


def test_off():
    got = _options(tcp_keepalive=False)
    assert got["keepalive"] == 0, got
    if sys.platform.startswith("linux"):
        assert got["idle"] != 60 or got["interval"] != 15, got
    print("ok   tcp_keepalive=False: no keepalive, no tuning")


def test_bad_values_open_no_socket():
    bad = [dict(tcp_keepalive_idle=0), dict(tcp_keepalive_idle=-1),
           dict(tcp_keepalive_idle=True), dict(tcp_keepalive_idle="60"),
           dict(tcp_keepalive_idle=1.5), dict(tcp_keepalive_idle=40000),
           dict(tcp_keepalive_interval=0), dict(tcp_keepalive_count=0),
           dict(tcp_keepalive_count=128), dict(tcp_keepalive_count=None)]
    for kw in bad:
        with mock.patch.object(core.socket, "socket",
                               side_effect=AssertionError("socket opened")):
            try:
                smartwire.connect(user="u", host="127.0.0.1", port=1,
                                  database="d", password="p", **kw)
            except core.ProgrammingError as exc:
                name = list(kw)[0]
                assert name in str(exc), (kw, exc)
            else:
                raise AssertionError("%r was accepted" % (kw,))
    print("ok   0, -1, True, '60', 1.5, 40000, count 128, None: refused "
          "before any socket")


class FakeSock:
    def __init__(self):
        self.opts = {}
        self.ioctls = []

    def setsockopt(self, level, name, value):
        self.opts[(level, name)] = value

    def ioctl(self, code, value):
        self.ioctls.append((code, value))


class Consts:
    """A socket module with only the constants that a platform has."""
    SOL_SOCKET = socket.SOL_SOCKET
    SO_KEEPALIVE = socket.SO_KEEPALIVE
    IPPROTO_TCP = socket.IPPROTO_TCP

    def __init__(self, **names):
        for k, v in names.items():
            setattr(self, k, v)


def test_linux_platform_calls():
    s = FakeSock()
    mod = Consts(TCP_KEEPIDLE=4, TCP_KEEPINTVL=5, TCP_KEEPCNT=6)
    unset = core._set_tcp_keepalive(s, 60, 15, 4, logging.getLogger("t"),
                                    platform="linux", sockmod=mod)
    t = socket.IPPROTO_TCP
    assert s.opts == {(t, 4): 60, (t, 5): 15, (t, 6): 4}, s.opts
    assert unset == [], unset
    print("ok   linux: TCP_KEEPIDLE, TCP_KEEPINTVL, TCP_KEEPCNT")


def test_macos_uses_tcp_keepalive_for_idle():
    s = FakeSock()
    # Python before 3.10 has no TCP_KEEPALIVE constant on macOS: 0x10.
    mod = Consts(TCP_KEEPINTVL=0x101, TCP_KEEPCNT=0x102)
    unset = core._set_tcp_keepalive(s, 60, 15, 4, logging.getLogger("t"),
                                    platform="darwin", sockmod=mod)
    t = socket.IPPROTO_TCP
    assert s.opts == {(t, 0x10): 60, (t, 0x101): 15, (t, 0x102): 4}, s.opts
    assert unset == [], unset
    print("ok   macOS: TCP_KEEPALIVE (0x10) for idle, then interval, count")


def test_old_windows_uses_sio_keepalive_vals():
    s = FakeSock()
    mod = Consts(SIO_KEEPALIVE_VALS=0x98000004)
    unset = core._set_tcp_keepalive(s, 60, 15, 4, logging.getLogger("t"),
                                    platform="win32", sockmod=mod)
    assert s.ioctls == [(0x98000004, (1, 60000, 15000))], s.ioctls
    # The Windows probe count is fixed (10) without TCP_KEEPCNT.
    assert unset == ["tcp_keepalive_count"], unset
    print("ok   old Windows: SIO_KEEPALIVE_VALS (idle, interval in ms); "
          "count reported as not set")


def test_new_windows_uses_socket_options():
    s = FakeSock()
    mod = Consts(TCP_KEEPIDLE=3, TCP_KEEPINTVL=17, TCP_KEEPCNT=16,
                 SIO_KEEPALIVE_VALS=0x98000004)
    unset = core._set_tcp_keepalive(s, 60, 15, 4, logging.getLogger("t"),
                                    platform="win32", sockmod=mod)
    t = socket.IPPROTO_TCP
    assert s.opts == {(t, 3): 60, (t, 17): 15, (t, 16): 4}, s.opts
    assert s.ioctls == [] and unset == [], (s.ioctls, unset)
    print("ok   Windows 10 1709+: the socket options, no ioctl")


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    failed = 0
    for t in tests:
        try:
            t()
        except Exception as exc:
            failed += 1
            print("FAIL %s: %r" % (t.__name__, exc))
    if failed:
        sys.exit("tcp_keepalive_257_test: %d of %d failed"
                 % (failed, len(tests)))
    print("tcp_keepalive_257_test: %d passed" % len(tests))
