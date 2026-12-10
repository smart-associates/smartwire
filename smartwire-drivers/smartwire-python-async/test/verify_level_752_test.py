"""Offline: a certificate check with security_level 0 or 1 (issue #752).

ssl_verify="ca"/"full" or ssl_root_cert asks for a verified TLS session.
Before, the driver sent the caller's level 0 or 1 to the server, the server
answered 'N', and the error blamed "an on-path attacker":
1. Level 1 (only unsecured) contradicts the certificate check. connect()
   must refuse before any network I/O, with an error that names both.
2. Level 0 (prefer unsecured) must ask for TLS, as level 2 does, the same as
   require_forward_secrecy (#134).

The fake server records the level that the client sends in the
SSL_NEGOTIATE frame, answers 'N' and closes.

Run: python3 test/verify_level_752_test.py
"""
import asyncio
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402
from smartwire_async import SmartWireError  # noqa: E402

# #889: the missing path is inside a fresh temporary directory, so no other
# process on a shared host can have created it.
import atexit as _atexit, tempfile as _tempfile  # noqa: E402
MISSING_DIR = _tempfile.mkdtemp(prefix="sw752_")
_atexit.register(os.rmdir, MISSING_DIR)
MISSING = os.path.join(MISSING_DIR, "pin.pem")

checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


async def main():
    accepted = []
    levels = []

    async def fake(r, w):
        accepted.append(1)
        try:
            await r.readexactly(8)                 # length + version proposal
            w.write(b"N")
            n = struct.unpack(">i", await r.readexactly(4))[0]
            await r.readexactly(n - 4)             # database
            w.write(b"N")
            n = struct.unpack(">i", await r.readexactly(4))[0]
            body = await r.readexactly(n - 4)      # SSL_NEGOTIATE: int16 code, int32 level
            levels.append(struct.unpack(">hi", body)[1])
            w.write(b"N")                          # the server declines TLS
            await w.drain()
            await r.read()
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            w.close()

    srv = await asyncio.start_server(fake, "127.0.0.1", 0)
    port = srv.sockets[0].getsockname()[1]
    kw = dict(host="127.0.0.1", port=port, database="D", user="U", password="p")
    try:
        # 1. Level 1: refused before any network I/O, no attacker text.
        for opts in (dict(ssl_verify="ca"), dict(ssl_verify="full"),
                     dict(ssl_root_cert=MISSING)):
            err = None
            try:
                await asyncio.wait_for(sa.connect(**kw, security_level=1, **opts), 5)
            except Exception as e:     # noqa: BLE001
                err = e
            check(isinstance(err, SmartWireError), f"level 1 + {opts}: SmartWireError, got {err!r}")
            check("security_level=1" in str(err) and "attacker" not in str(err),
                  f"level 1 + {opts}: the error names the conflict: {err}")
            await asyncio.sleep(0)
            check(not accepted, f"level 1 + {opts}: no network I/O ({len(accepted)} accepted)")

        # 2. Level 0: the client asks for TLS (level 2), and still refuses 'N'.
        for opts in (dict(ssl_verify="ca"), dict(ssl_root_cert=MISSING)):
            levels.clear()
            err = None
            try:
                await asyncio.wait_for(sa.connect(**kw, security_level=0, **opts), 5)
            except Exception as e:     # noqa: BLE001
                err = e
            check(isinstance(err, SmartWireError), f"level 0 + {opts}: 'N' refused, got {err!r}")
            check(levels == [2], f"level 0 + {opts}: the client asks for TLS (2), sent {levels}")

        # Control: level 0 with no certificate check still sends 0.
        levels.clear()
        try:
            await asyncio.wait_for(sa.connect(**kw, security_level=0), 5)
        except Exception:      # noqa: BLE001 - the fake server ends the login
            pass
        check(levels == [0], f"level 0 without a check sends 0: {levels}")
    finally:
        srv.close()
        await srv.wait_closed()
    print(f"[OK] verify_level_752_test: {checks} checks passed")


if __name__ == "__main__":
    asyncio.run(main())
