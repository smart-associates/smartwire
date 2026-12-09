"""Live: a load that the server stops at MAXERRORS (issue #477). Needs
SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD; SMARTWIRE_TEST_DB (SWTEST). Makes only the table
SW477_L (3 rows of input) and drops it. Exit 0 ok, 1 fail, 2 no host.
"""
import asyncio
import os
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402


async def run(host):
    c = await sa.connect(host=host, database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
                         user=os.environ["SMARTWIRE_TEST_USER"],
                         password=os.environ["SMARTWIRE_TEST_PASSWORD"])
    ok = True
    try:
        with tempfile.TemporaryDirectory() as d:
            with open(os.path.join(d, "l.dat"), "w") as fh:
                fh.write("1\nxx\n3\n")                     # row 2 is bad
            await c.execute("DROP TABLE SW477_L IF EXISTS")
            await c.execute("CREATE TABLE SW477_L (a int) DISTRIBUTE ON RANDOM")
            try:
                await c.execute(f"INSERT INTO SW477_L SELECT * FROM EXTERNAL '{d}/l.dat' (a int)"
                                f" USING (REMOTESOURCE 'odbc' MAXERRORS 1 LOGDIR '{d}')")
                print("FAIL the load did not raise")
                ok = False
            except sa.SmartWireError as e:
                good = "maxerrors" in str(e).lower()
                print("ok  " if good else "FAIL", "error:", str(e)[:100])
                ok &= good
            logs = sorted(f for f in os.listdir(d) if f.endswith((".nzlog", ".nzbad")))
            print("ok  " if len(logs) == 2 else "FAIL", "log files", logs)
            ok &= len(logs) == 2
            n = (await c.query("SELECT count(*) FROM SW477_L")).rows
            print("ok  " if n in ([[0]], [["0"]]) else "FAIL", "same session, count", n)
            ok &= n in ([[0]], [["0"]])
        return ok
    finally:
        if not c._closed:
            await c.execute("DROP TABLE SW477_L IF EXISTS")
            await c.close()


async def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        return 2
    return 0 if all([await run(h) for h in hosts]) else 1

sys.exit(asyncio.run(main()))
