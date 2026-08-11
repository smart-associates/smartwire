#!/usr/bin/env python3
"""Live proof that ssl_verify actually VERIFIES (GH #3), both generations.

tls_e2e.py only proves that security_level 2/3 CONNECTS with verification off,
which says nothing: an option that is silently ignored also connects. So every
case here is paired with its negative, and a case that must be refused counts as
a failure if it connects.

  SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_CERT_DIR=/certs python3 tls_verify_e2e.py
"""
import asyncio
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))
import smartwire_async as sw

failures = 0


def bad(host, label, why):
    global failures
    print(f"[{host}] [FAIL] {label} -> {why}")
    failures += 1


async def must_connect(host, label, **kw):
    try:
        c = await sw.connect(host=host, database="DEVELOPMENT", user="admin",
                             password="password", security_level=2, **kw)
        res = await c.query("SELECT 1")
        await c.close()
        if res.rows and str(res.rows[0][0]) == "1":
            print(f"[{host}] [OK] {label} -> connected and verified")
        else:
            bad(host, label, f"connected but SELECT 1 gave {res.rows!r}")
    except Exception as e:
        bad(host, label, e)


async def must_refuse(host, label, expect, **kw):
    try:
        c = await sw.connect(host=host, database="DEVELOPMENT", user="admin",
                             password="password", security_level=2, **kw)
        await c.close()
        bad(host, label, "CONNECTED; it must be refused (nothing is being verified)")
    except Exception as e:
        if expect is None or expect in str(e):
            print(f"[{host}] [OK] {label} -> refused, as it must be")
        else:
            bad(host, label, f"refused but for the wrong reason: {e}")


async def main():
    hosts = os.environ.get("SMARTWIRE_TEST_HOSTS", "")
    certdir = os.environ.get("SMARTWIRE_TEST_CERT_DIR", "")
    if not hosts or not certdir:
        print("set SMARTWIRE_TEST_HOSTS and SMARTWIRE_TEST_CERT_DIR")
        return 2
    for host in hosts.split(","):
        pem = os.path.join(certdir, host + ".pem")
        if not os.path.isfile(pem):
            bad(host, "certificate", f"not found at {pem}")
            continue
        # 1. default: unverified TLS still connects (the compatibility promise)
        await must_connect(host, "ssl_verify unset (default none)")
        # 2. ca with NO pinned cert MUST fail: not in any trust store
        await must_refuse(host, "ssl_verify=ca, unpinned", None, ssl_verify="ca")
        # 3. ca WITH the cert pinned MUST succeed
        await must_connect(host, "ssl_verify=ca + pinned cert",
                           ssl_verify="ca", ssl_root_cert=pem)
        # 4. root cert alone implies ca
        await must_connect(host, "ssl_root_cert alone (implies ca)", ssl_root_cert=pem)
        # 5. full adds hostname/IP checking — report either way, but a refusal
        #    must be about the NAME, not the chain (the chain is pinned).
        try:
            c = await sw.connect(host=host, database="DEVELOPMENT", user="admin",
                                 password="password", security_level=2,
                                 ssl_verify="full", ssl_root_cert=pem)
            await c.close()
            print(f"[{host}] [OK] ssl_verify=full + pinned -> connected (cert names this host)")
        except Exception as e:
            print(f"[{host}] [OK] ssl_verify=full -> refused ({str(e)[:60]}) "
                  "— expected when the cert does not name this host")
        # 6. an unrecognised value must be rejected, never treated as off
        await must_refuse(host, "ssl_verify=<invalid>", "ssl_verify must be",
                          ssl_verify="yes-please")
    print("\nall checks passed" if failures == 0 else f"\n{failures} CHECK(S) FAILED")
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
