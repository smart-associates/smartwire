"""Offline: Connection.stream(sql, params) binds '?' values (issue #978).

The Arrow, Singer and Airbyte wrappers stream a SELECT with a bound value
(a bookmark, a cursor). Before, stream() took SQL text only, and the
wrappers called the private smartwire_async._render_params(). The rules:
  - stream(sql, params) sends exactly the text that query_params(sql,
    params) sends: strings quoted with every quote doubled, NULL for None,
    '?' in literals, quoted identifiers and comments untouched;
  - params as a keyword works too; params=None sends the text as it is;
  - a wrong count, a NUL in a string, or params that is not a list or
    tuple raises SmartWireError at stream(), and nothing is sent.

A fake server answers. No appliance needed.
Run: python3 test/stream_params_978_test.py
"""
import asyncio
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402
from smartwire_async import Connection, SmartWireError  # noqa: E402

checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


def frame(ch, body):
    return ch.encode() + b"\xff\xff\xff\xff" + struct.pack(">i", len(body)) + body


def rows(n):
    t = struct.pack(">h", 1) + b"x\0" + struct.pack(">ihib", 23, 4, -1, 0)
    out = frame("T", t)
    for i in range(n):
        v = str(i).encode()
        out += frame("D", b"\x80" + struct.pack(">i", len(v) + 4) + v)
    return out + frame("C", b"SELECT\0") + frame("Z", b"")


class FakeNps:
    def __init__(self):
        self.sql = []

    async def serve(self, reader, writer):
        try:
            await reader.readexactly(5)
            while True:
                self.sql.append((await reader.readuntil(b"\0"))[:-1].decode())
                writer.write(rows(3))
                await writer.drain()
                await reader.readexactly(5)
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            writer.close()


async def with_conn(fn):
    nps = FakeNps()
    server = await asyncio.start_server(nps.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, "127.0.0.1", "d", "u")
    conn.port = port
    try:
        await asyncio.wait_for(fn(conn, nps), 30)
    finally:
        await conn.close()
        server.close()
    print(f"  ok {fn.__name__}")


SQL = ("SELECT x FROM t /* ? */ WHERE \"c?\" = ? AND name = ? AND n = ? AND d IS ? "
       "AND tag = '?'")
PARAMS = ["O'Brien'); DROP TABLE t; --", "x", 7, None]


async def t_same_binding_as_query_params(conn, nps):
    async with conn.stream(SQL, PARAMS) as rs:
        got = [r async for r in rs]
    check(got == [[0], [1], [2]], f"the rows: {got}")
    await conn.query_params(SQL, PARAMS)
    check(len(nps.sql) == 2 and nps.sql[0] == nps.sql[1],
          f"stream() sends what query_params() sends: {nps.sql}")
    sent = nps.sql[0]
    check("'O''Brien''); DROP TABLE t; --'" in sent and "/* ? */" in sent and '"c?"' in sent
          and "tag = '?'" in sent and " 7 " in sent and "NULL" in sent and sent.count("?") == 3,
          f"quotes doubled, NULL, '?' in literals, identifiers and comments untouched: {sent}")


async def t_keyword_and_none(conn, nps):
    async with conn.stream("SELECT x FROM t WHERE k = ?", params=(5,), fetch_size=2) as rs:
        got = [r async for r in rs]
    check(got == [[0], [1], [2]], f"params as a keyword: {got}")
    check(nps.sql[-1] == sa._render_params("SELECT x FROM t WHERE k = ?", (5,)),
          f"the same render: {nps.sql[-1]}")
    async with conn.stream("SELECT x FROM t") as rs:
        await rs.__anext__()
    check(nps.sql[-1] == "SELECT x FROM t", f"params None: the text as it is: {nps.sql[-1]}")


async def t_bad_params_send_nothing(conn, nps):
    for sql, params, text in [("SELECT ? , ?", [1], "parameter 2 not supplied"),
                              ("SELECT ?", [1, 2], "2 parameters supplied"),
                              ("SELECT ?", ["a\0b"], "NUL"),
                              ("SELECT ?", "ab", "must be a sequence"),
                              ("SELECT ?", b"a", "must be a sequence"),
                              ("SELECT ?", {"k": 1}, "must be a sequence")]:
        try:
            conn.stream(sql, params)
            check(False, f"{params!r} must raise")
        except SmartWireError as e:
            check(text in str(e), f"{params!r}: {text!r} in {e}")
    check(nps.sql == [], f"nothing was sent: {nps.sql}")
    check(not conn._busy, "the connection is free")


async def amain():
    for fn in (t_same_binding_as_query_params, t_keyword_and_none, t_bad_params_send_nothing):
        await with_conn(fn)


def main():
    asyncio.run(amain())
    print(f"all ok ({checks} checks)")


main()
