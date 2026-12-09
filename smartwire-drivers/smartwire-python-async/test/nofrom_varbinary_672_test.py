"""Offline: a query with no FROM gives VARBINARY as bytes (issue #672).

NPS sends a 'D' text row with VARBINARY (oid 2568) as the text X'00FF'
(measured on NPS 7.2 and 11.2). The table path gives bytes (#449). A fake
NPS server on a loopback socket sends the frames; the real Connection.query
reads them. BOOLEAN is True on both paths and stays so.

Plain-script convention of this project (no pytest).
Run: python3 test/nofrom_varbinary_672_test.py
"""
import asyncio
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

from smartwire_async import Connection, SmartWireError  # noqa: E402


def frame(ch, body):
    return ch.encode() + b"\xff\xff\xff\xff" + struct.pack(">i", len(body)) + body


def answer(cols, values):
    t = struct.pack(">h", len(cols))
    for name, oid in cols:
        t += name.encode() + b"\0" + struct.pack(">ihib", oid, -1, -1, 0)
    d = bytes([0xFF << (8 - len(cols)) & 0xFF])
    for v in values:
        d += struct.pack(">i", len(v) + 4) + v
    return (frame("P", b"blank\0") + frame("T", t) + frame("D", d)
            + frame("C", b"SELECT\0") + frame("Z", b""))


ROWS = {
    "ok": ([("B", 16), ("VB", 2568), ("HX", 2569)], [b"t", b"X'00FF'", b"X''"]),
    "bad": ([("VB", 2568)], [b"00FF"]),
}


async def serve(reader, writer):
    try:
        while True:
            await reader.readexactly(5)
            sql = (await reader.readuntil(b"\0"))[:-1].decode()
            writer.write(answer(*ROWS[sql]))
            await writer.drain()
    except (asyncio.IncompleteReadError, ConnectionError):
        pass
    finally:
        writer.close()


async def run(text_values):
    server = await asyncio.start_server(serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, "test-host", "SWTEST", "test-user")
    conn._text_values = text_values
    try:
        rows = (await asyncio.wait_for(conn.query("ok"), 10)).rows
        b, vb, hx = rows[0]
        assert vb == b"\x00\xff" and isinstance(vb, bytes), ("#672 VARBINARY", text_values, vb)
        assert hx == b"", ("#672 empty hex literal", text_values, hx)
        if not text_values:
            assert b is True, ("BOOLEAN stays True", b)
        try:
            await asyncio.wait_for(conn.query("bad"), 10)
            raise AssertionError("#672 a VARBINARY text that is not X'..' must raise")
        except SmartWireError as exc:
            assert "X'..'" in str(exc), exc
        rows = (await asyncio.wait_for(conn.query("ok"), 10)).rows
        assert rows[0][1] == b"\x00\xff", "#672 the connection is usable after the error"
    finally:
        await conn.close()
        server.close()
        await server.wait_closed()


async def main():
    await run(False)
    await run(True)
    print("all ok")


asyncio.run(main())
