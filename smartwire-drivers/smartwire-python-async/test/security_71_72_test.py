"""Offline regression tests for #71 and #72 (security audit run 3).

#71  A server load block size outside 1..16 MiB is refused with the EXTAB
     ERROR frame; before, block <= 0 looped without an await and froze the
     whole event loop.
#72  _Dbos._pos bounds the server-chosen varying index and needs each
     length word >= 2; before, a zero length word with an index of 2^31
     blocked the event loop for minutes per field.

No appliance, no network.
Run: python3 test/security_71_72_test.py
"""
import asyncio
import os
import struct
import sys
import tempfile
import time

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import smartwire_async as sa  # noqa: E402
from smartwire_async import SmartWireError  # noqa: E402

FAILS = []


def check(ok, msg):
    if not ok:
        FAILS.append(msg)
        print("FAIL " + msg)


class _W(object):
    def __init__(self):
        self.out = bytearray()

    def write(self, b):
        self.out.extend(b)

    async def drain(self):
        pass


async def _load(block, path):
    r = asyncio.StreamReader()
    r.feed_data(b"\0" * 4 + path.encode() + b"\0" + struct.pack(">i", 1)
                + struct.pack(">i", 0) + struct.pack(">i", block))
    c = object.__new__(sa.Connection)
    c._r, c._w, c._local_data_dir = r, _W(), None
    beats = [0]

    async def hb():
        while True:
            beats[0] += 1
            await asyncio.sleep(0.01)

    t = asyncio.ensure_future(hb())
    await asyncio.sleep(0.05)
    b0 = beats[0]
    await asyncio.wait_for(c._ext_load_file(), 2)
    await asyncio.sleep(0.05)
    t.cancel()
    return c, beats[0] - b0


def test_block_size():
    d = tempfile.mkdtemp()
    path = os.path.join(d, "in.dat")
    with open(path, "wb") as f:
        f.write(b"ROW1\nROW2\n")
    for block in (0, -1, (16 << 20) + 1):
        try:
            c, beats = asyncio.run(_load(block, path))
        except asyncio.TimeoutError:
            check(False, "#71 block %d: event loop frozen" % block)
            continue
        out = bytes(c._w.out)
        check(struct.pack(">i", 2) in out[4:8], "#71 block %d: no ERROR frame: %r" % (block, out[:16]))
        check(b"ROW1" not in out, "#71 block %d: data sent" % block)
        check(bytes.fromhex("000000020002455200024f52") in out,
              "#71 block %d: not the fixed 12-byte frame (#292)" % block)
    c, _ = asyncio.run(_load(4096, path))
    out = bytes(c._w.out)
    check(b"ROW1\nROW2\n" in out and out.endswith(struct.pack(">i", 3)), "#71 control load: %r" % out)
    print("ok   #71 load block size outside 1..16 MiB refused")


def _desc(offset):
    hdr = struct.pack(">9i", 0, 0, 0, 0, 0, 0, 4, 0, 1)
    fld = struct.pack(">9i", 16, 10, 10, offset, 0, 0, 0, 0, 0)
    return sa._Dbos(hdr + fld + b"\0" * 8)


def test_varying_walk():
    rec = b"\0" * 8
    for idx in (2147483647, -1, 2):
        d = _desc(idx)
        t = time.time()
        try:
            d._pos(rec, 0)
            check(False, "#72 index %d accepted" % idx)
        except SmartWireError as e:
            check("malformed" in str(e), "#72 index %d: %s" % (idx, e))
        check(time.time() - t < 1, "#72 index %d slow" % idx)
    try:
        _desc(1)._pos(rec, 0)
        check(False, "#72 zero length word accepted")
    except SmartWireError:
        pass
    ok = b"\0\0\0\0" + struct.pack("<H", 4) + b"ab"
    check(_desc(1)._pos(ok, 0) == 8, "#72 control walk")
    print("ok   #72 varying index walk bounded")


if __name__ == "__main__":
    test_block_size()
    test_varying_walk()
    if FAILS:
        print("%d failure(s)" % len(FAILS))
        sys.exit(1)
    print("all passed")
