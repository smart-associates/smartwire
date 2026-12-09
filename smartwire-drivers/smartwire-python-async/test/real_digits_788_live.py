"""Live: REAL from a table keeps its float32 value, and a bind stores the
same value (issue #788). Needs SMARTWIRE_TEST_HOSTS (comma list),
SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD. Makes only the tables T788_A
and T788_B and drops them. Exit 0 ok, 1 fail, 2 no host.
"""
import asyncio, os, sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa
async def run(h):
    c = await sa.connect(host=h, database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"), user=os.environ["SMARTWIRE_TEST_USER"], password=os.environ["SMARTWIRE_TEST_PASSWORD"])
    ok = True
    try:
        for t in ("T788_A", "T788_B"):
            await c.execute(f"DROP TABLE {t} IF EXISTS")
        await c.execute("CREATE TABLE T788_A (ID INT, R4 REAL)")
        await c.execute("CREATE TABLE T788_B (ID INT, R4 REAL)")
        for v in ("1, 16777216", "2, 123456.79", "3, 1.1", "4, 3.4028e38"):
            await c.execute(f"INSERT INTO T788_A VALUES ({v})")
        rows = (await c.query("SELECT ID, R4 FROM T788_A ORDER BY ID")).rows
        want = {1: 16777216.0, 2: 123456.7890625, 3: 1.100000023841858, 4: 3.4028e38}
        for i, r in rows:
            exp = want[i]
            good = (r == exp) if i != 4 else (abs(r - exp) / exp < 1e-6)
            ok &= good
            print(("same " if good else "DIFF ") + f"id={i} got={r!r} want={exp!r}")
            await c.query_params("INSERT INTO T788_B VALUES (?, ?)", [i, r])
        n = (await c.query("SELECT COUNT(*) FROM T788_A a JOIN T788_B b ON a.ID=b.ID WHERE a.R4=b.R4")).rows[0][0]
        print("server equal rows:", n, "of 4")
        ok &= int(n) == 4
    finally:
        for t in ("T788_A", "T788_B"):
            await c.execute(f"DROP TABLE {t} IF EXISTS")
        await c.close()
    return ok
async def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        return 2
    return 0 if all([await run(h) for h in hosts]) else 1
sys.exit(asyncio.run(main()))
