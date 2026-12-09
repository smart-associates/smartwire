"""Live: execute() of a multi-statement text gives the total (#635).

Needs SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD; SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT
(default 5480). Makes only the table SW635_T and drops it.
Run: python3 test/execute_total_635_live.py   Exit: 0 ok, 1 fail, 2 no host.
"""
import asyncio
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import smartwire_async  # noqa: E402


async def one(host):
    c = await smartwire_async.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"])
    try:
        await c.execute("drop table SW635_T if exists")
        await c.execute("create table SW635_T(id int, v int) distribute on (id)")
        got = await c.execute(
            "insert into SW635_T select 1,0 union all select 2,0 union all select 3,0;"
            " update SW635_T set v=9 where id<3; select 1")
        none = await c.execute("select 1; select 2")
    finally:
        await c.execute("drop table SW635_T if exists")
        await c.close()
    ok = got == 5 and none == 0
    print("%s %s: total %s (want 5); selects only %s (want 0)"
          % ("ok  " if ok else "FAIL", host.split(".")[0], got, none))
    return ok


async def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        return 2
    return 0 if all([await one(h) for h in hosts]) else 1

sys.exit(asyncio.run(main()))
