"""Offline: a load that the server stops at MAXERRORS (issue #477).

The server answers such a load with 'x' (parser abort), 'e' (the log
files), 'E' (the reason) and 'Z'. The old driver raised at 'x' and closed
the socket while the statement ran (#188 risk on NPS 7.2): the server
error, the log files and the session were lost. A fake NPS on a loopback
socket drives the REAL Connection.

Plain-script convention of this project (no pytest).
Run: python3 test/maxerrors_477_test.py
"""
import asyncio
import logging
import os
import struct
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import smartwire_async as sw  # noqa: E402
from smartwire_async import Connection, SmartWireError  # noqa: E402

i32 = lambda n: struct.pack(">i", n)  # noqa: E731
MARK = b"\0\0\0\0"
MAXERR = "ERROR:  External Table : count of bad input rows reached maxerrors limit"


def ready():
    return b"Z" + MARK + i32(0)


def tag(t):
    b = t.encode() + b"\0"
    return b"C" + MARK + i32(len(b)) + b + ready()


def err(text):
    b = text.encode() + b"\0"
    return b"E" + MARK + i32(len(b)) + b


def log_frames(log_dir):
    d = log_dir.encode() + b"\0"
    return (b"e" + MARK + i32(len(d)) + d + b"sw477\0" + i32(1)
            + i32(9) + b"load log\n" + i32(0))


class FakeNps:
    """RAW* queries get self.raw[sql] and then the server stays silent;
    other queries get 'SELECT 1'. Cancel requests are counted."""

    def __init__(self):
        self.raw = {}
        self.cancels = 0

    async def serve(self, reader, writer):
        try:
            first = await reader.readexactly(1)
            if first == b"\0":
                await reader.readexactly(15)
                self.cancels += 1
                writer.close()
                return
            while True:
                sql = (first + await reader.readuntil(b"\0"))[5:-1].decode()
                writer.write(self.raw[sql] if sql in self.raw else tag("SELECT 1"))
                await writer.drain()
                first = await reader.readexactly(1)
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            writer.close()


async def session(nps):
    server = await asyncio.start_server(nps.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    r, w = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(r, w, "127.0.0.1", "SWTEST", "u")
    conn.port = port
    conn._backend_key = (1, 2)
    return server, conn


async def fails(conn, sql):
    try:
        await asyncio.wait_for(conn.query(sql), 15)
    except SmartWireError as e:
        return str(e)
    raise AssertionError(f"{sql} must fail")


async def t_maxerrors_keeps_session():
    with tempfile.TemporaryDirectory() as tmp:
        nps = FakeNps()
        nps.raw["RAW"] = b"x" + MARK + MARK + log_frames(tmp) + err(MAXERR) + ready()
        server, conn = await session(nps)
        try:
            msg = await fails(conn, "RAW")
            assert "maxerrors limit" in msg, msg
            assert not conn._closed, "the session must stay open"
            assert os.path.exists(os.path.join(tmp, "sw477.nzlog")), os.listdir(tmp)
            res = await asyncio.wait_for(conn.query("SELECT 1"), 5)
            assert res.command_tag == "SELECT 1", res
            assert nps.cancels == 0, "no cancel for an answer that came"
        finally:
            conn._abandon()
            server.close()
    print("ok   MAXERRORS: server error, log file, session kept")


async def t_x_then_z_without_error():
    nps = FakeNps()
    nps.raw["RAW"] = b"x" + MARK + MARK + ready()
    server, conn = await session(nps)
    try:
        msg = await fails(conn, "RAW")
        assert "parser abort" in msg, msg
        assert not conn._closed
        res = await asyncio.wait_for(conn.query("SELECT 1"), 5)
        assert res.command_tag == "SELECT 1"
    finally:
        conn._abandon()
        server.close()
    print("ok   x then Z with no error: an error, never success; session kept")


async def t_x_then_silence_cancels_then_closes():
    saved, sw._DRAIN_SECONDS = sw._DRAIN_SECONDS, 1.0
    nps = FakeNps()
    nps.raw["RAW"] = b"x" + MARK + MARK
    server, conn = await session(nps)
    try:
        loop = asyncio.get_running_loop()
        t0 = loop.time()
        msg = await fails(conn, "RAW")
        assert "parser abort" in msg and loop.time() - t0 < 5, msg
        assert nps.cancels >= 1, "a cancel must go before the close (#188)"
        assert conn._closed
    finally:
        sw._DRAIN_SECONDS = saved
        conn._abandon()
        server.close()
    print("ok   x then silence: cancel first, then close, error names the abort")


async def main():
    logging.disable(logging.CRITICAL)
    await t_maxerrors_keeps_session()
    await t_x_then_z_without_error()
    await t_x_then_silence_cancels_then_closes()
    print("all ok")


asyncio.run(main())
