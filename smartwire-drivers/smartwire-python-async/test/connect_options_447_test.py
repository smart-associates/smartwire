"""Offline: connect() option and login errors are SmartWireError (issue #447).

Run: python3 test/connect_options_447_test.py
"""
import asyncio
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402
from smartwire_async import SmartWireError  # noqa: E402

KW = dict(host="127.0.0.1", database="D", user="U", password="p")


async def refused(**kw):
    """connect() must raise SmartWireError before any network I/O."""
    try:
        await asyncio.wait_for(sa.connect(**{**KW, **kw}), 5)
    except SmartWireError as e:
        return str(e)
    raise AssertionError(f"not refused: {kw}")


async def serve(handler):
    srv = await asyncio.start_server(handler, "127.0.0.1", 0)
    return srv, srv.sockets[0].getsockname()[1]


async def main():
    for bad in (70000, 0, -1, "5480", True, 54.8, None):
        await refused(port=bad)
    # password=None on a password login: SmartWireError, not AttributeError
    async def pw_server(r, w):
        await r.read(4)
        w.write(b"M6")     # version ok is not the point; fall to auth code
        w.close()
    # direct: the login helper with an AUTH_PASSWORD code and no password
    c = object.__new__(sa.Connection)
    sent = []

    async def fake_send(b):
        sent.append(b)
    c._send = fake_send
    try:
        await sa._send_password_auth(c, sa._AUTH_PASSWORD, None)
    except SmartWireError as e:
        assert "password" in str(e)
    else:
        raise AssertionError("password=None accepted")
    assert not sent
    # a Kerberos failure before the first token is SmartWireError
    async def boom():
        raise sa._kerberos.KerberosError("no ticket")
    c._kerberos_gss = boom
    try:
        await sa._run_kerberos(c, sa._AUTH_GSS)
    except SmartWireError:
        pass
    else:
        raise AssertionError("raw KerberosError")
    # a TCP reset in the login phase is SmartWireError
    async def rst(r, w):
        await r.read(4)
        import socket
        s = w.get_extra_info("socket")
        s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        w.transport.abort()
    srv, port = await serve(rst)
    try:
        await refused(port=port)
    finally:
        srv.close()
    print("all ok")

asyncio.run(main())
