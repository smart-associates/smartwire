"""Regression test for the "auth error swallowed to a frame letter" defect.

Every handshake/auth "unexpected frame" check (_expect_n, version
negotiation, secure_session, the initial auth-response check, and the GSS
continuation loop) used to report only the wire frame letter on 'E' — e.g.
"GSS auth: expected 'R' continuation, got 0x45" — throwing away the
appliance's own ErrorResponse text. Live case: an appliance refusing auth
for a user pinned to AUTH LOCAL said exactly why, and the driver discarded
it, costing four rounds of guessing before the real cause was found by
hand.

Follows this project's existing plain-script test convention (test/live_e2e.py,
test/tls_e2e.py — no pytest dependency). Drives the real Connection over a
loopback asyncio socket pair with a synthetic ErrorResponse frame — no
appliance needed.

Run: python3 test/error_frame_test.py
"""
import asyncio
import os
import struct
import sys

# Run straight from a checkout, no install step: a script's sys.path[0] is its
# OWN directory (test/), not the cwd, so the documented `python3
# test/error_frame_test.py` cannot see the package without this. Matches
# test/literal_nul_test.py and test/live_e2e.py.
sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import smartwire_async  # noqa: E402
from smartwire_async import Connection, SmartWireError  # noqa: E402


async def _write_error_body(writer: asyncio.StreamWriter, msg: str) -> None:
    body = msg.encode("utf-8")
    writer.write(struct.pack(">i", len(body)) + body)
    await writer.drain()


async def test_expect_n_surfaces_server_message() -> None:
    server_msg = ("authentication method 'GSSAPI' not permitted for user; "
                  "account is pinned to AUTH LOCAL")

    async def fake_server(reader, writer):
        writer.write(b"E")
        await _write_error_body(writer, server_msg)
        await asyncio.sleep(0.2)   # keep the socket open past the client's read
        writer.close()

    server = await asyncio.start_server(fake_server, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]

    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, "test-host", "SYSTEM", "test-user")

    try:
        await conn._expect_n("USER")
        raise AssertionError("expect_n should have raised on 'E'")
    except SmartWireError as e:
        msg = str(e)
        assert "AUTH LOCAL" in msg, f"must contain the server's own wording: {msg}"
        assert "authentication failed" in msg, f"must say authentication failed: {msg}"
        assert "'E'" in msg, f"frame letter kept as secondary context: {msg}"
        print(f"ok test_expect_n_surfaces_server_message: {msg}")
    finally:
        writer.close()
        server.close()
        await server.wait_closed()


async def test_expect_n_non_error_frame_keeps_old_letter_report() -> None:
    async def fake_server(reader, writer):
        writer.write(b"Z")   # some other unexpected frame, no body
        await writer.drain()
        await asyncio.sleep(0.2)
        writer.close()

    server = await asyncio.start_server(fake_server, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]

    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, "test-host", "SYSTEM", "test-user")

    try:
        await conn._expect_n("USER")
        raise AssertionError("expect_n should have raised on 'Z'")
    except SmartWireError as e:
        msg = str(e)
        assert "expected 'N'" in msg, f"non-error frame must keep the old report: {msg}"
        print(f"ok test_expect_n_non_error_frame_keeps_old_letter_report: {msg}")
    finally:
        writer.close()
        server.close()
        await server.wait_closed()


async def test_load_missing_file_sends_error_frame() -> None:
    """(#29) A load from a missing client file must answer the server with
    ERROR + int16-length message + int16-length object, raise the file error
    and leave the connection closed."""
    fname = "/tmp/sw29_no_such_dir/missing.dat"
    seen = {}

    async def fake_server(reader, writer):
        await reader.readuntil(b"\0")                    # the 'P' query
        writer.write(b"l\xff\xff\xff\xff" + b"\0\0\0\0" + fname.encode() + b"\0"
                     + struct.pack(">iii", 1, 0, 16384))  # host version, format, block
        await writer.drain()
        seen["version"] = await reader.readexactly(4)
        seen["status"] = struct.unpack(">i", await reader.readexactly(4))[0]
        ml = struct.unpack(">H", await reader.readexactly(2))[0]
        seen["msg"] = (await reader.readexactly(ml)).decode()
        ol = struct.unpack(">H", await reader.readexactly(2))[0]
        seen["obj"] = (await reader.readexactly(ol)).decode()
        writer.close()                                   # the server ends the session
        seen["rest"] = None

    server = await asyncio.start_server(fake_server, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, "test-host", "SYSTEM", "test-user")
    try:
        try:
            await asyncio.wait_for(conn.query("SELECT 1"), 5)
            raise AssertionError("the load must fail")
        except SmartWireError as e:
            assert "No such file" in str(e), str(e)
        assert conn._closed, "connection must be marked closed"
        try:
            await asyncio.wait_for(conn.query("SELECT 1"), 5)
            raise AssertionError("a later call must fail at once")
        except SmartWireError as e:
            assert str(e) == "connection closed", str(e)
        assert seen["version"] == struct.pack(">i", 1)
        assert seen["status"] == 2, seen                  # EXTAB_SOCK_ERROR
        assert "No such file" in seen["msg"], seen
        assert seen["obj"] == fname, seen
        print("ok test_load_missing_file_sends_error_frame")
    finally:
        server.close()


async def main() -> None:
    await test_expect_n_surfaces_server_message()
    await test_expect_n_non_error_frame_keeps_old_letter_report()
    await test_load_missing_file_sends_error_frame()
    print("ALL OK")


if __name__ == "__main__":
    asyncio.run(main())
