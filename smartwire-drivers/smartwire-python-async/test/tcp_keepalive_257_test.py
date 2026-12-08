"""Offline: TCP keepalive on by default, with idle, interval and count
(issue #257).

NPS sends no signal when a connection dies. With SO_KEEPALIVE alone, Linux
waits 7200 s before the first probe, so a dead peer on an idle connection
stayed unknown for more than 2 hours. connect() now sets idle 60 s,
interval 15 s and count 4 by default, with the option names of the sync
driver (tcp_keepalive, tcp_keepalive_idle, tcp_keepalive_interval,
tcp_keepalive_count).

The test connects the REAL connect() to a local listener and reads the
socket options back at the start of the login (a fake login stops the
connect there). No appliance is necessary.
Run: python3 test/tcp_keepalive_257_test.py
"""
import asyncio
import os
import socket
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import smartwire_async as sw  # noqa: E402
from smartwire_async import SmartWireError  # noqa: E402

checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


class _Stop(Exception):
    pass


async def options(**kw):
    """connect() to a local listener; return the keepalive options of the
    socket as the login gets it."""
    seen = {}

    async def fake_login(c, reader, writer, **_k):
        g = writer.get_extra_info("socket").getsockopt
        seen["keepalive"] = g(socket.SOL_SOCKET, socket.SO_KEEPALIVE)
        if sys.platform.startswith("linux"):
            seen["idle"] = g(socket.IPPROTO_TCP, socket.TCP_KEEPIDLE)
            seen["interval"] = g(socket.IPPROTO_TCP, socket.TCP_KEEPINTVL)
            seen["count"] = g(socket.IPPROTO_TCP, socket.TCP_KEEPCNT)
        raise _Stop()

    server = await asyncio.start_server(lambda r, w: None, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    saved, sw._login = sw._login, fake_login
    try:
        try:
            await sw.connect(host="127.0.0.1", port=port, database="d", user="u",
                             password="p", **kw)
        except _Stop:
            pass
    finally:
        sw._login = saved
        server.close()
        await server.wait_closed()
    return seen


async def t_defaults():
    got = await options()
    check(got["keepalive"] != 0, f"SO_KEEPALIVE on by default: {got}")
    if sys.platform.startswith("linux"):
        check((got["idle"], got["interval"], got["count"]) == (60, 15, 4), f"defaults: {got}")


async def t_custom_values():
    got = await options(tcp_keepalive_idle=30, tcp_keepalive_interval=5, tcp_keepalive_count=3)
    check(got["keepalive"] != 0, f"custom: SO_KEEPALIVE on: {got}")
    if sys.platform.startswith("linux"):
        check((got["idle"], got["interval"], got["count"]) == (30, 5, 3), f"custom: {got}")


async def t_off():
    got = await options(tcp_keepalive=False)
    check(got["keepalive"] == 0, f"tcp_keepalive=False: no keepalive: {got}")
    if sys.platform.startswith("linux"):
        check((got["idle"], got["interval"]) != (60, 15), f"tcp_keepalive=False: no tuning: {got}")


async def t_bad_values_open_no_socket():
    opened = []
    server = await asyncio.start_server(lambda r, w: opened.append(1), "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    bad = [dict(tcp_keepalive_idle=0), dict(tcp_keepalive_idle=-1),
           dict(tcp_keepalive_idle=True), dict(tcp_keepalive_idle="60"),
           dict(tcp_keepalive_idle=1.5), dict(tcp_keepalive_idle=40000),
           dict(tcp_keepalive_interval=0), dict(tcp_keepalive_count=0),
           dict(tcp_keepalive_count=128), dict(tcp_keepalive_count=None)]
    try:
        for kw in bad:
            try:
                await sw.connect(host="127.0.0.1", port=port, database="d", user="u",
                                 password="p", **kw)
            except SmartWireError as e:
                check(list(kw)[0] in str(e), f"{kw}: names the option: {e}")
            else:
                check(False, f"{kw} was accepted")
        await asyncio.sleep(0.2)
        check(not opened, "a bad value opens no connection")
    finally:
        server.close()
        await server.wait_closed()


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


def t_platform_calls():
    t, so = socket.IPPROTO_TCP, (socket.SOL_SOCKET, socket.SO_KEEPALIVE)
    s = FakeSock()
    unset = sw._set_tcp_keepalive(s, 60, 15, 4, "linux",
                                  Consts(TCP_KEEPIDLE=4, TCP_KEEPINTVL=5, TCP_KEEPCNT=6))
    check(s.opts == {so: 1, (t, 4): 60, (t, 5): 15, (t, 6): 4} and unset == [], f"linux: {s.opts}")
    # macOS before Python 3.10 has no TCP_KEEPALIVE constant: 0x10.
    s = FakeSock()
    unset = sw._set_tcp_keepalive(s, 60, 15, 4, "darwin", Consts(TCP_KEEPINTVL=0x101, TCP_KEEPCNT=0x102))
    check(s.opts == {so: 1, (t, 0x10): 60, (t, 0x101): 15, (t, 0x102): 4} and unset == [],
          f"macOS: {s.opts}")
    # Old Windows: SIO_KEEPALIVE_VALS, no probe count.
    s = FakeSock()
    unset = sw._set_tcp_keepalive(s, 60, 15, 4, "win32", Consts(SIO_KEEPALIVE_VALS=0x98000004))
    check(s.ioctls == [(0x98000004, (1, 60000, 15000))] and unset == ["tcp_keepalive_count"],
          f"old Windows: {s.ioctls} {unset}")
    s = FakeSock()
    unset = sw._set_tcp_keepalive(s, 60, 15, 4, "win32",
                                  Consts(TCP_KEEPIDLE=3, TCP_KEEPINTVL=17, TCP_KEEPCNT=16,
                                         SIO_KEEPALIVE_VALS=0x98000004))
    check(s.opts == {so: 1, (t, 3): 60, (t, 17): 15, (t, 16): 4} and not s.ioctls and unset == [],
          f"Windows 10: {s.opts}")


async def main():
    await t_defaults()
    await t_custom_values()
    await t_off()
    await t_bad_values_open_no_socket()
    t_platform_calls()
    print(f"ok tcp_keepalive_257_test: {checks} checks")


asyncio.run(main())
