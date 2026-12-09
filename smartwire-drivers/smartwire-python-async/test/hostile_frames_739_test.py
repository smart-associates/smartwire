"""Offline: malformed 'D' rows and a duplicate 'Z' raise (#739).

Before the fix, the 'D' parse had no bound on the value length: a length
past the body or below 4, a row with too few values and a row with too
many values gave wrong rows as a success or a raw struct.error. A second
'Z' made every later call read the answer of the call before it. Now each
case raises SmartWireError and closes the connection. An unknown message
type and a parser abort 'x' already raised; this test keeps them so.

A fake server on a loopback socket sends scripted frames for each query.
Plain-script convention of this project (no pytest).
Run: python3 test/hostile_frames_739_test.py
"""
import asyncio
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from smartwire_async import Connection, SmartWireError  # noqa: E402

VARCHAR = 1043


def frame(ch, body):
    return ch + b"\xff\xff\xff\xff" + struct.pack(">i", len(body)) + body


def rowdesc(names):
    b = struct.pack(">h", len(names))
    for n in names:
        b += n + b"\0" + struct.pack(">ihib", VARCHAR, -1, -1, 0)
    return frame(b"T", b)


def val(v):
    return struct.pack(">i", len(v) + 4) + v


Z = frame(b"Z", b"")
ONE = rowdesc([b"a"])
TWO = rowdesc([b"a", b"b"])
SEL = frame(b"C", b"SELECT\0")


async def run(answers, sqls):
    queue = list(answers)

    async def serve(reader, writer):
        try:
            while True:
                await reader.readexactly(5)
                await reader.readuntil(b"\0")
                writer.write(queue.pop(0) if queue else b"")
                await writer.drain()
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            writer.close()

    server = await asyncio.start_server(serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, "test-host", "SWTEST", "test-user")
    out = []
    for sql in sqls:
        try:
            res = await asyncio.wait_for(conn.query(sql), 5)
            rs = res if isinstance(res, list) else [res]
            out.append(("ok", [r.rows for r in rs]))
        except SmartWireError as e:
            out.append(("err", str(e)))
        except Exception as e:  # a raw error is a failure of this test
            out.append(("RAW", f"{type(e).__name__}: {e}"))
        # The data of a stray frame arrives with its answer; give the loop
        # one turn so that it is in the reader buffer, as on a real link.
        await asyncio.sleep(0.05)
    try:
        await conn.close()
    except Exception:
        pass
    server.close()
    return out


def closed(name, answer, words):
    out = asyncio.run(run([answer, answer], ["select 1", "select 2"]))
    assert out[0][0] == "err" and words in out[0][1], (name, out)
    assert "connection is closed" in out[0][1], (name, out)
    assert out[1][0] == "err", (name, "the connection must stay closed", out)
    print(f"ok   {name}: {out[0][1]}")


def main():
    closed("1 value length past the body",
           ONE + frame(b"D", b"\x80" + struct.pack(">i", 1004) + b"abc") + SEL + Z,
           "value length 1004")
    closed("2 value length 0",
           TWO + frame(b"D", b"\xc0" + struct.pack(">i", 0) + val(b"xy")) + SEL + Z,
           "value length 0")
    closed("3 row with too few values",
           TWO + frame(b"D", b"\xc0" + val(b"ab")) + SEL + Z, "ends before column 2")
    closed("4 row with too many values",
           ONE + frame(b"D", b"\xc0" + val(b"ab") + val(b"cd")) + SEL + Z,
           "after its last column")
    closed("5 unknown message type",
           ONE + frame(b"Q", b"ZZZZZZZZZ") + frame(b"D", b"\x80" + val(b"ab")) + SEL + Z,
           "unexpected message type")

    good1 = ONE + frame(b"D", b"\x80" + val(b"r1")) + SEL + Z
    good2 = ONE + frame(b"D", b"\x80" + val(b"r2")) + SEL + Z
    out = asyncio.run(run([good1 + Z, good2], ["select 1", "select 2", "select 3"]))
    assert out[0] == ("ok", [[["r1"]]]), out
    assert out[1][0] == "err" and "after ReadyForQuery" in out[1][1], out
    assert out[2][0] == "err", out   # never the answer of another query
    print(f"ok   6 duplicate Z: {out[1][1]}")

    out = asyncio.run(run([b"x\xff\xff\xff\xff\0\0\0\0" + frame(b"C", b"INSERT 0 5\0") + Z,
                           good2], ["insert 1", "select 2"]))
    assert out[0][0] == "err" and "parser abort" in out[0][1], out
    assert out[1] == ("ok", [[["r2"]]]), out
    print(f"ok   7 parser abort: {out[0][1]}")

    a = TWO + frame(b"D", b"\xc0" + val(b"ab") + val(b"")) \
        + frame(b"D", b"\x80" + val(b"cd")) + SEL + Z
    out = asyncio.run(run([a, a], ["select 1", "select 2"]))
    assert out == [("ok", [[["ab", ""], ["cd", None]]])] * 2, out
    print("ok   good answers stay a success")
    print("all #739 checks passed")


def test_streamreader_has_private_buffer():
    # The idle-stream guard reads StreamReader._buffer. If a Python release
    # renames it, the guard turns off in silence. This test makes that loud.
    import asyncio
    assert hasattr(asyncio.StreamReader(), "_buffer")


if __name__ == "__main__":
    test_streamreader_has_private_buffer()
    main()

