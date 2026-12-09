"""Offline: Connection.execute() of a multi-statement text returns the TOTAL (#635).

Owner rule: for one execute of a text with several statements, the row
count is the total of the INSERT, UPDATE and DELETE statements. A text
with none of them keeps the count of the last statement. Before the fix,
execute() raised SmartWireError for any text with more than one statement.

Uses the fake NPS server of query_protocol_156_test.py (frames as the lab
appliances send them). Run: python3 test/execute_total_635_test.py
"""
import asyncio
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import query_protocol_156_test as base  # noqa: E402


class Nps(base.FakeNps):
    def stmt(self, s):
        u = s.strip().upper()
        if u.startswith("UPDATE"):
            return base.tag("UPDATE 2"), False
        if u.startswith("DELETE"):
            return base.tag("DELETE 4"), False
        if u.startswith("CREATE"):
            return base.tag("CREATE TABLE"), False
        return super().stmt(s)


async def run(fn):
    nps = Nps()
    server = await asyncio.start_server(nps.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = base.Connection(reader, writer, "test-host", "SWTEST", "test-user")
    conn._text_values = True
    try:
        await asyncio.wait_for(fn(conn), 10)
    finally:
        await conn.close()
        server.close()
        await server.wait_closed()


def eq(got, want, what):
    if got != want:
        raise AssertionError(f"FAILED: {what}: got {got!r}, want {want!r}")
    print("ok  ", what)


async def t_total(conn):
    eq(await conn.execute("INSERT INTO t VALUES (1); UPDATE t SET v=1; SELECT 1 AS x"),
       3, "insert 1 + update 2 + select: total 3, not the last count 0")
    eq(await conn.execute("DELETE FROM t; INSERT INTO t VALUES (1)"),
       5, "delete 4 + insert 1: total 5")


async def t_single_and_no_dml(conn):
    eq(await conn.execute("UPDATE t SET v=1"), 2, "one UPDATE keeps its count")
    eq(await conn.execute("CREATE TABLE t2(a int); SELECT 1 AS x"), 0,
       "no DML: the last statement count (0 for a SELECT without count)")
    eq(await conn.execute("-- only a comment"), 0, "comment only gives 0")


async def main():
    await run(t_total)
    await run(t_single_and_no_dml)


if __name__ == "__main__":
    asyncio.run(main())
