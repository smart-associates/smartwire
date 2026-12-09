"""Live: #488 SET DATESTYLE refused, #466 two unloads give the rows once
(relative and absolute name), #450 tcp_keepalive='no' connects.
Needs SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD
(SMARTWIRE_TEST_DB default SWTEST). Creates SW466_PYA and drops it.
Exit: 0 pass, 1 fail, 2 no host."""
import asyncio
import os
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async  # noqa: E402

FAILS = []


def check(label, what, ok, detail=""):
    print("%s %s %-36s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append(what)


async def run(label, host, tmp):
    c = await smartwire_async.connect(
        host=host, database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], local_data_dir=tmp,
        tcp_keepalive="no")
    try:
        try:
            await c.query("SET DATESTYLE TO 'GERMAN'")
            check(label, "SET DATESTYLE refused", False, "no error")
        except smartwire_async.SmartWireError as e:
            check(label, "SET DATESTYLE refused", "#488" in str(e))
        r = await c.query("SELECT DATE '2024-03-04'")
        check(label, "date ISO after refusal", str(r.rows[0][0]) == "2024-03-04", repr(r.rows[0][0]))
        r = await c.query("SELECT count(*) FROM _v_table WHERE tablename='SW466_PYA'")
        if int(r.rows[0][0]):
            await c.query("DROP TABLE SW466_PYA")
        await c.query("CREATE TABLE SW466_PYA (i int, v varchar(20)) DISTRIBUTE ON RANDOM")
        try:
            for row in ("1,'a'", "2,null", "3,'c,d'"):
                await c.query("INSERT INTO SW466_PYA VALUES (%s)" % row)
            for name in ("rel.txt", os.path.join(tmp, "abs.txt")):
                for _ in range(2):
                    await c.query("CREATE EXTERNAL TABLE '%s' USING (REMOTESOURCE 'odbc' "
                                  "DELIMITER '|' NULLVALUE 'NULL') AS SELECT * FROM SW466_PYA" % name)
                p = os.path.join(tmp, os.path.basename(name))
                n = len(open(p).read().splitlines()) if os.path.exists(p) else -1
                check(label, "two unloads %s: 3 lines" % os.path.basename(name), n == 3, "lines=%d" % n)
        finally:
            await c.query("DROP TABLE SW466_PYA")
    finally:
        await c.close()


async def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        print("SKIP: SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for i, h in enumerate(hosts):
        with tempfile.TemporaryDirectory() as tmp:
            await run("host%d" % (i + 1), h, os.path.realpath(tmp))
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
