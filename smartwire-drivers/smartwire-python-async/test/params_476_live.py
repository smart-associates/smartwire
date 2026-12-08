"""Live: query_params values (issue #476). Needs SMARTWIRE_TEST_HOSTS
(comma list), SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD;
SMARTWIRE_TEST_DB (SWTEST). Makes no object. Exit 0 ok, 1 fail, 2 no host.
"""
import asyncio
import datetime as dt
import enum
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402


class E(enum.IntEnum):
    A = 1


async def run(host):
    c = await sa.connect(host=host, database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
                         user=os.environ["SMARTWIRE_TEST_USER"],
                         password=os.environ["SMARTWIRE_TEST_PASSWORD"])
    ok = True
    try:
        # bytes: see varbinary_bytes_449_live.py (a table is needed; a
        # no-table select gives the server text X'01FF').
        cases = [("SELECT ?::nvarchar(100)", {"a": 1, "b": None}, '{"a": 1, "b": null}'),
                 ("SELECT ?::nvarchar(100)", [1, "x"], '[1, "x"]'),
                 ("SELECT ?::int", E.A, 1)]
        for sql, v, want in cases:
            got = (await c.query_params(sql, [v])).rows[0][0]
            print("ok  " if got == want else "FAIL", repr(v), "->", repr(got))
            ok &= got == want
        aware = dt.datetime(2024, 1, 2, 3, 4, 5, tzinfo=dt.timezone(dt.timedelta(hours=5)))
        try:
            await c.query_params("SELECT ?::timestamp", [aware])
            print("FAIL aware datetime accepted")
            ok = False
        except sa.SmartWireError as e:
            print("ok   aware datetime refused:", str(e)[:50])
        print("ok  " if (await c.query("SELECT 1")).rows == [[1]] else "FAIL", "session usable")
        return ok
    finally:
        await c.close()


async def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        return 2
    return 0 if all([await run(h) for h in hosts]) else 1

sys.exit(asyncio.run(main()))
