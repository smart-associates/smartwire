"""Live: VARBINARY bytes (issue #449). Needs SMARTWIRE_TEST_HOSTS (comma list),
SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD; SMARTWIRE_TEST_DB (SWTEST).
Makes only the table SW449_B and drops it. Exit 0 ok, 1 fail, 2 no host.
"""
import asyncio
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402


async def run(host):
    c = await sa.connect(host=host, database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
                         user=os.environ["SMARTWIRE_TEST_USER"],
                         password=os.environ["SMARTWIRE_TEST_PASSWORD"])
    data = bytes(range(256))
    try:
        await c.execute("DROP TABLE SW449_B IF EXISTS")
        await c.execute("CREATE TABLE SW449_B (k INT, v VARBINARY(300))")
        await c.execute("INSERT INTO SW449_B VALUES (1, " + sa._literal(data) + ")")
        await c.execute("INSERT INTO SW449_B VALUES (2, " + sa._literal(b"") + ")")
        res = await c.query("SELECT v, length(v) FROM SW449_B ORDER BY k")
        r = res.rows
        ok = (r[0][0] == data and isinstance(r[0][0], bytes) and r[1][0] == b"")
        print("ok  " if ok else "FAIL", "256 values", type(r[0][0]), r[0][1])
        return ok
    finally:
        await c.execute("DROP TABLE SW449_B IF EXISTS")
        await c.close()


async def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        return 2
    return 0 if all([await run(h) for h in hosts]) else 1

sys.exit(asyncio.run(main()))
