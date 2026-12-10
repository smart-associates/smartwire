"""Offline regression test for #61: an 'N' answer to SSL_NEGOTIATE is fatal
when the caller set ssl_verify=ca/full or ssl_root_cert, at any
security_level. Loopback fake server; no appliance.

Run: python3 test/ssl_strip_verify_test.py
"""
import asyncio
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import smartwire_async  # noqa: E402
from smartwire_async import SmartWireError  # noqa: E402

# #889: the missing path is inside a fresh temporary directory, so no other
# process on a shared host can have created it.
import atexit as _atexit, tempfile as _tempfile  # noqa: E402
MISSING_DIR = _tempfile.mkdtemp(prefix="swstrip_")
_atexit.register(os.rmdir, MISSING_DIR)
MISSING = os.path.join(MISSING_DIR, "pin.pem")


async def _run(level, **kw):
    seen = []

    async def server(r, w):
        try:
            for _ in range(4):           # BEGIN, DB, SSL_NEGOTIATE, then USER
                data = await asyncio.wait_for(r.read(4096), 2)
                if not data:
                    break
                seen.append(data)
                w.write(b"N")
                await w.drain()
        except Exception:
            pass
        finally:
            w.close()

    srv = await asyncio.start_server(server, "127.0.0.1", 0)
    port = srv.sockets[0].getsockname()[1]
    try:
        await asyncio.wait_for(smartwire_async.connect(
            host="127.0.0.1", port=port, database="db", user="DUMMYUSER",
            password="pw", security_level=level, **kw), 5)
        err = None
    except SmartWireError as e:
        err = e
    except Exception as e:               # later protocol failure in cleartext
        err = e
    srv.close()
    await srv.wait_closed()
    sent_user = any(b"DUMMYUSER" in d for d in seen)
    return err, sent_user


async def main():
    for level in (0, 1, 2):
        for kw in ({"ssl_verify": "ca"}, {"ssl_verify": " FULL "},
                   {"ssl_root_cert": MISSING}):
            err, sent_user = await _run(level, **kw)
            assert isinstance(err, SmartWireError) and "ssl_verify" in str(err), (level, kw, err)
            assert not sent_user, (level, kw, "USER sent in cleartext")
    print("ok   'N' with ssl_verify/ssl_root_cert at levels 0-2: refused, no USER sent")
    err, sent_user = await _run(2)
    assert sent_user, "no-verification 'N' path must still proceed to USER"
    print("ok   'N' with no verification requested: proceeds (unchanged)")
    err, sent_user = await _run(3)
    assert isinstance(err, SmartWireError) and not sent_user
    print("ok   'N' at security_level 3: refused (unchanged)")


def test_56_field_size():
    import struct
    from smartwire_async import _Dbos
    desc = lambda fs: struct.pack(">9i", 0, 0, 0, 0, 0, 0, 0, 0, 1) + struct.pack(">9i", 21, fs, 0, 0, 0, 0, 0, 0, 0)
    for fs in (65537, 2147483647, -1):
        try:
            _Dbos(desc(fs))
        except SmartWireError as e:
            assert "field size" in str(e), e
        else:
            raise AssertionError(f"field size {fs} must be refused")
    assert _Dbos(desc(65536)).num_fields == 1
    print("ok   #56 field size above 64 KiB refused; 65536 parses")


test_56_field_size()
asyncio.run(main())
