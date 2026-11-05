"""Offline: Kerberos mode must authenticate the server (issue #42).

A loopback fake server drives the REAL connect() and Connection Kerberos
methods. The GSS context is replaced by a fake, so no KDC or libgssapi is
necessary. Run: python3 test/kerberos_mutual_test.py
"""
import asyncio
import os
import struct
import sys
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import smartwire_async  # noqa: E402
from smartwire_async import Connection, SmartWireError, _kerberos  # noqa: E402

MUTUAL = _kerberos.GSS_C_MUTUAL_FLAG
i32 = lambda n: struct.pack(">i", n)  # noqa: E731
_OID = _kerberos._OID_KRB5
_INNER = bytes([0x06, len(_OID)]) + _OID + b"\x01\x00" + b"\x6e\x00"
GSS_TOKEN = bytes([0x60, len(_INNER)]) + _INNER
SENDAUTH_REPLY = b"\x00" + i32(0) + i32(3) + b"\x6f\x01\x02"


class _FakeCtx(object):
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


async def _conn_with(server_bytes):
    async def fake_server(reader, writer):
        writer.write(server_bytes)
        await writer.drain()
        await asyncio.sleep(0.5)
        writer.close()

    server = await asyncio.start_server(fake_server, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    return server, Connection(reader, writer, "test-host", "SYSTEM", "u"), port


async def _expect_fail(coro, label):
    try:
        await coro
    except SmartWireError as e:
        return str(e)
    raise AssertionError(label + ": accepted")


async def test_bare_auth_ok_with_kerberos() -> None:
    # version 'N', database 'N', SSL 'N', USER/PROTOCOL/PID/CLIENT_TYPE 'N',
    # then 'R' + AUTH_OK with no Kerberos exchange.
    reply = b"N" * 7 + b"R" + i32(0)
    server, conn, port = await _conn_with(reply)
    await conn.close()
    msg = await _expect_fail(
        smartwire_async.connect(host="127.0.0.1", port=port, database="SYSTEM", user="u",
                                kerberos=True), "bare AUTH_OK")
    assert "AUTH_OK" in msg, msg
    server.close()
    print("ok   bare AUTH_OK with kerberos=True: refused")


async def test_sendauth_needs_verified_ap_rep() -> None:
    for second in (_kerberos.KerberosError("bad AP-REP"),
                   (None, True, 0), (None, False, MUTUAL)):
        server, conn, _ = await _conn_with(SENDAUTH_REPLY)
        with mock.patch.object(_kerberos, "Context",
                               _FakeCtx([(GSS_TOKEN, False, 0), second])):
            await _expect_fail(conn._kerberos_sendauth(), repr(second))
        await conn.close()
        server.close()
    server, conn, _ = await _conn_with(SENDAUTH_REPLY)
    with mock.patch.object(_kerberos, "Context",
                           _FakeCtx([(GSS_TOKEN, False, 0),
                                     (None, True, MUTUAL)])):
        await conn._kerberos_sendauth()
    await conn.close()
    server.close()
    print("ok   sendauth: unverified AP-REP refused; verified accepted")


async def test_gss_auth_ok_needs_mutual() -> None:
    for first in ((b"tok", False, MUTUAL), (b"tok", True, 0)):
        server, conn, _ = await _conn_with(b"R" + i32(0))
        with mock.patch.object(_kerberos, "Context", _FakeCtx([first])):
            await _expect_fail(conn._kerberos_gss(), repr(first))
        await conn.close()
        server.close()
    reply = b"R" + i32(8) + i32(2) + b"ok" + b"R" + i32(0)
    server, conn, _ = await _conn_with(reply)
    with mock.patch.object(_kerberos, "Context",
                           _FakeCtx([(b"tok", False, 0), (None, True, MUTUAL)])):
        await conn._kerberos_gss()
    await conn.close()
    server.close()
    print("ok   GSS: AUTH_OK refused until the context is mutual and complete")


def test_real_context_class_has_its_methods() -> None:
    # The fakes above replace Context completely, so they cannot see a
    # broken class body. The driver calls step() and, in every finally
    # block, close() on the real class: both must be Context methods.
    for name in ("__init__", "step", "close"):
        assert callable(getattr(_kerberos.Context, name, None)), \
            f"_kerberos.Context.{name} is missing"
    assert callable(_kerberos.require_mutual)
    print("ok   real Context class has __init__, step and close")


async def main() -> None:
    test_real_context_class_has_its_methods()
    await test_bare_auth_ok_with_kerberos()
    await test_sendauth_needs_verified_ap_rep()
    await test_gss_auth_ok_needs_mutual()
    print("all kerberos mutual tests passed")


if __name__ == "__main__":
    asyncio.run(main())
