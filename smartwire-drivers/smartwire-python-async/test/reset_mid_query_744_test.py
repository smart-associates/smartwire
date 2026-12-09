"""Regression test for issue #744: a TCP reset during a query.

A reset of the socket while a query runs (an appliance restart, a firewall)
raised a raw ConnectionResetError or ConnectionAbortedError. The caller
catches SmartWireError, so the error escaped. The log also said that the
CLIENT closed the connection while a query ran (the NPS 7.2 restart text).

This test runs a fake server that reads a query and resets the socket
(SO_LINGER 0, so the kernel sends RST). It asserts:
1. the query raises SmartWireError, chained to the socket error;
2. the log names the server or network close, not the client close;
3. the connection is closed, and the next call fails with SmartWireError.

Plain-script convention (no pytest).

Run: python3 test/reset_mid_query_744_test.py
"""
import asyncio
import logging
import os
import socket
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from smartwire_async import Connection, SmartWireError  # noqa: E402

checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


class Capture(logging.Handler):
    def __init__(self):
        super().__init__(level=logging.WARNING)
        self.lines = []

    def emit(self, record):
        self.lines.append(record.getMessage())


async def peer_resets(reader, writer):
    # Read one simple query, then reset the socket without an answer.
    await reader.readexactly(1 + 4)
    await reader.readuntil(b"\0")
    sock = writer.get_extra_info("socket")
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    writer.transport.abort()


async def reset_before_send():
    """The server resets an idle connection; the next query sends into the
    dead socket. Live on NPS 11.2 this raised a raw ConnectionResetError
    from the query send (a write that does not use _send)."""
    async def idle_reset(reader, writer):
        sock = writer.get_extra_info("socket")
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        writer.transport.abort()

    server = await asyncio.start_server(idle_reset, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, "127.0.0.1", "SWTEST", "test-user")
    conn.port = port
    try:
        await asyncio.sleep(0.2)          # the RST arrives; the link is idle
        err = None
        try:
            await asyncio.wait_for(conn.query("SELECT 9"), 10)
        except Exception as e:      # noqa: BLE001
            err = e
        check(isinstance(err, SmartWireError),
              f"a query on a reset idle link raises SmartWireError, not {type(err).__name__}: {err!r}")
        check(conn._closed, "the connection is closed after the reset")
    finally:
        await conn.close()
        server.close()
        await server.wait_closed()


async def main():
    server = await asyncio.start_server(peer_resets, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, "127.0.0.1", "SWTEST", "test-user")
    conn.port = port
    capture = Capture()
    logger = logging.getLogger("smartwire_async")
    logger.addHandler(capture)
    try:
        err = None
        try:
            await asyncio.wait_for(conn.query("SELECT 1"), 10)
        except Exception as e:      # noqa: BLE001 - the test inspects the type
            err = e
        check(err is not None, "a reset link must raise an error")
        check(isinstance(err, SmartWireError),
              f"a reset must raise SmartWireError, not {type(err).__name__}: {err!r}")
        check(isinstance(err.__cause__, OSError),
              f"the SmartWireError keeps the socket error as its cause: {err.__cause__!r}")
        check(any("the server closed the connection" in m for m in capture.lines),
              f"the log names the server or network close: {capture.lines}")
        check(not any("NPS 7.2 restarts" in m for m in capture.lines),
              f"the log must not blame a client close: {capture.lines}")
        check(conn._closed, "the connection is closed after a reset")
        try:
            await conn.query("SELECT 9")
            check(False, "a call after the reset must fail")
        except SmartWireError:
            check(True, "a call after the reset raises SmartWireError")
    finally:
        logger.removeHandler(capture)
        await conn.close()
        server.close()
        await server.wait_closed()
    await reset_before_send()
    print(f"[OK] reset_mid_query_744_test: {checks} checks passed")


if __name__ == "__main__":
    asyncio.run(main())
