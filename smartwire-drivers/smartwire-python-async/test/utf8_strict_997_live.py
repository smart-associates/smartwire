"""Live: valid UTF-8 in NCHAR and NVARCHAR still reads unchanged (issue #997).

Needs SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB. Makes the table i997_utf8
and drops it at the end. Small queries only (NPS 7.2 is fragile).
Exit 0 ok, 1 fail, 2 no host.

Both servers refuse to store invalid UTF-8 in NVARCHAR, so the 22021 path
is proven offline (utf8_strict_997_test.py). Here: the strict decode must
not change good data on the table path ('Y' rows) and the text path ('D'
rows, a query with no FROM), and NCHAR keeps its padding.
"""
import asyncio
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402

GOOD = ["€uro Š ž œ Ÿ", "café ż €"]


def report(ok, what):
    print(("ok   " if ok else "FAIL ") + what)
    return ok


async def run(host):
    ok = True
    c = await sa.connect(host=host, database=os.environ["SMARTWIRE_TEST_DB"],
                         user=os.environ["SMARTWIRE_TEST_USER"],
                         password=os.environ["SMARTWIRE_TEST_PASSWORD"])
    try:
        try:
            await c.query("DROP TABLE i997_utf8")
        except sa.SmartWireError:
            pass                                    # not there: a clean start
        await c.query("CREATE TABLE i997_utf8 (k INT, nv NVARCHAR(40), nc NCHAR(14))"
                      " DISTRIBUTE ON RANDOM")
        try:
            for k, g in enumerate(GOOD):
                await c.query_params("INSERT INTO i997_utf8 VALUES (?, ?, ?)", [k, g, g])
            rows = (await c.query("SELECT nv, nc FROM i997_utf8 ORDER BY k")).rows
            ok &= report([r[0] for r in rows] == GOOD, f"NVARCHAR reads unchanged: {rows!r}")
            ok &= report([r[1] for r in rows] == [g.ljust(14) for g in GOOD],
                         f"NCHAR(14) reads unchanged and padded: {[r[1] for r in rows]!r}")
            text = (await c.query(f"SELECT CAST('{GOOD[1]}' AS NVARCHAR(20))")).rows
            ok &= report(text == [[GOOD[1]]], f"text row (no FROM) reads unchanged: {text!r}")
            async with c.stream("SELECT nv FROM i997_utf8 ORDER BY k") as rows:
                got = [r async for r in rows]
            ok &= report(got == [[g] for g in GOOD], f"stream reads unchanged: {got!r}")
        finally:
            await c.query("DROP TABLE i997_utf8")
    finally:
        await c.close()
    return ok


async def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    ok = True
    for h in hosts:
        print(f"-- host {hosts.index(h) + 1}")
        ok &= await run(h)
    return 0 if ok else 1


sys.exit(asyncio.run(main()))
