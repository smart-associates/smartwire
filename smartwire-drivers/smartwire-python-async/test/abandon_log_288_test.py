"""Regression test for issue #288: the log text when a link closes.

The driver logs "closing the connection ... while a query still runs (NPS 7.2
restarts ...)" only when the CLIENT closes the link during a running query.
That warning is true for a client close: NPS 7.2 aborts its backend when a
socket closes mid-query. When the SERVER or the network closes the link, the
client did not close anything. The log must then name the real reason: the
server closed the connection.

This test runs a fake server that reads a query and closes the socket without
an answer. It asserts the log text for that peer close. It also asserts that
a client-side abandon during a running query keeps the NPS 7.2 text.

Plain-script convention (no pytest).

Run: python3 test/abandon_log_288_test.py
"""
import asyncio
import logging
import os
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
    """Keeps the text of every record that the driver logs."""

    def __init__(self):
        super().__init__(level=logging.WARNING)
        self.lines = []

    def emit(self, record):
        self.lines.append(record.getMessage())


async def peer_closes(reader, writer):
    # Read one simple query ('Q', int32 length, SQL and a NUL), then close
    # the socket without an answer. This is the server or network closing
    # the link while the query runs.
    try:
        await reader.readexactly(1 + 4)
        await reader.readuntil(b"\0")
    finally:
        writer.close()


async def peer_close_log():
    server = await asyncio.start_server(peer_closes, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, "127.0.0.1", "SWTEST", "test-user")
    conn.port = port
    capture = Capture()
    logger = logging.getLogger("smartwire_async")
    logger.addHandler(capture)
    try:
        try:
            await asyncio.wait_for(conn.query("SELECT 1"), 10)
            check(False, "a closed link must raise an error")
        except SmartWireError:
            pass
    finally:
        logger.removeHandler(capture)
        await conn.close()
        server.close()
        await server.wait_closed()
    return capture.lines, conn


async def client_abandon_log():
    # A client-side abandon during a running query keeps the NPS 7.2 text.
    async def idle(reader, writer):
        try:
            await reader.read()
        finally:
            writer.close()

    server = await asyncio.start_server(idle, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, "127.0.0.1", "SWTEST", "test-user")
    conn.port = port
    conn._in_step = False
    capture = Capture()
    logger = logging.getLogger("smartwire_async")
    logger.addHandler(capture)
    try:
        conn._abandon()
    finally:
        logger.removeHandler(capture)
        server.close()
        await server.wait_closed()
    return capture.lines


async def main():
    lines, conn = await peer_close_log()
    text = " | ".join(lines)
    check(any("the server closed the connection" in m for m in lines),
          f"a peer close logs the real reason: {lines}")
    check(not any("while a query still runs" in m for m in lines),
          f"a peer close must not claim the client closed: {lines}")
    check(not any("NPS 7.2 restarts" in m for m in lines),
          f"a peer close must not mention the NPS 7.2 restart: {text}")
    check(conn._closed, "the connection is closed after a peer close")

    lines = await client_abandon_log()
    check(any("while a query still runs" in m and "NPS 7.2 restarts" in m for m in lines),
          f"a client close during a running query keeps the NPS 7.2 text: {lines}")

    print(f"[OK] abandon_log_288_test: {checks} checks passed")


if __name__ == "__main__":
    asyncio.run(main())
