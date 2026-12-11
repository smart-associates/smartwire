"""Live: the PR #1010 review fixes of python-async (#978, #1024).

Needs SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB. Each host gets:
  - login (#1024: SET CLIENT_VERSION is the first statement); on NPS 11
    and later a JSON, a JSONB and a JSONPATH value with their own OIDs;
  - query_timeout 0.5 s on a small cross join (256 rows, 3 ways, about
    1.5 s): sqlstate 57014 after a sent cancel, the connection usable;
    this runs once per host (NPS 7.2: small data, never a close mid-query);
  - a query_timeout whose cancel send fails: the statement runs on and
    gives its result, never 57014, and the socket stays open;
  - stream(sql, params);
  - executemany: a batch, and a failed set that rolls the batch back;
  - a pool: release with an open transaction rolls it back.
Objects: I978_T and I978_E, dropped at the end.
Run: SMARTWIRE_TEST_HOSTS=... python3 test/review_1010_978_live.py
"""
import asyncio
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402
from smartwire_async import Connection, SmartWireError  # noqa: E402

HEAVY = "SELECT COUNT(DISTINCT a.N * b.N + c.N) FROM I978_T a, I978_T b, I978_T c"
checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")
    print(f"    ok {msg}")


def kw(host):
    return dict(host=host, database=os.environ["SMARTWIRE_TEST_DB"],
                user=os.environ["SMARTWIRE_TEST_USER"],
                password=os.environ["SMARTWIRE_TEST_PASSWORD"])


async def setup(c):
    await c.execute("DROP TABLE I978_T IF EXISTS")
    await c.execute("DROP TABLE I978_E IF EXISTS")
    await c.execute("CREATE TABLE I978_T (N INT) DISTRIBUTE ON RANDOM")
    await c.execute("CREATE TABLE I978_E (K INT, V VARCHAR(20)) DISTRIBUTE ON RANDOM")
    await c.execute("INSERT INTO I978_T VALUES (1)")
    for _ in range(8):
        await c.execute("INSERT INTO I978_T SELECT N + (SELECT COUNT(*) FROM I978_T) FROM I978_T")


async def json_types(c):
    for typ, text, oid in (("JSON", '{"a":1}', 2652), ("JSONB", '{"a":1}', 2653),
                           ("JSONPATH", '$."a"', 2654)):
        r = await c.query(f"SELECT '{text}'::{typ} AS V")
        check(r.columns[0][1] == oid and isinstance(r.rows[0][0], str) and "a" in r.rows[0][0],
              f"{typ} comes as its own type: oid {r.columns[0][1]}, value {r.rows[0][0]!r}")


async def timeout_cancel(c):
    c.query_timeout = 0.5
    t = time.monotonic()
    n = c.cancels_sent
    try:
        r = await c.query(HEAVY)
        check(False, f"the timeout must fire (the statement ended: {r.rows})")
    except SmartWireError as e:
        dt = time.monotonic() - t
        check(e.sqlstate == "57014" and "sent a cancel request" in str(e),
              f"57014 after a sent cancel in {dt:.2f} s: {e}")
    check(c.cancels_sent == n + 1 and not c._closed, "one cancel sent; the connection is open")
    c.query_timeout = 0
    check((await c.query("SELECT 1")).rows == [[1]], "the connection is usable")


async def failed_cancel(c):
    real = Connection._send_cancel

    async def refused(self):
        raise OSError("cancel refused (live test)")
    Connection._send_cancel = refused
    c.query_timeout = 0.2
    n = c.cancels_sent
    try:
        t = time.monotonic()
        r = await c.query(HEAVY)
        dt = time.monotonic() - t
        check(r.rows == [[65791]] and dt > 0.2,
              f"no cancel sent: the statement ran on to its result in {dt:.2f} s")
        check(not c._closed and c.cancels_sent == n, "no close mid-query, no cancel counted")
    finally:
        Connection._send_cancel = real
        c.query_timeout = 0


async def stream_params(c):
    async with c.stream("SELECT N FROM I978_T WHERE N >= ? ORDER BY N", [250]) as rows:
        got = [r[0] async for r in rows]
    check(got == list(range(250, 257)), f"stream(sql, params): {got}")


async def stream_timeout(c):
    c.query_timeout = 0
    try:
        async with c.stream(HEAVY, timeout=0.5) as rows:
            async for _ in rows:
                pass
        check(False, "the stream timeout must fire")
    except SmartWireError as e:
        check(e.sqlstate == "57014", f"stream timeout 57014: {e}")
    check((await c.query("SELECT 2")).rows == [[2]], "the connection is usable after the stream")


async def executemany(c):
    n = await c.executemany("INSERT INTO I978_E VALUES (?, ?)", [(1, "O'Brien"), (2, "b"), (3, None)])
    check(n == 3, f"batch of 3: {n}")
    try:
        await c.executemany("INSERT INTO I978_E VALUES (?, ?)", [(4, "d"), ("x", "e"), (6, "f")])
        check(False, "set 2 must fail")
    except SmartWireError as e:
        check("set 2 failed" in str(e) and "none is committed" in str(e)
              and e.executemany_rowcount == 0, f"the batch is rolled back: {e}")
    r = await c.query("SELECT COUNT(*), SUM(CASE WHEN V = 'O''Brien' THEN 1 ELSE 0 END) FROM I978_E")
    check(r.rows == [[3, 1]], f"3 rows stay, the quote round-trips: {r.rows}")


async def pool(host):
    async with sa.create_pool(**kw(host), min_size=0, max_size=2) as p:
        async with p.acquire() as c:
            await c.begin()
            await c.execute("INSERT INTO I978_E VALUES (9, 'tx')")
        async with p.acquire() as c2:
            check(c2 is c and not c2.in_transaction, "the same connection, no open transaction")
            r = await c2.query("SELECT COUNT(*) FROM I978_E WHERE K = 9")
            check(r.rows == [[0]], f"release rolled the insert back: {r.rows}")


async def one(host, i):
    c = await sa.connect(**kw(host))
    try:
        version = (await c.query("SELECT VERSION()")).rows[0][0]
        print(f"  host {i}: {version}")
        major = int(version.split()[1].split(".")[0])
        if major >= 11:
            await json_types(c)
        await setup(c)
        await timeout_cancel(c)
        await failed_cancel(c)
        await stream_params(c)
        if major >= 11:
            await stream_timeout(c)      # NPS 7.2: one cancel per run only
        await executemany(c)
        await pool(host)
    finally:
        if not c._closed:
            await c.execute("DROP TABLE I978_T IF EXISTS")
            await c.execute("DROP TABLE I978_E IF EXISTS")
        await c.close()


async def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 1
    for i, host in enumerate(hosts):
        await one(host, i)
    print(f"all ok ({checks} checks)")
    return 0


sys.exit(asyncio.run(main()))
