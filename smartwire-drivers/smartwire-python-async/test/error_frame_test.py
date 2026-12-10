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

# #889: the missing path is inside a fresh temporary directory, so no other
# process on a shared host can have created it.
import atexit as _atexit, tempfile as _tempfile  # noqa: E402
MISSING_DIR = _tempfile.mkdtemp(prefix="sw29_")
_atexit.register(os.rmdir, MISSING_DIR)
MISSING = os.path.join(MISSING_DIR, "missing.dat")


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
    """(#29, #292) A load from a missing client file must answer the server
    with the fixed 12-byte ERROR frame (no path, no errno), raise the file
    error with the server text, and keep the connection."""
    fname = MISSING
    seen = {}
    marker = b"\0\0\0\0"

    async def fake_server(reader, writer):
        await reader.readuntil(b"\0")                    # the 'P' query
        writer.write(b"l\xff\xff\xff\xff" + b"\0\0\0\0" + fname.encode() + b"\0"
                     + struct.pack(">iii", 1, 0, 16384))  # host version, format, block
        await writer.drain()
        seen["version"] = await reader.readexactly(4)
        seen["frame"] = await reader.readexactly(12)
        body = b"Transaction rolled back by client\0"
        writer.write(b"E" + marker + struct.pack(">i", len(body)) + body
                     + b"Z" + marker + struct.pack(">i", 0))
        await writer.drain()
        await reader.readuntil(b"\0")                    # the next query, same session
        done = b"SELECT 1\0"
        writer.write(b"C" + marker + struct.pack(">i", len(done)) + done
                     + b"Z" + marker + struct.pack(">i", 0))
        await writer.drain()
        await asyncio.sleep(0.2)
        writer.close()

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
            assert "Transaction rolled back by client" in str(e), str(e)
        assert not conn._closed, "connection must stay open"
        res = await asyncio.wait_for(conn.query("SELECT 1"), 5)
        assert res.command_tag == "SELECT 1", res
        assert seen["version"] == struct.pack(">i", 1)
        assert seen["frame"] == bytes.fromhex("000000020002455200024f52"), seen
        assert fname.encode() not in seen["frame"], seen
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
