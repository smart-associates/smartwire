"""Live: no cancel request after the complete answer (issue #1051).

Each check runs in a transaction on table I1051_T (16384 rows) and I1051_M
(markers). The reader is made slower than the network (a CPU wait per row),
so that a timeout comes while the complete answer is still in the socket
buffers.

1. query_timeout fires while the driver reads a complete answer: no cancel
   goes out, the rows come back, COMMIT commits the marker row.
2. The caller's task is cancelled (asyncio.wait_for) in the same state:
   no cancel, COMMIT commits.
3. A stream timeout in the same state: no cancel, COMMIT commits.
SMARTWIRE_TEST_CANCEL=1 only (never on NPS 7.2, issue #1045):
4. A cancel that crosses the 'Z' (forced: the cancel goes out after the
   driver read the 'Z'): the call raises 57014, the transaction is failed,
   COMMIT raises 40000, the marker is not committed, the connection stays.
5. A cancel that reaches the idle transaction between statements: COMMIT
   reads the late 'E' and raises 40000 (before: 08007 and a closed
   connection), the marker is not committed, the connection stays.
6. A sweep of query_timeout values across the read of a large answer
   (65536 rows): each call either returns the rows and COMMIT commits, or
   raises 57014 and COMMIT raises 40000. Never rows and then a failed
   COMMIT (the defect).
7. query_timeout on a running statement: 57014, one cancel, the
   connection is usable.

Without SMARTWIRE_TEST_CANCEL=1 the test blocks every cancel request
before it leaves the client (NPS 7.2) and counts the attempts.

Environment: SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB, SMARTWIRE_TEST_CANCEL.
Objects: I1051_T, I1051_M, I1051_B (dropped at the end).
Run: python3 test/late_cancel_1051_live.py
"""
import asyncio
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402
from smartwire_async import Connection, SmartWireError  # noqa: E402

CANCEL = os.environ.get("SMARTWIRE_TEST_CANCEL") == "1"
FAILS = []


def check(cond, msg):
    print(f"    {'ok  ' if cond else 'FAIL'} {msg}")
    if not cond:
        FAILS.append(msg)


def kw(host):
    return dict(host=host, database=os.environ["SMARTWIRE_TEST_DB"],
                user=os.environ["SMARTWIRE_TEST_USER"],
                password=os.environ["SMARTWIRE_TEST_PASSWORD"])


class CancelSpy:
    """Count the cancel requests; block them when SMARTWIRE_TEST_CANCEL is
    not 1 (NPS 7.2: no cancel may reach the server)."""

    def __enter__(self):
        self.sent = []
        self.real = Connection._send_cancel
        spy = self

        async def send(conn):
            spy.sent.append(time.monotonic())
            if not CANCEL:
                raise OSError("the test blocks every cancel request (no cancel on this host)")
            await spy.real(conn)
        Connection._send_cancel = send
        return self

    def __exit__(self, *exc):
        Connection._send_cancel = self.real


class SlowRows:
    """The reader decodes slower than the network delivers."""

    def __init__(self, seconds):
        self.seconds = seconds

    def __enter__(self):
        self.real = vars(Connection)["_take_row"]
        real, seconds = Connection._take_row, self.seconds

        async def slow(res, row, results, stream, type_error):
            time.sleep(seconds)
            await real(res, row, results, stream, type_error)
        Connection._take_row = staticmethod(slow)

    def __exit__(self, *exc):
        Connection._take_row = self.real


async def committed(host, k):
    c = await sa.connect(**kw(host))
    try:
        return (await c.query(f"SELECT COUNT(*) FROM I1051_M WHERE K = {k}")).rows[0][0]
    finally:
        await c.close()


async def setup(c):
    for t in ("I1051_T", "I1051_M", "I1051_B"):
        await c.execute(f"DROP TABLE {t} IF EXISTS")
    await c.execute("CREATE TABLE I1051_T (N INT, S VARCHAR(40)) DISTRIBUTE ON RANDOM")
    await c.execute("CREATE TABLE I1051_M (K INT) DISTRIBUTE ON RANDOM")
    await c.execute("INSERT INTO I1051_T VALUES (1, 'abcdefghijabcdefghijabcdefghijabcdefghij')")
    for _ in range(14):
        await c.execute("INSERT INTO I1051_T SELECT N + (SELECT COUNT(*) FROM I1051_T), S FROM I1051_T")


async def commit_works(host, c, spy, k, what):
    check(spy.sent == [], f"{what}: no cancel request: {len(spy.sent)}")
    try:
        await c.commit()
        check(await committed(host, k) == 1, f"{what}: COMMIT committed the marker")
    except SmartWireError as e:
        check(False, f"{what}: COMMIT works: {e!r}")


async def run(host, label):
    print(f"{label}:")
    c = await sa.connect(**kw(host))
    await setup(c)
    big = "SELECT N, S FROM I1051_T"
    t = time.monotonic()
    with SlowRows(0.00005):
        n = len((await c.query(big)).rows)
    full = time.monotonic() - t
    print(f"    {n} rows, a full slow read takes {full:.2f} s")
    with CancelSpy() as spy, SlowRows(0.00005):
        # 1. query_timeout during the read of a complete answer.
        await c.begin()
        await c.execute("INSERT INTO I1051_M VALUES (1)")
        await asyncio.sleep(0.3)        # let the server finish the INSERT round trip
        c.query_timeout = full / 2
        r = await c.query(big)
        c.query_timeout = 0
        check(len(r.rows) == n, f"1 query_timeout {full / 2:.2f} s: all rows: {len(r.rows)}")
        await commit_works(host, c, spy, 1, "1")
        # 2. the caller's task is cancelled.
        await c.begin()
        await c.execute("INSERT INTO I1051_M VALUES (2)")
        try:
            await asyncio.wait_for(c.query(big), full / 2)
            check(False, "2 the caller's timeout fires")
        except asyncio.TimeoutError:
            pass
        await c._wait_recovery()
        await commit_works(host, c, spy, 2, "2")
        # 3. a stream timeout.
        await c.begin()
        await c.execute("INSERT INTO I1051_M VALUES (3)")
        got = 0
        async with c.stream(big, fetch_size=10 ** 6, timeout=full / 2) as st:
            async for _ in st:
                got += 1
        check(got == n, f"3 the stream read all rows: {got}")
        await commit_works(host, c, spy, 3, "3")

    if not CANCEL:
        await cleanup(c)
        return

    # 4. A cancel that crosses the 'Z' (forced). The statement must run
    # longer than the timeout and then end by itself: take the first size
    # that runs 0.6 s or more on its second run (the first run also
    # compiles the plan), and 40 % of that time as the timeout.
    for bound in (2000, 4000, 6000, 9000, 14000):
        crossing_sql = ("SELECT COUNT(DISTINCT a.N + b.N) FROM I1051_T a, I1051_T b"
                        f" WHERE a.N < {bound} AND b.N < {bound}")
        await c.query(crossing_sql)
        t = time.monotonic()
        await c.query(crossing_sql)
        crossing_time = time.monotonic() - t
        if crossing_time >= 0.6:
            break
    check(crossing_time >= 0.6, f"4 a statement that runs long enough: {crossing_time:.2f} s")
    await c.begin()
    await c.execute("INSERT INTO I1051_M VALUES (4)")
    real = Connection._send_cancel

    async def after_z(conn):
        while not conn._answer_read():       # the race: the cancel goes out after the 'Z'
            await asyncio.sleep(0.001)
        await asyncio.sleep(0.05)
        await real(conn)
    Connection._send_cancel = after_z
    try:
        c.query_timeout = crossing_time * 0.4
        await c.query(crossing_sql)
        check(False, "4 the call raises")
    except SmartWireError as e:
        check(e.sqlstate == "57014" and "aborted the open transaction" in str(e),
              f"4 57014, the transaction is aborted: {str(e)[:160]}")
    finally:
        Connection._send_cancel = real
        c.query_timeout = 0
    check(c.transaction_failed and not c._closed, "4 the transaction is failed, the connection open")
    try:
        await c.commit()
        check(False, "4 COMMIT raises")
    except SmartWireError as e:
        check(e.sqlstate == "40000", f"4 COMMIT raises 40000: {e.sqlstate}")
    check(await committed(host, 4) == 0, "4 the marker is not committed")
    check((await c.query("SELECT 1")).rows == [[1]], "4 the connection is usable")

    # 5. A cancel that reaches the idle transaction between statements.
    await c.begin()
    await c.execute("INSERT INTO I1051_M VALUES (5)")
    await c._send_cancel()
    await asyncio.sleep(0.3)
    try:
        await c.commit()
        check(False, "5 COMMIT raises")
    except SmartWireError as e:
        check(e.sqlstate == "40000", f"5 COMMIT raises 40000 (before: 08007, closed): {e.sqlstate}")
    check(not c._closed, "5 the connection stays open")
    check(await committed(host, 5) == 0, "5 the marker is not committed")
    check((await c.query("SELECT 1")).rows == [[1]], "5 the connection is usable")

    # 6. A sweep across the read of a large answer (no slow reader).
    await c.execute("CREATE TABLE I1051_B AS SELECT * FROM I1051_T")
    for _ in range(2):
        await c.execute("INSERT INTO I1051_B SELECT N + (SELECT COUNT(*) FROM I1051_B), S FROM I1051_B")
    sweep = "SELECT N, S FROM I1051_B"
    t = time.monotonic()
    nb = len((await c.query(sweep)).rows)
    fullb = time.monotonic() - t
    bad = []
    outcomes = {"rows": 0, "57014": 0}
    for i, frac in enumerate((0.5, 0.6, 0.7, 0.8, 0.85, 0.9, 0.95, 0.6, 0.75, 0.9)):
        k = 100 + i
        await c.begin()
        await c.execute(f"INSERT INTO I1051_M VALUES ({k})")
        c.query_timeout = fullb * frac
        try:
            r = await c.query(sweep)
            got = "rows" if len(r.rows) == nb else f"{len(r.rows)} rows"
        except SmartWireError as e:
            got = e.sqlstate or repr(e)
        c.query_timeout = 0
        try:
            await c.commit()
            com = "ok"
        except SmartWireError as e:
            com = e.sqlstate
        outcomes[got] = outcomes.get(got, 0) + 1
        good = (got == "rows" and com == "ok" and await committed(host, k) == 1) or \
               (got == "57014" and com == "40000" and await committed(host, k) == 0)
        if not good or c._closed:
            bad.append((frac, got, com, c._closed))
            if c._closed:
                c = await sa.connect(**kw(host))
    check(bad == [], f"6 sweep ({nb} rows, {fullb:.2f} s): {outcomes}; bad: {bad}")

    # 7. A real timeout of a running statement.
    with CancelSpy() as spy:
        c.query_timeout = 0.5
        try:
            await c.query("SELECT COUNT(DISTINCT a.N + b.N) FROM I1051_T a, I1051_T b"
                          " WHERE a.N < 16000 AND b.N < 16000")
            check(False, "7 the statement times out")
        except SmartWireError as e:
            check(e.sqlstate == "57014" and len(spy.sent) == 1,
                  f"7 57014 after one cancel: {e.sqlstate}, {len(spy.sent)} cancel(s)")
        c.query_timeout = 0
    check((await c.query("SELECT 1")).rows == [[1]], "7 the connection is usable")
    await cleanup(c)


async def cleanup(c):
    if c._closed:
        return
    if c.in_transaction:
        await c.rollback()
    for t in ("I1051_T", "I1051_M", "I1051_B"):
        await c.execute(f"DROP TABLE {t} IF EXISTS")
    await c.close()


async def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for i, h in enumerate(hosts):
        try:
            await run(h, f"host{i + 1}")
        except Exception as e:
            check(False, f"host{i + 1} run: {e!r}")
    print("late_cancel_1051_live:", "FAIL" if FAILS else "all passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
