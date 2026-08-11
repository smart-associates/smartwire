#!/usr/bin/env python3
"""Live proof of external-table path containment (GH #5), both generations.

Negative-paired: an allowed unload must still work, and a path outside the
allowlist must be REFUSED with nothing written. The traversal and
sibling-sharing-the-prefix cases are tested explicitly, because a naive
string-prefix check passes both.

  SMARTWIRE_TEST_HOSTS="a,b" python3 test/exttab_contain_e2e.py
"""
import asyncio
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))
import smartwire_async as sw

failures = 0


async def main():
    global failures
    hosts = os.environ.get("SMARTWIRE_TEST_HOSTS", "")
    if not hosts:
        print("set SMARTWIRE_TEST_HOSTS")
        return 2
    for host in hosts.split(","):
        tag = host.replace(".", "_")
        allowed = f"/tmp/sw_allowed_{os.getpid()}_{tag}"
        sibling = allowed + "evil"          # shares the prefix, is NOT inside
        os.makedirs(allowed, exist_ok=True)
        os.makedirs(sibling, exist_ok=True)
        inside = os.path.join(allowed, "unload.dat")
        cases = [
            ("outside local_data_dir", f"/tmp/sw_escape_{os.getpid()}.dat"),
            ("sibling sharing the prefix", os.path.join(sibling, "unload.dat")),
            ("..-traversal", os.path.join(allowed, "..", f"sw_trav_{os.getpid()}.dat")),
        ]

        c = await sw.connect(host=host, database="DEVELOPMENT", user="admin",
                             password="password", local_data_dir=allowed)
        try:
            await c.query("DROP TABLE pa_contain_t")
        except Exception:
            pass
        await c.query("CREATE TABLE pa_contain_t (i int, v varchar(10))")
        await c.query("INSERT INTO pa_contain_t VALUES (1, 'a')")

        def unload(p):
            return (f"CREATE EXTERNAL TABLE '{p}' USING (REMOTESOURCE 'odbc' "
                    "DELIMITER '|' ENCODING 'internal') AS SELECT i, v FROM pa_contain_t")

        # inside: must still work
        try:
            await c.query(unload(inside))
            if os.path.exists(inside) and os.path.getsize(inside) > 0:
                print(f"[{host}] [OK] unload inside local_data_dir -> written normally")
            else:
                print(f"[{host}] [FAIL] unload inside -> no data written"); failures += 1
        except Exception as e:
            print(f"[{host}] [FAIL] unload inside -> {e}"); failures += 1

        # each of these must be refused with nothing written
        for label, path in cases:
            if os.path.exists(path):
                os.unlink(path)
            try:
                await c.query(unload(path))
                print(f"[{host}] [FAIL] {label} -> the unload was ALLOWED"); failures += 1
            except sw.SmartWireError as e:
                if "outside the configured local_data_dir" in str(e):
                    if os.path.exists(path):
                        print(f"[{host}] [FAIL] {label} -> refused but file created"); failures += 1
                    else:
                        print(f"[{host}] [OK] {label} -> refused, nothing written")
                else:
                    print(f"[{host}] [FAIL] {label} -> wrong error: {e}"); failures += 1

        # the connection must still be in sync: a refusal is carried to 'Z', not
        # abandoned mid-message, so the NEXT statement must behave normally.
        try:
            res = await c.query("SELECT 1")
            if res.rows and str(res.rows[0][0]) == "1":
                print(f"[{host}] [OK] connection still in sync after refusals")
            else:
                print(f"[{host}] [FAIL] connection desynced: {res.rows!r}"); failures += 1
        except Exception as e:
            print(f"[{host}] [FAIL] connection unusable after refusals -> {e}"); failures += 1

        try:
            await c.query("DROP TABLE pa_contain_t")
        except Exception:
            pass
        await c.close()
        for p in (inside,):
            if os.path.exists(p):
                os.unlink(p)
        for d in (allowed, sibling):
            try:
                os.rmdir(d)
            except OSError:
                pass

    print("\nall checks passed" if failures == 0 else f"\n{failures} CHECK(S) FAILED")
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
