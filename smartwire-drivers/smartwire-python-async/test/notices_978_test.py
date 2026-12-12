"""Offline: server notices reach the caller on every call path (issue #978).

#156 made query() keep notices. #978 asks to check every path: query()
(Result.notices and conn.notices), execute() (conn.notices), a failed
statement (conn.notices and the Result in e.results), stream()
(rows.result.notices and conn.notices) and executemany() (the notices of
every set).

A fake server answers. No appliance needed.
Run: python3 test/notices_978_test.py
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


def notice(text):
    return frame("N", b"NOTICE:  " + text.encode() + b"\0")


def answer(sql):
    t = frame("T", struct.pack(">h", 1) + b"x\0" + struct.pack(">ihib", 23, 4, -1, 0))
    row = frame("D", b"\x80" + struct.pack(">i", 5) + b"1")
    if sql.startswith("SELECT"):
        return notice("before rows") + t + row + notice("after rows") + frame("C", b"SELECT\0")
    if sql.startswith("INSERT"):
        return notice("ins " + sql.split("'")[1]) + frame("C", b"INSERT 0 1\0")
    if sql.startswith("BAD"):
        return notice("before the error") + frame("E", b"ERROR:  boom\n\0") + notice("after the error")
    return frame("C", sql.split()[0].encode() + b"\0")


async def serve(reader, writer):
    try:
        await reader.readexactly(5)
        while True:
            sql = (await reader.readuntil(b"\0"))[:-1].decode()
            writer.write(answer(sql) + frame("Z", b""))
            await writer.drain()
            await reader.readexactly(5)
    except (asyncio.IncompleteReadError, ConnectionError):
        pass
    finally:
        writer.close()


async def t_paths(conn):
    r = await conn.query("SELECT 1")
    check(r.notices == ["before rows", "after rows"], f"query(): Result.notices {r.notices}")
    check(conn.notices == r.notices, f"query(): conn.notices {conn.notices}")
    n = await conn.execute("INSERT INTO t VALUES ('a')")
    check(n == 1 and conn.notices == ["ins a"], f"execute(): conn.notices {conn.notices}")
    try:
        await conn.query("BAD")
        check(False, "BAD must fail")
    except SmartWireError as e:
        check(conn.notices == ["before the error", "after the error"],
              f"a failed statement: conn.notices {conn.notices}")
        check(e.results == [], f"no statement completed: {e.results}")
    async with conn.stream("SELECT 1") as rows:
        got = [r async for r in rows]
    check(got == [[1]] and rows.result.notices == ["before rows", "after rows"],
          f"stream(): result.notices {rows.result.notices}")
    check(conn.notices == ["before rows", "after rows"], f"stream(): conn.notices {conn.notices}")
    await conn.executemany("INSERT INTO t VALUES (?)", [("a",), ("b",), ("c",)])
    check(conn.notices == ["ins a", "ins b", "ins c"], f"executemany(): every set {conn.notices}")
    try:
        await conn.executemany("INSERT INTO t VALUES (?)", [("d",), ("e",), ("f", 1)])
    except SmartWireError:
        pass
    check(conn.notices == ["ins d", "ins e"], f"a failed executemany keeps the notices: {conn.notices}")


async def amain():
    server = await asyncio.start_server(serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, "127.0.0.1", "d", "u")
    conn.port = port
    try:
        await asyncio.wait_for(t_paths(conn), 30)
    finally:
        await conn.close()
        server.close()
    print("  ok t_paths")


def main():
    asyncio.run(amain())
    print(f"all ok ({checks} checks)")


main()
