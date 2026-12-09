#!/usr/bin/env python3
"""Live E2E for smartwire_async: BOTH appliance generations exercised
CONCURRENTLY via asyncio.gather (the point of an async driver), covering
connect+auth, typed real-table decode (dbos), NULL, injection-safe params,
external tables."""
import asyncio
import datetime as dt
import os
import sys
from decimal import Decimal
sys.path.insert(0, ".")
import smartwire_async


async def run(host: str) -> str:
    # The user and the password come from the environment, as in the other
    # live tests: no credential is committed.
    c = await smartwire_async.connect(
        host=host, database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"], password=os.environ["SMARTWIRE_TEST_PASSWORD"])
    try:
        await c.execute("DROP TABLE aio_e2e_t")
    except smartwire_async.SmartWireError:
        pass
    await c.execute(
        "CREATE TABLE aio_e2e_t (i1 byteint, i8 bigint, f8 double precision, "
        "num numeric(12,3), big numeric(30,5), b bool, d date, t time, "
        "ts timestamp, ch char(6), vc varchar(20), nvc nvarchar(20), nul int)")
    n = await c.execute(
        "INSERT INTO aio_e2e_t VALUES (7, 9000000000, 2.25, 1234.567, "
        "1234567890123456789.98765, true, '2026-07-22', '13:45:06', "
        "'2026-07-22 13:45:06.5', 'ab', 'café €', '数据 €', NULL)")
    assert n == 1, f"insert count {n}"

    res = await c.query("SELECT * FROM aio_e2e_t")
    row = res.rows[0]
    # #764: since #342 (default text_values=False) the driver returns typed
    # values, so the test compares with typed values, and checks the type
    # too (True == 1 must not pass for an int column).
    want = [7, 9000000000, 2.25, Decimal("1234.567"),
            Decimal("1234567890123456789.98765"), True, dt.date(2026, 7, 22),
            dt.time(13, 45, 6), dt.datetime(2026, 7, 22, 13, 45, 6, 500000),
            "ab    ", "café €", "数据 €"]
    for i, w in enumerate(want):
        assert type(row[i]) is type(w) and row[i] == w, \
            f"col{i+1}: want {w!r} got {row[i]!r}"
    assert row[12] is None, "col13 expected NULL"

    p = await c.query_params("SELECT ?::varchar(40) AS a, ?::int AS b",
                             ["o'brien; DROP TABLE x--", 2026])
    assert p.rows[0][0] == "o'brien; DROP TABLE x--", p.rows[0][0]
    assert p.rows[0][1] == 2026, repr(p.rows[0][1])

    f = f"/tmp/aio_exttab_{host.replace('.', '_')}.dat"
    if os.path.exists(f):
        os.unlink(f)
    await c.execute(
        f"CREATE EXTERNAL TABLE '{f}' USING (REMOTESOURCE 'odbc' DELIMITER '|' "
        f"ENCODING 'internal') AS SELECT i8, nvc FROM aio_e2e_t")
    try:
        await c.execute("DROP TABLE aio_e2e_dst")
    except smartwire_async.SmartWireError:
        pass
    await c.execute("CREATE TABLE aio_e2e_dst (i8 bigint, nvc nvarchar(20))")
    await c.execute(
        f"INSERT INTO aio_e2e_dst SELECT * FROM EXTERNAL '{f}' "
        f"(i8 bigint, nvc nvarchar(20)) USING (REMOTESOURCE 'odbc' "
        f"DELIMITER '|' ENCODING 'internal')")
    back = await c.query("SELECT i8, nvc FROM aio_e2e_dst")
    assert list(back.rows[0]) == [9000000000, "数据 €"], back.rows[0]
    os.unlink(f)

    await c.execute("DROP TABLE aio_e2e_t")
    await c.execute("DROP TABLE aio_e2e_dst")
    await c.close()
    return host


async def main() -> int:
    # Hosts come from the environment so no lab address is committed.
    #   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
    #   SMARTWIRE_TEST_PASSWORD=... python3 test/live_e2e.py
    hosts_env = os.environ.get("SMARTWIRE_TEST_HOSTS", "")
    if not hosts_env:
        print("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances")
        return 2
    hosts = hosts_env.split(",")
    # both appliances concurrently — one event loop, zero threads
    results = await asyncio.gather(*(run(h) for h in hosts),
                                   return_exceptions=True)
    rc = 0
    for host, r in zip(hosts, results):
        if isinstance(r, Exception):
            print(f"[{host}] [FAIL] {r}")
            rc = 1
        else:
            print(f"[{host}] [OK] (ran concurrently)")
    return rc


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
