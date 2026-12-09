"""Live: typed result values and NCHAR padding (issue #453). Needs
SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD; SMARTWIRE_TEST_DB (SWTEST). Makes only the table
SW453_T and drops it. Exit 0 ok, 1 fail, 2 no host.
"""
import asyncio
import datetime as dt
import os
import sys
from decimal import Decimal

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402

SQL = ("SELECT 1::byteint a, 2::smallint b, 3::int c, 4::bigint d, 1.5::real e,"
       " 2.5::double precision f, true g, 12.30::numeric(10,2) h, '2024-01-02'::date i,"
       " '10:11:12.5'::time j, '2024-01-02 03:04:05.6'::timestamp k, 'ab'::nchar(4) l,"
       " 'x'::char(3) m, 'v'::varchar(5) n,"
       " 12345678901234567890.12::numeric(38,2) q")
WANT = [1, 2, 3, 4, 1.5, 2.5, True, Decimal("12.30"), dt.date(2024, 1, 2),
        dt.time(10, 11, 12, 500000), dt.datetime(2024, 1, 2, 3, 4, 5, 600000), "ab  ",
        "x  ", "v", Decimal("12345678901234567890.12")]


def same(row):
    return row == WANT and [type(v) for v in row] == [type(v) for v in WANT]


async def run(host):
    kw = dict(host=host, database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
              user=os.environ["SMARTWIRE_TEST_USER"],
              password=os.environ["SMARTWIRE_TEST_PASSWORD"])
    c = await sa.connect(**kw)
    t = await sa.connect(text_values=True, **kw)
    ok = True
    try:
        await c.execute("DROP TABLE SW453_T IF EXISTS")
        await c.execute("CREATE TABLE SW453_T AS " + SQL)
        notab = (await c.query(SQL)).rows[0]
        tab = (await c.query("SELECT * FROM SW453_T")).rows[0]
        print("ok  " if same(notab) else "FAIL", "no table", notab)
        print("ok  " if same(tab) else "FAIL", "table   ", tab)
        ok &= same(notab) and same(tab)
        old = (await t.query("SELECT * FROM SW453_T")).rows[0]
        good = all(isinstance(v, str) for v in old) and old[6] == "true" and old[11] == "ab  "
        print("ok  " if good else "FAIL", "text_values=True", old)
        ok &= good
        for sql in ("SELECT '0044-03-15 BC'::date", "SELECT d FROM (SELECT '0044-03-15 BC'::date d) x"):
            try:
                r = await c.query(sql)
                print("FAIL BC gave", r.rows)
                ok = False
            except sa.SmartWireError as e:
                print("ok   BC raises", e.sqlstate, str(e)[:60])
        await c.execute("ALTER TABLE SW453_T ADD COLUMN bc DATE")
        await c.execute("UPDATE SW453_T SET bc = '0044-03-15 BC'")
        try:
            await c.query("SELECT bc FROM SW453_T")
            print("FAIL table BC did not raise")
            ok = False
        except sa.SmartWireError as e:
            print("ok   table BC raises", e.sqlstate)
        after = (await c.query("SELECT 7")).rows
        print("ok  " if after == [[7]] else "FAIL", "connection usable after BC", after)
        ok &= after == [[7]]
        return ok
    finally:
        await c.execute("DROP TABLE SW453_T IF EXISTS")
        await c.close()
        await t.close()


async def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        return 2
    return 0 if all([await run(h) for h in hosts]) else 1

sys.exit(asyncio.run(main()))
