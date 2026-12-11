"""Regression tests for issue #233 (connect() cleanup and security_level).

1. A cancelled, timed-out or failed connect() left its TCP socket open:
   the server never saw EOF. Each failure path must close the socket
   before the error reaches the caller.
2. An invalid security_level was not checked: 9 hung for ever, -1 gave a
   cleartext session, "2" gave a struct.error. Only the integers 0 to 3
   pass, and the check runs before any network I/O.

A scripted fake server on a loopback socket answers each client message
with the next answer of its script, and records when the client closes
the socket (EOF).

Plain-script convention of this project (no pytest).
Run: python3 test/connect_cleanup_233_test.py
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


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


def err(text: str) -> bytes:
    body = text.encode() + b"\0"
    return b"E" + struct.pack(">i", len(body)) + body


def auth(code: int) -> bytes:
    return b"R" + struct.pack(">i", code)


# The 8 handshake messages of a version 6 cleartext login: version, database,
# secure session, user, protocol, remote pid, client type, client done.
HANDSHAKE = [N] * 7


class Scripted:
    """Answers message k of the client with script[k]. None, or the end of
    the script, means: stay silent. `eof` is set when the client closes."""

    def __init__(self, script):
        self.script = list(script)
        self.connections = 0
        self.eof = asyncio.Event()

    async def serve(self, reader, writer):
        self.connections += 1
        self.writer = writer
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
            self.eof.set()     # the client closed the socket
        finally:
            writer.close()


async def run_case(name, script, how, expect_error=None):
    srv = Scripted(script)
    server = await asyncio.start_server(srv.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    coro = sw.connect(host="127.0.0.1", port=port, database="SWTEST", user="u", password="p")
    try:
        if how == "timeout":
            try:
                await asyncio.wait_for(coro, 0.5)
                check(False, f"{name}: connect() must time out")
            except asyncio.TimeoutError:
                pass
        elif how == "cancel":
            task = asyncio.ensure_future(coro)
            await asyncio.sleep(0.3)
            task.cancel()
            try:
                await task
                check(False, f"{name}: connect() must be cancelled")
            except asyncio.CancelledError:
                pass
        else:
            try:
                await asyncio.wait_for(coro, 5)
                check(False, f"{name}: connect() must fail")
            except SmartWireError as e:
                check(expect_error in str(e), f"{name}: error text {expect_error!r}: {e}")
        # The socket must be closed when the error reaches the caller. Give
        # the loop a short time to deliver the FIN to the fake server.
        try:
            await asyncio.wait_for(srv.eof.wait(), 2)
        except asyncio.TimeoutError:
            check(False, f"{name}: the server saw no EOF: connect() leaked its socket")
        check(True, name)
    finally:
        server.close()
        await server.wait_closed()


class Level:
    """An integer type such as numpy.int64: it has __index__."""

    def __init__(self, v):
        self.v = v

    def __index__(self):
        return self.v


async def t_security_level():
    srv = Scripted([])
    server = await asyncio.start_server(srv.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    try:
        for bad in (9, 4, -1, "2", True, False, 2.0, None, b"2"):
            try:
                await asyncio.wait_for(sw.connect(host="127.0.0.1", port=port, database="SWTEST",
                                                  user="u", password="p", security_level=bad), 2)
                check(False, f"security_level={bad!r} must raise")
            except SmartWireError as e:
                check("0, 1, 2 or 3" in str(e), f"security_level={bad!r}: names the values: {e}")
        await asyncio.sleep(0.2)
        check(srv.connections == 0, f"invalid security_level: no network I/O ({srv.connections})")
    finally:
        server.close()
        await server.wait_closed()
    # An integer type with __index__ passes the check (the server then
    # stays silent; the timeout path closes the socket).
    srv = Scripted([])
    server = await asyncio.start_server(srv.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    try:
        try:
            await asyncio.wait_for(sw.connect(host="127.0.0.1", port=port, database="SWTEST",
                                              user="u", password="p", security_level=Level(1)), 0.5)
        except asyncio.TimeoutError:
            pass
        check(srv.connections == 1, "security_level with __index__ is accepted")
    finally:
        server.close()
        await server.wait_closed()


async def t_cancel_in_bootstrap():
    """#188 rule: a cancel during the session bootstrap statement (set
    nz_encoding) must not close the socket at once, because the server may
    still run the statement. The drain task closes it when it ends.
    #978 review M1 (docs/session-settings.md 9.10 step 3): this fake sends
    no cancel key, so no cancel goes out, and no drain deadline runs: the
    socket stays open after the drain time until the answer ends."""
    sw._DRAIN_SECONDS, saved = 1.0, sw._DRAIN_SECONDS
    # Login OK, then ReadyForQuery ('Z' and 8 bytes); the server then stays
    # silent on the first statement. The fake reads the 'P' message as a
    # huge length and so waits for EOF.
    srv = Scripted(HANDSHAKE + [auth(0) + b"Z" + b"\0" * 8])
    server = await asyncio.start_server(srv.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    try:
        task = asyncio.ensure_future(sw.connect(host="127.0.0.1", port=port, database="SWTEST",
                                                user="u", password="p"))
        await asyncio.sleep(0.3)
        task.cancel()
        try:
            await task
            check(False, "bootstrap cancel: connect() must be cancelled")
        except asyncio.CancelledError:
            pass
        await asyncio.sleep(0.2)
        check(not srv.eof.is_set(), "bootstrap cancel: the socket stays open while the drain runs")
        await asyncio.sleep(1.2)          # past the drain time of 1.0 s
        check(not srv.eof.is_set(), "bootstrap cancel with no cancel sent: no close mid-query")
        srv.writer.close()                # the server ends the session
        await asyncio.sleep(0.1)
    finally:
        sw._DRAIN_SECONDS = saved
        server.close()
        await server.wait_closed()


async def t_bootstrap_guard():
    """Review S3: the #233 guard for a cancel in the session bootstrap must
    fire. The fake sends BackendKeyData, receives the bootstrap statement,
    and answers it (an error, then 'Z') only after the cancel request.
    The drain then ends in step, and only the guard closes the socket:
    without it the socket stays open (a leak)."""
    pid, key = 4242, 777
    got_p = asyncio.Event()
    cancel_seen = asyncio.Event()
    eof = asyncio.Event()
    state = {"eof_before_cancel": None}

    def qframe(ch, body):
        return ch.encode() + b"\xff\xff\xff\xff" + struct.pack(">i", len(body)) + body

    async def serve(reader, writer):
        try:
            head = await reader.readexactly(4)
            if struct.unpack(">i", head)[0] == 16:          # a CancelRequest
                code, p, k = struct.unpack(">iii", await reader.readexactly(12))
                check((code, p, k) == (80877102, pid, key), f"the cancel request names the session: {p} {k}")
                state["eof_before_cancel"] = eof.is_set()
                cancel_seen.set()
                return
            await reader.readexactly(struct.unpack(">i", head)[0] - 4)
            for i in range(8):
                if i:
                    n = struct.unpack(">i", await reader.readexactly(4))[0]
                    await reader.readexactly(n - 4)
                if i < 7:
                    writer.write(N)
                else:
                    writer.write(auth(0) + b"K" + b"\0" * 8 + struct.pack(">ii", pid, key)
                                 + b"Z" + b"\0" * 8)
                await writer.drain()
            check(await reader.readexactly(5) == b"P\xff\xff\xff\xff", "the bootstrap statement")
            await reader.readuntil(b"\0")
            got_p.set()
            await cancel_seen.wait()
            writer.write(qframe("E", b"ERROR:  Query was cancelled.\n\0") + qframe("Z", b""))
            await writer.drain()
            await reader.read()            # returns b"" at EOF
            eof.set()
        except (asyncio.IncompleteReadError, ConnectionError):
            eof.set()
        finally:
            writer.close()

    server = await asyncio.start_server(serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    try:
        task = asyncio.ensure_future(sw.connect(host="127.0.0.1", port=port, database="SWTEST",
                                                user="u", password="p"))
        await asyncio.wait_for(got_p.wait(), 5)
        task.cancel()
        try:
            await task
            check(False, "bootstrap guard: connect() must be cancelled")
        except asyncio.CancelledError:
            pass
        await asyncio.wait_for(cancel_seen.wait(), 5)
        check(state["eof_before_cancel"] is False, "bootstrap guard: no EOF before the cancel request")
        try:
            await asyncio.wait_for(eof.wait(), 3)
        except asyncio.TimeoutError:
            check(False, "bootstrap guard: no EOF after the drain: the socket leaked")
    finally:
        server.close()
        await server.wait_closed()


async def main():
    await run_case("timeout, silent server", [], "timeout")
    await run_case("cancel, silent server", [], "cancel")
    await run_case("timeout after the user step", [N, N, N], "timeout")
    await run_case("version byte X", [b"X"], "error", "version negotiation: byte 0x58")
    await run_case("database error", [N, err("database 'SWTEST' does not exist")], "error",
                   "database 'SWTEST' does not exist")
    await run_case("secure session byte", [N, N, b"Q"], "error", "secure_session: byte 0x51")
    await run_case("user error", [N, N, N, err("bad user")], "error", "USER: authentication failed")
    await run_case("unsupported auth code", HANDSHAKE + [auth(99)], "error", "unsupported auth code 99")
    # After the login the server sends 'E' and the text with no length.
    await run_case("password refused", HANDSHAKE + [auth(3), b"E" + b"password authentication failed\0"],
                   "error", "password authentication failed")
    await t_security_level()
    await t_cancel_in_bootstrap()
    await t_bootstrap_guard()
    print(f"connect_cleanup_233_test: {checks} checks passed")


if __name__ == "__main__":
    asyncio.run(main())
