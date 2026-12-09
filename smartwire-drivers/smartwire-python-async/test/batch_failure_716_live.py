"""Live: a failed multi-statement execute() says what ran and the commit state (#716).

Statement 3 of the text is too long for VARCHAR(2). In autocommit the first two
statements stay committed (a second session sees 2 rows) and the error says
"committed". In a transaction nothing is committed (the second session sees 0)
and the error says "NOT committed".

Needs SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD; SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT
(default 5480). Makes only the table SW716_async and drops it.
Run: python3 test/batch_failure_716_live.py   Exit: 0 ok, 1 fail, 2 no host.
"""
import asyncio
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import smartwire_async  # noqa: E402

TEXT = ("INSERT INTO SW716_async VALUES ('a'); INSERT INTO SW716_async VALUES ('b');"
        " INSERT INTO SW716_async VALUES ('toolong'); INSERT INTO SW716_async VALUES ('d')")


async def connect(host):
    return await smartwire_async.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"])


async def count(obs):
    return (await obs.query("select count(*) from SW716_async")).rows[0][0]


async def one(host):
    ok = True
    obs = await connect(host)
    c = await connect(host)
    try:
        await obs.execute("drop table SW716_async if exists")
        await obs.execute("create table SW716_async(v varchar(2)) distribute on random")
        for mode in ("autocommit", "transaction"):
            await obs.execute("delete from SW716_async")
            if mode == "transaction":
                await c.execute("BEGIN")
            try:
                await c.execute(TEXT)
                msg, good = "no error", False
            except smartwire_async.SmartWireError as e:
                msg = str(e)
                good = ("statement 3 failed" in msg and "statements 1-2 ran (2 rows)" in msg
                        and (" and are committed" in msg if mode == "autocommit"
                             else "NOT committed" in msg and " and are committed" not in msg))
            seen = int(await count(obs))
            want = 2 if mode == "autocommit" else 0
            if mode == "transaction":
                await c.execute("ROLLBACK")
            print("%s %s %s: second session sees %s (want %s): %s"
                  % ("ok  " if good and seen == want else "FAIL", host.split(".")[0], mode, seen, want, msg))
            ok = ok and good and seen == want
    finally:
        await obs.execute("drop table SW716_async if exists")
        await c.close()
        await obs.close()
    return ok


async def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        return 2
    return 0 if all([await one(h) for h in hosts]) else 1

sys.exit(asyncio.run(main()))
