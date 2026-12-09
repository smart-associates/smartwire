"""Live: BC dates and years 1 to 99 from a table (issue #452). Needs
SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD; SMARTWIRE_TEST_DB (SWTEST). Makes only the table
SW452_D and drops it. Exit 0 ok, 1 fail, 2 no host.
"""
import asyncio
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402


async def run(host):
    kw = {}
    if "text_values" in sa.connect.__kwdefaults__:
        kw["text_values"] = True        # #453: this test checks the text form
    c = await sa.connect(host=host, database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
                         user=os.environ["SMARTWIRE_TEST_USER"],
                         password=os.environ["SMARTWIRE_TEST_PASSWORD"], **kw)
    try:
        await c.execute("DROP TABLE SW452_D IF EXISTS")
        await c.execute("CREATE TABLE SW452_D (k INT, d DATE, ts TIMESTAMP)")
        await c.execute("INSERT INTO SW452_D VALUES (1, '0044-03-15 BC', '0044-03-15 10:00:00 BC')")
        await c.execute("INSERT INTO SW452_D VALUES (2, '0005-06-07', '0005-06-07 00:00:01')")
        tab = (await c.query("SELECT d, ts FROM SW452_D ORDER BY k")).rows
        # The server's own text is the reference (no table = 'D' row path).
        ref = (await c.query("SELECT d::varchar(40), ts::varchar(40) FROM SW452_D ORDER BY k")).rows
        want = [["0044-03-15 BC", "0044-03-15 10:00:00 BC"], ["0005-06-07", "0005-06-07 00:00:01"]]
        ok = tab == want
        print("ok  " if ok else "FAIL", "table", tab, "server text", ref)
        return ok
    finally:
        await c.execute("DROP TABLE SW452_D IF EXISTS")
        await c.close()


async def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        return 2
    return 0 if all([await run(h) for h in hosts]) else 1

sys.exit(asyncio.run(main()))
