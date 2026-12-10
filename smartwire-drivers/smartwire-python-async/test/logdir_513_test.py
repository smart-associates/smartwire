"""Offline: a good load with local_data_dir must not fail on its log file
(issue #513). The server sends the .nzlog to its default /tmp after it has
committed the rows. The old driver refused that path and raised after 'Z',
so a retry loaded the rows twice. A fake NPS drives the REAL Connection.
Run: python3 test/logdir_513_test.py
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


def answer(log_dir, name=b"SW513"):
    d = log_dir.encode() + b"\0"
    tag = b"INSERT 0 3\0"
    return (b"e" + MARK + i32(len(d)) + d + name + b"\0" + i32(1) + i32(9) + b"load log\n" + i32(0)
            + b"C" + MARK + i32(len(tag)) + tag + b"Z" + MARK + i32(0))


class FakeNps:
    def __init__(self, raw):
        self.raw = raw

    async def serve(self, reader, writer):
        try:
            while True:
                first = await reader.readexactly(1)
                await reader.readuntil(b"\0")
                writer.write(self.raw)
                await writer.drain()
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            writer.close()


async def run(raw, root):
    server = await asyncio.start_server(FakeNps(raw).serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    r, w = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(r, w, "127.0.0.1", "SWTEST", "u")
    conn._local_data_dir = root
    try:
        res = await asyncio.wait_for(conn.query("LOAD"), 5)
        again = await asyncio.wait_for(conn.query("LOAD"), 5)   # in step after
        return res, again
    finally:
        conn._abandon()
        server.close()


async def main():
    logging.disable(logging.CRITICAL)
    with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryDirectory() as outside:
        root = os.path.join(tmp, "root")
        os.mkdir(root)
        # 1. Log dir outside local_data_dir: the file goes inside, a notice.
        try:
            res, _ = await run(answer(outside), root)
        except SmartWireError as e:
            raise AssertionError(f"a committed load must not raise: {e}")
        assert res.update_count == 3, res
        assert os.path.exists(os.path.join(root, "SW513.nzlog")), os.listdir(root)
        assert not os.listdir(outside), "nothing outside local_data_dir"
        assert any("log file" in n for n in res.notices), res.notices
        print("ok   log outside root: written inside, notice, no error")
        # 2. Refused inside too (a symlink at the final name): discarded.
        os.unlink(os.path.join(root, "SW513.nzlog"))
        os.symlink(os.path.join(outside, "x"), os.path.join(root, "SW513.nzlog"))
        res, _ = await run(answer(outside), root)
        assert res.update_count == 3 and not os.path.exists(os.path.join(outside, "x"))
        # #656: the link is never followed; the log gets a fresh name
        # (two runs: .2 and .3).
        assert any("SW513.nzlog.3" in n for n in res.notices), res.notices
        print("ok   log symlink inside root: not followed, fresh name, notice, no error")
        # 3. Log dir inside the root: written there, no notice.
        for name in ("SW513.nzlog", "SW513.nzlog.2", "SW513.nzlog.3"):
            os.unlink(os.path.join(root, name))
        sub = os.path.join(root, "logs")
        os.mkdir(sub)
        res, _ = await run(answer(sub), root)
        assert os.path.exists(os.path.join(sub, "SW513.nzlog")) and not res.notices
        print("ok   log inside root: written, no notice")
    print("all ok")


if __name__ == "__main__":
    asyncio.run(main())
