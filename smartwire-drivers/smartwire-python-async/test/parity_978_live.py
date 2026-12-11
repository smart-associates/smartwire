"""Live: stream early break, executemany, pool and session settings (issue #978).

Needs SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB. SMARTWIRE_TEST_TIMEOUT_HOSTS
(comma list, a subset) names the hosts that also run the query_timeout
cancel on a long cross join; keep NPS 7.2 out of it. Makes the tables
i978_ten, i978_rows and i978_batch and drops them at the end. Small
queries only (NPS 7.2 is fragile). Exit 0 ok, 1 fail, 2 no host.

Checks on each host:
  - executemany: 10 rows in one batch transaction; a batch with a bad set
    commits nothing; inside a caller transaction it commits nothing until
    COMMIT;
  - stream: 5000 narrow rows; an early close after 10 rows and a dropped
    stream (break out of a plain async for) leave the connection usable
    with no cancel request; a full stream reads all 5000 rows;
  - pool: min_size, reuse, two connections at once, an open transaction
    rolled back on release, the health check;
  - session settings: every active 'set' row applied at connect and read
    back with SHOW; a failed SET fails connect(); query_timeout becomes
    conn.query_timeout;
  - query_timeout (timeout hosts only): a long statement is cancelled,
    raises 57014, and the connection stays usable.
"""
import asyncio
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402

VALUES = {      # the same values and SHOW texts as smartwire-python #102
    "time_zone": ("Europe/Warsaw", "europe/warsaw"),
    "client_application_name": ("SW978 x'y\\z", "sw978 x'y\\z"),
    "client_workstation_name": ("ws-978", "ws-978"),
    "client_user_id": ("uid-978", "uid-978"),
    "client_accounting_string": ("acct-978", "acct-978"),
    "priority": ("LOW", None),
    "inlist_threshold": ("7", "7"),
    "show_deleted_records": ("on", ("on", "true")),
    "serializable": ("on", ("on", "true")),
    "max_query_restarts": ("3", "3"),
    "enable_hashjoin": ("off", ("off", "false")),
    "enable_mergejoin": ("off", ("off", "false")),
    "enable_nestloop": ("off", ("off", "false")),
    "enable_seqscan": ("off", ("off", "false")),
    "enable_jit_stats": ("off", ("off", "false")),
    "enable_jit_join": ("off", ("off", "false")),
    "enable_factrel_planner": ("off", ("off", "false")),
    "factrel_size_threshold": ("2e8", ("2e+08", "200000000")),
}
TABLES = ("i978_ten", "i978_rows", "i978_batch")


def kw(host):
    return dict(host=host, database=os.environ["SMARTWIRE_TEST_DB"],
                user=os.environ["SMARTWIRE_TEST_USER"],
                password=os.environ["SMARTWIRE_TEST_PASSWORD"])


def report(ok, what):
    print(("ok   " if ok else "FAIL ") + what)
    return ok


async def count(c, table):
    return (await c.query(f"SELECT COUNT(*) FROM {table}")).rows[0][0]


async def t_executemany(c):
    ok = True
    n = await c.executemany("INSERT INTO i978_ten VALUES (?)", [(k,) for k in range(10)])
    ok &= report(n == 10 and await count(c, "i978_ten") == 10, f"executemany: 10 rows ({n})")
    await c.query("CREATE TABLE i978_batch (k INT, v VARCHAR(20)) DISTRIBUTE ON RANDOM")
    try:
        await c.executemany("INSERT INTO i978_batch VALUES (?, ?)",
                            [(1, "a"), (2, "O'Brien"), ("x", "bad"), (4, "d")])
        ok &= report(False, "executemany: a bad set must fail")
    except sa.SmartWireError as e:
        ok &= report(e.executemany_failed_set == 3 and e.executemany_rowcount == 0
                     and "none is committed" in str(e), f"executemany: set 3 fails: {e}")
    ok &= report(await count(c, "i978_batch") == 0 and not c.in_transaction,
                 "executemany: the failed batch committed nothing")
    await c.begin()
    await c.executemany("INSERT INTO i978_batch VALUES (?, ?)", [(1, "a"), (2, "O'Brien")])
    await c.rollback()
    ok &= report(await count(c, "i978_batch") == 0, "executemany in a caller transaction: rolled back")
    n = await c.executemany("INSERT INTO i978_batch VALUES (?, ?)", [(1, "a"), (2, "O'Brien")])
    got = (await c.query("SELECT v FROM i978_batch ORDER BY k")).rows
    ok &= report(n == 2 and got == [["a"], ["O'Brien"]], f"executemany: quoted values {got}")
    return ok


async def t_stream(c):
    ok = True
    await c.query("CREATE TABLE i978_rows AS SELECT a.k * 1000 + b.k * 100 + d.k * 10 + e.k AS n"
                  " FROM i978_ten a, i978_ten b, i978_ten d, i978_ten e"
                  " WHERE a.k < 5 DISTRIBUTE ON RANDOM")
    ok &= report(await count(c, "i978_rows") == 5000, "stream: 5000 narrow rows")
    sent = c.cancels_sent
    async with c.stream("SELECT n FROM i978_rows", fetch_size=100) as rows:
        got = []
        async for r in rows:
            got.append(r)
            if len(got) == 10:
                break
    ok &= report(len(got) == 10 and not c._closed and c.cancels_sent == sent,
                 "stream: early close after 10 rows, no cancel, connection open")
    ok &= report(await count(c, "i978_rows") == 5000, "stream: the connection is reused at once")
    async for r in c.stream("SELECT n FROM i978_rows", fetch_size=100):
        break
    await asyncio.sleep(0)
    ok &= report(await count(c, "i978_rows") == 5000, "stream: a dropped stream drains; reuse works")
    total = 0
    async with c.stream("SELECT n FROM i978_rows", fetch_size=500) as rows:
        async for r in rows:
            total += 1
    ok &= report(total == 5000 and rows.result.command_tag.startswith("SELECT"),
                 f"stream: a full read gives {total} rows")
    return ok


async def t_pool(host):
    ok = True
    async with sa.create_pool(**kw(host), min_size=1, max_size=2, health_check_after=0,
                              session={"client_application_name": "i978_pool"}) as pool:
        ok &= report(pool.size == 1 and pool.idle == 1, "pool: min_size 1 opened")
        async with pool.acquire() as c:
            first = c
            await c.begin()
            await c.execute("INSERT INTO i978_batch VALUES (99, 'pool')")
            ok &= report(c.in_transaction, "pool: a transaction is open at release")
        async with pool.acquire() as c:
            ok &= report(c is first and not c.in_transaction, "pool: the same connection, clean")
            got = await c.query("SELECT COUNT(*) FROM i978_batch WHERE k = 99")
            ok &= report(got.rows == [[0]], f"pool: the open transaction was rolled back {got.rows}")
            show = await c.query("SHOW CLIENT_APPLICATION_NAME")
            ok &= report("i978_pool" in " ".join(show.notices).lower(),
                         f"pool: session settings on pool connections {show.notices}")

        a = await pool.acquire()
        b = await pool.acquire()
        res = await asyncio.gather(a.query("SELECT 1"), b.query("SELECT 2"))
        ok &= report([r.rows[0][0] for r in res] == [1, 2] and a is not b and pool.size == 2,
                     "pool: two connections at once")
        await pool.release(a)
        await pool.release(b)
    ok &= report(pool.closed and pool.size == 0, "pool: closed")
    return ok


async def t_session(host):
    ok = True
    catalog = sa._session.load_catalog()
    active = sorted({r["name"] for r in catalog.values() if r["is_active"] and r["apply"] == "set"})
    ok &= report(sorted(VALUES) == active, "session: the test covers every active row")
    c = await sa.connect(**kw(host), session=dict({k: v[0] for k, v in VALUES.items()},
                                                   query_timeout=120))
    try:
        ok &= report(c.query_timeout == 120, f"session: query_timeout {c.query_timeout}")
        for name in active:
            row, want = catalog[name], VALUES[name][1]
            if row["show"] is None:
                continue
            notice = " ".join((await c.query("SHOW " + row["show"])).notices).lower()
            wants = want if isinstance(want, tuple) else (want,)
            ok &= report(any(w in notice for w in wants), f"session: {name}: {notice}")
    finally:
        await c.close()
    try:
        c = await sa.connect(**kw(host), session={"priority": "HIGH"})
        await c.close()
        print("note session: priority HIGH was accepted for this user")
    except sa.SmartWireError as e:
        ok &= report("session setting 'priority' failed" in str(e), f"session: failed SET: {e}")
    return ok


async def t_timeout(c):
    c.query_timeout = 1
    try:
        await c.query("SELECT COUNT(*) FROM i978_rows a, i978_rows b, i978_rows d")
        return report(False, "query_timeout: the long statement must be cancelled")
    except sa.SmartWireError as e:
        ok = report(e.sqlstate == "57014" and c.cancels_sent > 0, f"query_timeout: {e}")
    c.query_timeout = 0
    return ok & report(await count(c, "i978_ten") == 10, "query_timeout: the connection is usable")


async def run(host, timeout_host):
    ok = True
    c = await sa.connect(**kw(host))
    try:
        for t in TABLES:
            try:
                await c.query(f"DROP TABLE {t}")
            except sa.SmartWireError:
                pass                                # not there: a clean start
        await c.query("CREATE TABLE i978_ten (k INT) DISTRIBUTE ON RANDOM")
        try:
            ok &= await t_executemany(c)
            ok &= await t_stream(c)
            ok &= await t_pool(host)
            ok &= await t_session(host)
            if timeout_host:
                ok &= await t_timeout(c)
        finally:
            for t in TABLES:
                try:
                    await c.query(f"DROP TABLE {t}")
                except sa.SmartWireError as e:
                    print(f"note drop {t}: {e}")
    finally:
        await c.close()
    return ok


async def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    slow = set(h for h in os.environ.get("SMARTWIRE_TEST_TIMEOUT_HOSTS", "").split(",") if h)
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    ok = True
    for i, h in enumerate(hosts, 1):
        print(f"-- host {i}")
        ok &= await run(h, h in slow)
    return 0 if ok else 1


sys.exit(asyncio.run(main()))
