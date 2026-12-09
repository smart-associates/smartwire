"""Live: Result.column_info from atttypmod (issue #577). Needs
SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD; SMARTWIRE_TEST_DB (SWTEST). Makes only the table
SW577_T and drops it. Exit 0 ok, 1 fail, 2 no host.
"""
import asyncio
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402

SQL = ("SELECT 1.5::numeric(5,2) a, 1::numeric(38,10) b, 1::numeric(18,0) c,"
       " 'x'::varchar(7) d, 'x'::char(3) e, 'x'::nvarchar(9) f, 'x'::nchar(4) g,"
       " 1::int h, x'01'::varbinary(11) j")
WANT = [(5, 2, None), (38, 10, None), (18, 0, None), (None, None, 7), (None, None, 3),
        (None, None, 9), (None, None, 4), (None, None, None), (None, None, 11)]


async def run(host):
    c = await sa.connect(host=host, database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
                         user=os.environ["SMARTWIRE_TEST_USER"],
                         password=os.environ["SMARTWIRE_TEST_PASSWORD"])
    ok = True
    try:
        await c.execute("DROP TABLE SW577_T IF EXISTS")
        await c.execute("CREATE TABLE SW577_T AS " + SQL)
        for what, sql in (("no table", SQL), ("table", "SELECT * FROM SW577_T")):
            res = await c.query(sql)
            got = [(x.precision, x.scale, x.length) for x in res.column_info]
            good = got == WANT and [x.name for x in res.column_info] == [n for n, _ in res.columns]
            print("ok  " if good else "FAIL", what, got)
            ok &= good
        return ok
    finally:
        await c.execute("DROP TABLE SW577_T IF EXISTS")
        await c.close()


async def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        return 2
    return 0 if all([await run(h) for h in hosts]) else 1

sys.exit(asyncio.run(main()))
