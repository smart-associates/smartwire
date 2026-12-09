"""Live: INTERVAL, REAL and NCHAR from a table equal the server text of the
literal path (issue #475). Needs SMARTWIRE_TEST_HOSTS (comma list),
SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD. Makes only the table SW475_I
and drops it. Exit 0 ok, 1 fail, 2 no host.
"""
import asyncio, os, sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa
IV = ["-1 hour", "-1 month", "-13 months", "1 year", "2 years", "1 day", "2 days", "-1 day 2 hours",
      "-1 day -2 hours", "1 day -2 hours", "-26 hours", "0 seconds", "1 year -1 month", "1 mon 1 day 00:00:01.5",
      "-1 year -2 days -00:00:00.25", "13 months 3 days 04:05:06", "-0.5 seconds", "100 days"]
async def run(h):
    ok = True
    c = await sa.connect(host=h, database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"), user=os.environ["SMARTWIRE_TEST_USER"], password=os.environ["SMARTWIRE_TEST_PASSWORD"], text_values=True)
    try:
        cols = ", ".join(f"'{v}'::interval c{i}" for i, v in enumerate(IV))
        lit = (await c.query("SELECT " + cols + ", 1.1::real r1, 123456.789::real r2, 0.1::real r3, 1e30::real r4, 3.4e38::real r5, 1e-30::real r6, -2.5::real r7, 'äé€'::nchar(4) n1")).rows[0]
        await c.execute("DROP TABLE SW475_I IF EXISTS")
        await c.execute("CREATE TABLE SW475_I AS SELECT " + cols + ", 1.1::real r1, 123456.789::real r2, 0.1::real r3, 1e30::real r4, 3.4e38::real r5, 1e-30::real r6, -2.5::real r7, 'äé€'::nchar(4) n1")
        tab = (await c.query("SELECT * FROM SW475_I")).rows[0]
        for v, a, b in zip(IV + ["r"]*7 + ["nchar"], lit, tab):
            ok &= a == b
            print(("same " if a == b else "DIFF ") + f"{v!r:32} lit={a!r:28} tab={b!r}")
    finally:
        await c.execute("DROP TABLE SW475_I IF EXISTS"); await c.close()
    return ok
async def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        return 2
    return 0 if all([await run(h) for h in hosts]) else 1
sys.exit(asyncio.run(main()))
