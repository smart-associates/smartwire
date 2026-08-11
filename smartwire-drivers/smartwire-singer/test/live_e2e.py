#!/usr/bin/env python3
"""Live E2E: tap-smartwire extracts a live table into Singer messages, then
target-smartwire loads those messages back into a new table — a full ELT
round-trip on the appliance. Both generations."""
import io, json, os, sys, asyncio
sys.path.insert(0, ".")
sys.path.insert(0, "../smartwire-python-async")
import smartwire_async
from smartwire_singer import tap, target


def run(host):
    creds = dict(host=host, database="DEVELOPMENT", user="admin", password="password")

    async def setup():
        c = await smartwire_async.connect(**creds)
        try:
            for t in ("singer_src", "singer_dst"):
                try: await c.execute(f"DROP TABLE {t}")
                except smartwire_async.SmartWireError: pass
            await c.execute("CREATE TABLE singer_src (id int, region nvarchar(10), "
                            "amt numeric(12,2), ok bool)")
            for row in ("(1,'EMEA',100.50,true)", "(2,'APAC',50.00,false)",
                        "(3,'EMEA',NULL,true)"):
                await c.execute(f"INSERT INTO singer_src VALUES {row}")
        finally:
            await c.close()
    asyncio.run(setup())

    # 1. tap: extract to Singer messages (capture stdout)
    tap_cfg = {**creds, "streams": [{"stream": "SINGER_DST",
                                     "sql": "SELECT id, region, amt, ok FROM singer_src ORDER BY id"}]}
    cfgpath = f"/tmp/singer_tap_{host.replace('.','_')}.json"
    with open(cfgpath, "w") as f: json.dump(tap_cfg, f)
    buf = io.StringIO()
    old = sys.stdout; sys.stdout = buf
    try:
        tap.main(["--config", cfgpath])
    finally:
        sys.stdout = old
    messages = [json.loads(l) for l in buf.getvalue().splitlines() if l.strip()]
    kinds = [m["type"] for m in messages]
    assert kinds[0] == "SCHEMA", kinds
    assert kinds.count("RECORD") == 3, kinds
    assert "STATE" in kinds
    # spot-check a record incl NULL numeric
    recs = [m["record"] for m in messages if m["type"] == "RECORD"]
    assert recs[0]["ID"] == 1 and recs[0]["REGION"] == "EMEA" and recs[0]["OK"] is True, recs[0]
    assert recs[2]["AMT"] is None, recs[2]

    # 2. target: load those messages into singer_dst
    tgt_cfg = dict(creds)
    tgtpath = f"/tmp/singer_tgt_{host.replace('.','_')}.json"
    with open(tgtpath, "w") as f: json.dump(tgt_cfg, f)
    asyncio.run(target._run(tgt_cfg, io.StringIO(buf.getvalue())))

    # 3. verify the round-trip landed correctly
    async def verify():
        c = await smartwire_async.connect(**creds)
        try:
            res = await c.query("SELECT id, region, amt, ok FROM singer_dst ORDER BY id")
            # amt compared numerically: Singer 'number' is scale-less, so the
            # target's default numeric(38,10) widens 100.50 -> 100.5000000000
            got = [[r[0], r[1], (None if r[2] is None else float(r[2])), r[3]] for r in res.rows]
            assert got == [["1","EMEA",100.50,"true"],
                           ["2","APAC",50.00,"false"],
                           ["3","EMEA",None,"true"]], got
            await c.execute("DROP TABLE singer_src")
            await c.execute("DROP TABLE singer_dst")
        finally:
            await c.close()
    asyncio.run(verify())
    os.unlink(cfgpath); os.unlink(tgtpath)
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
        print(f"[{host}] [OK] (tap -> Singer messages -> target round-trip)")
    except Exception as e:
        print(f"[{host}] [FAIL] {e!r}")
        fail = True
sys.exit(1 if fail else 0)
