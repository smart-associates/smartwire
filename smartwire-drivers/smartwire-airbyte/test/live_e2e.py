#!/usr/bin/env python3
"""Live E2E for the Airbyte connector: spec/check/discover/read on the
SOURCE and a read->write round-trip through the DESTINATION, against the
live appliance (no Airbyte platform needed). Both generations."""
import io, json, os, sys, asyncio
sys.path.insert(0, ".")
sys.path.insert(0, "../smartwire-python-async")
import smartwire_async
from smartwire_airbyte import connector as C


def capture(fn, *a):
    buf = io.StringIO(); old = sys.stdout; sys.stdout = buf
    try: fn(*a)
    finally: sys.stdout = old
    return [json.loads(l) for l in buf.getvalue().splitlines() if l.strip()]


def run(host):
    creds = dict(host=host, database="DEVELOPMENT", user="admin", password="password")
    cfg = {**creds, "streams": [{"name": "AIRBYTE_DST",
            "sql": "SELECT id, region, amt, ok FROM airbyte_src ORDER BY id"}]}

    async def setup():
        c = await smartwire_async.connect(**creds)
        try:
            for t in ("airbyte_src", "airbyte_dst"):
                try: await c.execute(f"DROP TABLE {t}")
                except smartwire_async.SmartWireError: pass
            await c.execute("CREATE TABLE airbyte_src (id int, region nvarchar(10), "
                            "amt numeric(12,2), ok bool)")
            for r in ("(1,'EMEA',100.50,true)", "(2,'APAC',50.00,false)",
                      "(3,'EMEA',NULL,true)"):
                await c.execute(f"INSERT INTO airbyte_src VALUES {r}")
        finally: await c.close()
    asyncio.run(setup())

    # spec
    spec = capture(C.cmd_spec)
    assert spec[0]["type"] == "SPEC" and "connectionSpecification" in spec[0]["spec"]
    # check
    st = capture(C.cmd_check, cfg)
    assert st[0]["connectionStatus"]["status"] == "SUCCEEDED", st
    # discover
    cat = capture(C.cmd_discover, cfg)
    assert cat[0]["type"] == "CATALOG"
    stream = cat[0]["catalog"]["streams"][0]
    assert stream["name"] == "AIRBYTE_DST"
    assert set(stream["json_schema"]["properties"]) == {"ID","REGION","AMT","OK"}
    # read (configured catalog selects the stream)
    configured = {"streams": [{"stream": {"name": "AIRBYTE_DST",
                    "json_schema": stream["json_schema"]},
                    "destination_sync_mode": "overwrite"}]}
    msgs = capture(C.cmd_read, cfg, configured, 12345)
    recs = [m["record"]["data"] for m in msgs if m["type"] == "RECORD"]
    assert len(recs) == 3, recs
    assert recs[0]["ID"] == 1 and recs[0]["OK"] is True and recs[2]["AMT"] is None, recs

    # write: pipe the RECORD/STATE stream into the destination -> airbyte_dst
    stream_lines = "\n".join(json.dumps(m) for m in msgs if m["type"] in ("RECORD","STATE"))
    C.cmd_write(cfg, configured, io.StringIO(stream_lines))

    async def verify():
        c = await smartwire_async.connect(**creds)
        try:
            res = await c.query("SELECT id, region, amt, ok FROM airbyte_dst ORDER BY id")
            got = [[r[0], r[1], (None if r[2] is None else float(r[2])), r[3]] for r in res.rows]
            assert got == [["1","EMEA",100.50,"true"],
                           ["2","APAC",50.00,"false"],
                           ["3","EMEA",None,"true"]], got
            await c.execute("DROP TABLE airbyte_src")
            await c.execute("DROP TABLE airbyte_dst")
        finally: await c.close()
    asyncio.run(verify())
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
        print(f"[{host}] [OK] (spec/check/discover/read + read->write round-trip)")
    except Exception as e:
        print(f"[{host}] [FAIL] {e!r}")
        fail = True
sys.exit(1 if fail else 0)
