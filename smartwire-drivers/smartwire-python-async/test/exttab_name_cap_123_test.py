"""Offline regression test for #123: a server-sent external-table file name
with no NUL terminator, and an out-of-range log directory length, must fail
and close the connection instead of buffering without bound.
No appliance, no network.
Run: python3 test/exttab_name_cap_123_test.py
"""
import asyncio
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import smartwire_async as sa  # noqa: E402
from smartwire_async import SmartWireError  # noqa: E402

CAP = sa._MAX_EXT_NAME


class _W(object):
    def __init__(self):
        self.closed = False

    def write(self, b):
        pass

    async def drain(self):
        pass

    def close(self):
        self.closed = True


def _conn(data):
    r = asyncio.StreamReader()
    r.feed_data(data)
    r.feed_eof()
    c = object.__new__(sa.Connection)
    c._r, c._w, c._local_data_dir = r, _W(), None
    return c, r


async def _run(coro_fn, data):
    c, r = _conn(data)
    try:
        await asyncio.wait_for(coro_fn(c), 5)
        return c, None, len(data) - len(r._buffer)
    except SmartWireError as e:
        return c, e, len(data) - len(r._buffer)


def main():
    long = b"A" * (4 * CAP)
    c, err, used = asyncio.run(_run(lambda c: c._ext_load_file(), b"\0" * 4 + long))
    assert err is not None and "file name" in str(err), err
    assert used <= 4 + CAP, used
    assert c._w.closed
    print("ok   'l' name capped after %d bytes, connection closed" % used)

    c, err, used = asyncio.run(_run(lambda c: c._ext_receive_log(), struct.pack(">i", 4) + b"dir\0" + long))
    assert err is not None and "file name" in str(err), err
    assert used <= 8 + CAP, used
    print("ok   'e' name capped after %d bytes" % used)

    for n in (-1, CAP + 1):
        c, err, _ = asyncio.run(_run(lambda c: c._ext_receive_log(), struct.pack(">i", n)))
        assert err is not None and "log directory length" in str(err), (n, err)
    print("ok   'e' log directory length refused outside 0..%d" % CAP)

    name = b"B" * (CAP - 1)
    c, err, _ = asyncio.run(_run(lambda c: c._read_ext_cname(), name + b"\0"))
    assert err is None and not c._w.closed
    print("ok   name of %d bytes accepted" % len(name))
    print("PASS exttab_name_cap_123_test")


if __name__ == "__main__":
    main()
