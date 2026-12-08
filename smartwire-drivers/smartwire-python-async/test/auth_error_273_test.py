"""Regression tests for issue #273 (a wrong database shows no reason).

NPS sends the text after a login 'E' in three forms:
  bare:        text up to a NUL (a bad password);
  framed:      a 4-byte marker (zero or 0xFFFFFFFF), an int32 length, the
               text (a wrong database name);
  length-only: an int32 length, the text.
The login loop read 500 bytes and split at the first NUL, so the framed form
gave "authentication failed: " with nothing after it. The test drives
connect() against a scripted fake server for each form, and checks that the
reader never reads past the frame and has one deadline.

Plain-script convention of this project (no pytest).
Run: python3 test/auth_error_273_test.py
"""
import asyncio
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import smartwire_async as sw  # noqa: E402
from smartwire_async import SmartWireError  # noqa: E402

checks = 0
N = b"N"
HANDSHAKE = [N] * 7
TEXT = "Database 'NOSUCHDB' does not exist."


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


def auth(code):
    return b"R" + struct.pack(">i", code)


def framed(text, marker=b"\0\0\0\0"):
    body = text.encode() + b"\0"
    return marker + struct.pack(">i", len(body)) + body


def length_only(text):
    body = text.encode() + b"\0"
    return struct.pack(">i", len(body)) + body


class Scripted:
    def __init__(self, script):
        self.script = list(script)

    async def serve(self, reader, writer):
        try:
            k = 0
            while True:
                head = await reader.readexactly(4)
                await reader.readexactly(struct.unpack(">i", head)[0] - 4)
                reply = self.script[k] if k < len(self.script) else None
                k += 1
                if reply is not None:
                    writer.write(reply)
                    await writer.drain()
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            writer.close()


async def connect_error(final):
    """connect() against a server whose 8th answer is `final`."""
    srv = Scripted(HANDSHAKE + [final])
    server = await asyncio.start_server(srv.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    try:
        try:
            await asyncio.wait_for(sw.connect(host="127.0.0.1", port=port, database="NOSUCHDB",
                                              user="u", password="p"), 10)
        except SmartWireError as e:
            return str(e)
        raise AssertionError("connect() must fail")
    finally:
        server.close()
        await server.wait_closed()


async def t_connect_forms():
    for name, frame in (("framed zero marker", framed(TEXT)),
                        ("framed 0xFFFFFFFF marker", framed(TEXT, b"\xff\xff\xff\xff")),
                        ("length-only", length_only(TEXT)),
                        ("bare", TEXT.encode() + b"\0")):
        msg = await connect_error(auth(0) + b"E" + frame)
        check(msg == "authentication failed: " + TEXT, f"{name}: {msg!r}")
    # The server closes right after the text, with no NUL (bare form).
    msg = await connect_error(auth(0) + b"E" + TEXT.encode())
    check(TEXT in msg, f"bare, no NUL, closed: {msg!r}")


async def t_empty_and_silent():
    # A framed text of length 0: say that the server gave no reason.
    msg = await connect_error(auth(0) + b"E" + b"\0\0\0\0" + struct.pack(">i", 0))
    check("the server gave no reason" in msg, f"framed length 0: {msg!r}")
    # The marker alone, then silence: the one deadline ends the read.
    saved, sw._HS_ERROR_SECONDS = sw._HS_ERROR_SECONDS, 0.5
    try:
        loop = asyncio.get_running_loop()
        t0 = loop.time()
        msg = await connect_error(auth(0) + b"E" + b"\0\0\0\0")
        check(loop.time() - t0 < 4, "the deadline ends a silent server")
        check("no more within" in msg, f"silent server: {msg!r}")
        # Text that arrives in pieces, slower than the deadline in total: the
        # deadline is for the whole read, not for each piece. Part of the
        # text is kept.
        body = TEXT.encode() + b"\0"
        full = b"\0\0\0\0" + struct.pack(">i", len(body) + 50) + body
        msg = await connect_error(auth(0) + b"E" + full)
        check(TEXT in msg and "no more within" in msg, f"short framed text: {msg!r}")
    finally:
        sw._HS_ERROR_SECONDS = saved
    # A corrupt length is refused, not read.
    msg = await connect_error(auth(0) + b"E" + b"\0\0\0\0" + struct.pack(">i", 0x7FFFFFFF))
    check("out of range" in msg, f"corrupt length: {msg!r}")


async def t_never_past_the_frame():
    """The reader takes the bytes of the frame and no more."""
    for name, frame in (("framed", framed(TEXT)), ("length-only", length_only(TEXT)),
                        ("bare", TEXT.encode() + b"\0")):
        reader = asyncio.StreamReader()
        reader.feed_data(frame + b"NEXTFRAME")
        c = sw.Connection(reader, _NullWriter(), "h", "d", "u")
        why = await c._read_error_body()
        check(why == TEXT, f"{name}: {why!r}")
        check(await reader.readexactly(9) == b"NEXTFRAME", f"{name}: the reader read past the frame")


class _NullWriter:
    def get_extra_info(self, _name):
        return None

    def close(self):
        pass


async def main():
    await t_connect_forms()
    await t_empty_and_silent()
    await t_never_past_the_frame()
    print(f"ok auth_error_273_test: {checks} checks")


asyncio.run(main())
