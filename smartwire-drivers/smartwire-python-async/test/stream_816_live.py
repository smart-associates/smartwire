"""Live: stream() on NPS (#816) and the SQLSTATE of a server error (#817).

Every host: an early close after 10 rows (autocommit and in a transaction),
then a new query on the same connection; 42P01 for a missing table.
The host in SMARTWIRE_TEST_BIG_HOST (one of the hosts; use NPS 11.2 only):
1,000,000 rows through stream() and query() in two child processes, with
the peak memory (VmHWM) of each; a task cancel during a stream; a slow
consumer with a short timeout; a real server stall that times out (57014).

Needs SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD; SMARTWIRE_TEST_DB (default SWTEST). Makes only
the tables T816A_D and T816A_N and drops them.
Run: python3 test/stream_816_live.py   Exit: 0 ok, 1 fail, 2 no host.
"""
import asyncio
import os
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
import smartwire_async  # noqa: E402
from smartwire_async import SmartWireError  # noqa: E402

DB = os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")
MILLION = "select a.x*1000+b.x from t816a_n a cross join t816a_n b"
ok = True


def report(good, host, what):
    global ok
    ok = ok and good
    print(f"{'ok  ' if good else 'FAIL'} {host.split('.')[0]}: {what}")


async def connect(host):
    return await smartwire_async.connect(host=host, database=DB,
                                         user=os.environ["SMARTWIRE_TEST_USER"],
                                         password=os.environ["SMARTWIRE_TEST_PASSWORD"])


async def setup(c):
    await c.execute("drop table t816a_n if exists")
    await c.execute("drop table t816a_d if exists")
    await c.execute("create table t816a_d (x int8)")
    await c.execute("insert into t816a_d values (0); insert into t816a_d values (1);"
                    " insert into t816a_d values (2); insert into t816a_d values (3);"
                    " insert into t816a_d values (4); insert into t816a_d values (5);"
                    " insert into t816a_d values (6); insert into t816a_d values (7);"
                    " insert into t816a_d values (8); insert into t816a_d values (9)")
    await c.execute("create table t816a_n as select a.x*100+b.x*10+c.x as x"
                    " from t816a_d a, t816a_d b, t816a_d c")


async def early_close(c, host, in_tx):
    if in_tx:
        await c.begin()
    sent = c.cancels_sent
    s = c.stream("select x from t816a_n order by x")
    got = [ (await s.__anext__())[0] for _ in range(10)]
    t = time.monotonic()
    await s.aclose()
    dt = time.monotonic() - t
    r = await c.query("select count(*) from t816a_n")
    mode = "in a transaction" if in_tx else "autocommit"
    # Owner rule (#816): an early close never sends a cancel.
    report(got == list(range(10)) and r.rows == [[1000]] and not c._closed
           and c.cancels_sent == sent, host,
           f"early close after 10 rows ({mode}, {dt:.2f} s, cancels {c.cancels_sent}),"
           f" next query {r.rows}")
    if in_tx:
        report(c.in_transaction and not c.transaction_failed, host, "the transaction stays open and good")
        await c.rollback()


async def child_mem(host, mode):
    code = f"""
import asyncio, os, sys
sys.path.insert(0, {os.path.join(HERE, '..')!r})
import smartwire_async
async def m():
    c = await smartwire_async.connect(host={host!r}, database={DB!r},
        user=os.environ['SMARTWIRE_TEST_USER'], password=os.environ['SMARTWIRE_TEST_PASSWORD'])
    n = 0
    if {mode!r} == 'stream':
        async with c.stream({MILLION!r}) as s:
            async for _ in s:
                n += 1
    else:
        n = len((await c.query({MILLION!r})).rows)
    await c.close()
    hwm = [l for l in open('/proc/self/status') if l.startswith('VmHWM')][0].split()[1]
    print(n, int(hwm) // 1024)
asyncio.run(m())
"""
    out = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, timeout=600)
    if out.returncode:
        return None, out.stderr.strip()[-300:]
    n, mb = out.stdout.split()
    return int(n), int(mb)


async def big(c, host):
    n1, mb1 = await child_mem(host, "query")
    n2, mb2 = await child_mem(host, "stream")
    report(n1 == n2 == 1000000 and mb2 < mb1 / 2, host,
           f"1M rows: query() peak {mb1} MB, stream() peak {mb2} MB")

    # A task cancel during a stream: cancel, drain, the connection stays.
    async def consume():
        async with c.stream(MILLION) as s:
            async for _ in s:
                await asyncio.sleep(0)
    task = asyncio.ensure_future(consume())
    await asyncio.sleep(0.5)
    before = c.cancels_sent
    task.cancel()
    try:
        await task
    except asyncio.CancelledError:
        pass
    r = await c.query("select count(*) from t816a_n")
    report(r.rows == [[1000]] and not c._closed and c.cancels_sent == before + 1, host,
           "task cancel during a stream: one cancel, the next query works")

    # Slow consumer: 1000 rows, 3 ms each (3 s), a 1 s timeout.
    n = 0
    t = time.monotonic()
    async with c.stream("select x from t816a_n", fetch_size=50, timeout=1) as s:
        async for _ in s:
            n += 1
            await asyncio.sleep(0.003)
    report(n == 1000, host, f"slow consumer, 1 s timeout, {time.monotonic() - t:.1f} s: {n} rows")

    # A real server stall: a count over a 10^9-row join sends no row for long.
    t = time.monotonic()
    try:
        async with c.stream("select count(*) from t816a_n a, t816a_n b, t816a_n c",
                            timeout=0.5) as s:
            async for _ in s:
                pass
        report(False, host, "a server stall must time out (the count was too fast)")
    except SmartWireError as e:
        report(e.sqlstate == "57014", host, f"stall: 57014 after {time.monotonic() - t:.1f} s ({e})")
    r = await c.query("select count(*) from t816a_n")
    report(r.rows == [[1000]], host, "the connection works after the timeout")


async def one(host, big_host):
    c = await connect(host)
    try:
        await setup(c)
        await early_close(c, host, False)
        await early_close(c, host, True)
        try:
            await c.query("select * from no_such_tab_xyz_816")
            report(False, host, "a missing table must raise")
        except SmartWireError as e:
            report(e.sqlstate == "42P01" and e.sqlstate_source == "rule", host,
                   f"#817 missing table: {e.sqlstate} rule {e.rule}: {e}")
        if host == big_host:
            await big(c, host)
    finally:
        if not c._closed:
            await c.execute("drop table t816a_n if exists")
            await c.execute("drop table t816a_d if exists")
        await c.close()


async def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        return 2
    for h in hosts:
        await one(h, os.environ.get("SMARTWIRE_TEST_BIG_HOST", ""))
    return 0 if ok else 1

sys.exit(asyncio.run(main()))
