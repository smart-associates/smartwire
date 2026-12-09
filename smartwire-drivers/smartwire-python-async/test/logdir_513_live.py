"""Live: a good load with local_data_dir and no LOGDIR (issue #513). Needs
SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD; SMARTWIRE_TEST_DB (SWTEST). Makes only the table
SW513_L (3 rows) and drops it. Exit 0 ok, 1 fail, 2 no host.
"""
import asyncio
import os
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402


async def run(host):
    with tempfile.TemporaryDirectory() as d:
        with open(os.path.join(d, "u1.csv"), "w") as fh:
            fh.write("1|a|2024-01-01\n2|b|2024-01-02\n3|c|2024-01-03\n")
        c = await sa.connect(host=host, database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
                             user=os.environ["SMARTWIRE_TEST_USER"],
                             password=os.environ["SMARTWIRE_TEST_PASSWORD"], local_data_dir=d)
        ok = True
        try:
            await c.execute("DROP TABLE SW513_L IF EXISTS")
            await c.execute("CREATE TABLE SW513_L (id INT, s VARCHAR(40), d DATE)")
            try:
                res = await c.query(f"INSERT INTO SW513_L SELECT * FROM EXTERNAL '{d}/u1.csv'"
                                    " (id int, s varchar(40), d date)"
                                    " USING (REMOTESOURCE 'odbc' DELIMITER '|')")
                print("ok   load", res.command_tag, res.notices[:1])
            except sa.SmartWireError as e:
                print("FAIL load raised:", str(e)[:120])
                ok = False
            n = (await c.query("SELECT count(*) FROM SW513_L")).rows
            print("ok  " if n == [[3]] else "FAIL", "count", n)
            ok &= n == [[3]]
            logs = [f for f in os.listdir(d) if f.endswith(".nzlog")]
            print("ok  " if logs else "FAIL", "log inside local_data_dir", logs)
            ok &= bool(logs)
        finally:
            await c.execute("DROP TABLE SW513_L IF EXISTS")
            await c.close()
        return ok


async def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        return 2
    return 0 if all([await run(h) for h in hosts]) else 1

sys.exit(asyncio.run(main()))
