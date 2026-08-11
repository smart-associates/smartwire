#!/usr/bin/env python3
"""Live E2E for smartwire_arrow: typed Arrow materialisation + DuckDB
in-process SQL over Netezza data. Both appliance generations."""
import os, sys
sys.path.insert(0, ".")
sys.path.insert(0, "../smartwire-python-async")
import asyncio
import pyarrow as pa
import smartwire_arrow as na


def run(host):
    creds = dict(host=host, database="DEVELOPMENT", user="admin", password="password")
    # set up a typed source table
    async def setup():
        c = await na.connect(**creds)
        try:
            try: await c.execute("DROP TABLE arrow_e2e_t")
            except Exception: pass
            await c.execute("CREATE TABLE arrow_e2e_t (id int, region nvarchar(10), "
                            "amt numeric(12,2), ok bool, d date)")
            for row in ("(1,'EMEA',100.50,true,'2026-01-01')",
                        "(2,'EMEA',200.25,true,'2026-02-01')",
                        "(3,'APAC',50.00,false,'2026-03-01')",
                        "(4,'APAC',NULL,true,'2026-04-01')"):
                await c.execute(f"INSERT INTO arrow_e2e_t VALUES {row}")
        finally:
            await c.close()
    asyncio.run(setup())

    # 1. typed Arrow table
    tbl = na.to_arrow(sql="SELECT id, region, amt, ok, d FROM arrow_e2e_t ORDER BY id",
                      **creds)
    assert tbl.num_rows == 4, tbl.num_rows
    assert tbl.schema.field("ID").type == pa.int32(), tbl.schema
    assert tbl.schema.field("AMT").type == pa.decimal128(38, 10), tbl.schema
    assert tbl.schema.field("OK").type == pa.bool_()
    assert tbl.schema.field("D").type == pa.date32()
    assert tbl.column("REGION").to_pylist() == ["EMEA", "EMEA", "APAC", "APAC"]
    assert tbl.column("AMT").to_pylist()[3] is None, "NULL numeric"
    import datetime
    assert tbl.column("D").to_pylist()[0] == datetime.date(2026, 1, 1)

    # 2. DuckDB in-process aggregation over the Netezza data
    rel = na.query_duckdb(
        "SELECT region, sum(amt) AS total, count(*) AS n FROM nz GROUP BY region ORDER BY region",
        source="SELECT region, amt FROM arrow_e2e_t", **creds)
    got = {r[0]: (float(r[1]) if r[1] is not None else None, r[2]) for r in rel.fetchall()}
    assert got["EMEA"] == (300.75, 2), got
    assert got["APAC"] == (50.00, 2), got   # NULL amt excluded from sum

    # cleanup
    async def teardown():
        c = await na.connect(**creds)
        try: await c.execute("DROP TABLE arrow_e2e_t")
        finally: await c.close()
    asyncio.run(teardown())
    return True


fail = False
# Hosts come from the environment so no lab address is committed.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" python3 live_e2e.py
_hosts_env = os.environ.get("SMARTWIRE_TEST_HOSTS", "")
if not _hosts_env:
    print("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances")
    sys.exit(2)
for host in _hosts_env.split(","):
    try:
        run(host)
        print(f"[{host}] [OK] (Arrow typed + DuckDB aggregation)")
    except Exception as e:
        print(f"[{host}] [FAIL] {e!r}")
        fail = True
sys.exit(1 if fail else 0)
