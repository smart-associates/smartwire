#!/usr/bin/env python3
"""Live TLS for smartwire_async: security_level 2/3, both generations, all four
combinations CONCURRENTLY on one event loop."""
import asyncio
import os
import sys
sys.path.insert(0, ".")
import smartwire_async


async def one(host, lvl):
    c = await smartwire_async.connect(host=host, database="DEVELOPMENT",
                                 user="admin", password="password",
                                 security_level=lvl)
    res = await c.query("SELECT 1")
    await c.close()
    assert res.rows[0][0] == "1"
    return f"[{host}] security_level={lvl} -> SELECT 1 = 1"


async def main():
    # Hosts come from the environment so no lab address is committed.
    #   SMARTWIRE_TEST_HOSTS="hostA,hostB" python3 tls_e2e.py
    hosts_env = os.environ.get("SMARTWIRE_TEST_HOSTS", "")
    if not hosts_env:
        print("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances")
        return 2
    hosts = hosts_env.split(",")
    combos = [(h, l) for h in hosts for l in (2, 3)]
    results = await asyncio.gather(*(one(h, l) for h, l in combos),
                                   return_exceptions=True)
    rc = 0
    for (h, l), r in zip(combos, results):
        if isinstance(r, Exception):
            print(f"[{h}] security_level={l} -> [FAIL] {r}")
            rc = 1
        else:
            print(r)
    return rc


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
