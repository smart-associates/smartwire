"""Offline: bad ssl_verify and ssl_root_cert values fail closed (issue #751).

An empty ssl_root_cert or ssl_verify ("" from a config file with an unset
variable) turned certificate verification OFF in silence: the code read ""
as "not set". ssl_verify=True raised a raw AttributeError. Each bad value
must raise SmartWireError before any network I/O.

The test runs a listener that counts accepted connections. Each refused
connect() must leave the count at zero.

Run: python3 test/tls_option_values_751_test.py
"""
import asyncio
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402
from smartwire_async import SmartWireError  # noqa: E402

checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


async def main():
    accepted = []

    async def count(r, w):
        accepted.append(1)
        w.close()

    srv = await asyncio.start_server(count, "127.0.0.1", 0)
    port = srv.sockets[0].getsockname()[1]
    kw = dict(host="127.0.0.1", port=port, database="D", user="U", password="p",
              security_level=3)
    bad = [
        dict(ssl_root_cert=""),
        dict(ssl_root_cert="   "),
        dict(ssl_verify="ca", ssl_root_cert=""),
        dict(ssl_verify=""),
        dict(ssl_verify="  "),
        dict(ssl_verify=True),
        dict(ssl_verify=False),
        dict(ssl_verify=1),
        dict(ssl_verify=b"ca"),
        dict(ssl_verify="yes"),
        dict(ssl_root_cert=True),
        dict(ssl_root_cert=b"/tmp/x.pem"),
    ]
    try:
        for opts in bad:
            err = None
            try:
                await asyncio.wait_for(sa.connect(**kw, **opts), 5)
            except Exception as e:   # noqa: BLE001 - the test inspects the type
                err = e
            check(isinstance(err, SmartWireError),
                  f"{opts} must raise SmartWireError, got {type(err).__name__}: {err!r}")
            name = next(iter(opts)) if len(opts) == 1 else "ssl_root_cert"
            check(name in str(err), f"{opts}: the error names {name}: {err}")
            await asyncio.sleep(0)
            check(not accepted, f"{opts}: refused before any network I/O ({len(accepted)} accepted)")
    finally:
        srv.close()
        await srv.wait_closed()

    # The checker itself: good values pass and are normalised.
    check(sa._check_tls_options("none", None) == ("none", None), "the default passes")
    check(sa._check_tls_options(None, None) == ("none", None), "None means not set")
    check(sa._check_tls_options(" CA ", None) == ("ca", None), "case and blanks are normalised")
    check(sa._check_tls_options("full", "/x.pem") == ("full", "/x.pem"), "full with a cert")
    check(sa._check_tls_options("none", "/x.pem") == ("ca", "/x.pem"), "a cert implies ca")
    print(f"[OK] tls_option_values_751_test: {checks} checks passed")


if __name__ == "__main__":
    asyncio.run(main())
