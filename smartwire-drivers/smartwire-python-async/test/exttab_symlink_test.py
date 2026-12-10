"""Offline: local_data_dir refuses a final-component symlink (issue #37).

A symlink INSIDE local_data_dir that points OUTSIDE it passes the
realpath(parent)+basename check. A loopback fake server sends 'l' and 'u'
frames that name such a link, and drives the REAL Connection.query.
Run: python3 test/exttab_symlink_test.py
"""
import asyncio
import os
import struct
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from smartwire_async import Connection, SmartWireError  # noqa: E402

i32 = lambda n: struct.pack(">i", n)  # noqa: E731
MARK = b"\0\0\0\0"
READY = b"Z" + MARK + i32(0)
SECRET = b"DUMMY-SECRET-123\n"


async def _query(server_bytes, root, overwrite=False):
    seen = bytearray()
    done = asyncio.Event()

    async def fake_server(reader, writer):
        writer.write(server_bytes)
        await writer.drain()
        try:
            while True:
                chunk = await asyncio.wait_for(reader.read(65536), 2)
                if not chunk:
                    break
                seen.extend(chunk)
        except asyncio.TimeoutError:
            pass
        writer.close()
        done.set()

    server = await asyncio.start_server(fake_server, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, "test-host", "SYSTEM", "u")
    conn._local_data_dir = root
    conn._ext_refused = None
    conn._unload_overwrite = overwrite   # #656
    err = None
    try:
        await conn.query("select 1")
    except SmartWireError as e:
        err = str(e)
    await conn.close()
    await asyncio.wait_for(done.wait(), 5)   # the handler has read everything
    server.close()
    await server.wait_closed()
    return err, bytes(seen)


def _l_frame(path):
    return (b"l" + MARK + MARK + path.encode() + b"\0" + i32(1) + i32(0)
            + i32(65536))


def _u_frame(path, data):
    p = path.encode()
    return (b"u" + MARK + b"\0" * 26 + i32(len(p)) + p
            + b"U" + MARK + MARK + i32(1) + i32(len(data)) + data + i32(3))


async def main() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        tmp = os.path.realpath(tmp)
        root = os.path.join(tmp, "root")
        os.mkdir(root)
        outside = os.path.join(tmp, "victim.txt")
        with open(outside, "wb") as f:
            f.write(SECRET)
        link = os.path.join(root, "innocent.txt")
        os.symlink(outside, link)

        err, seen = await _query(_l_frame(link) + READY, root)
        assert err is not None and "symlink" in err, err
        assert SECRET not in seen, seen
        # ERROR, never DONE (DONE reads as an empty file), and the fixed
        # 12-byte frame (#37, #51, #292): no reason, no path.
        frame = bytes.fromhex("000000020002455200024f52")
        assert frame in seen, seen
        assert outside.encode() not in seen and root.encode() + b"'" not in seen, seen
        print("ok   'l' final-component symlink out of root: refused with the fixed ERROR frame")

        err, _ = await _query(_u_frame(link, b"PAYLOAD") + READY, root)
        assert err is not None and "exists" in err, err   # #656 default
        # unload_overwrite=True reaches the #51/#98 symlink check.
        err, _ = await _query(_u_frame(link, b"PAYLOAD") + READY, root, True)
        assert err is not None and "symlink" in err, err
        with open(outside, "rb") as f:
            assert f.read() == SECRET
        print("ok   'u' final-component symlink out of root: refused")

        # (#51) A hard link inside the root to the outside file: no upload,
        # no write.
        hard = os.path.join(root, "hard.dat")
        os.link(outside, hard)
        err, seen = await _query(_l_frame(hard) + READY, root)
        assert err is not None and "hard links" in err, err
        assert SECRET not in seen, seen
        err, _ = await _query(_u_frame(hard, b"EVIL") + READY, root, True)
        assert err is not None and "hard links" in err, err
        with open(outside, "rb") as f:
            assert f.read() == SECRET
        print("ok   hard link to an outside file: load and unload refused")

        inside = os.path.join(root, "real.dat")
        err, _ = await _query(_u_frame(inside, b"PAYLOAD") + READY, root)
        assert err is None, err
        with open(inside, "rb") as f:
            assert f.read() == b"PAYLOAD"
        print("ok   'u' to a regular file inside root: written")
    print("all exttab symlink tests passed")


if __name__ == "__main__":
    asyncio.run(main())
