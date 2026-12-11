"""Offline test for #959: the tap config key char_varchar_encoding (default
latin9) reaches smartwire_async.connect. An unknown value fails with a clear
error before any network I/O. No appliance.
Run (from smartwire-drivers): python smartwire-singer/test/encoding_959_test.py
"""
import asyncio
import json
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python-async"))
import smartwire_async  # noqa: E402
from smartwire_singer import tap  # noqa: E402

REAL_CONNECT = smartwire_async.connect
SEEN = []
CFG = dict(host="h", database="d", user="u", password="p", sql="select 1")


class _Stop(Exception):
    pass


async def _record(**kw):
    SEEN.append(kw)
    raise _Stop()


failures = 0


def check(label, cond, detail=""):
    global failures
    print(("ok   " if cond else "FAIL ") + label + ("" if cond else ": " + detail))
    if not cond:
        failures += 1


def recorded(cfg):
    SEEN.clear()
    try:
        asyncio.run(tap._run(cfg, True))
    except _Stop:
        pass
    assert SEEN, "connect not called"
    return SEEN[-1].get("char_varchar_encoding")


def main_with(cfg):
    """Run the tap entry point (tap.main) with cfg as the --config file."""
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as fh:
        json.dump(cfg, fh)
    try:
        return tap.main(["--config", fh.name, "--discover"])
    finally:
        os.unlink(fh.name)


# 1. The value reaches smartwire_async.connect, the default too.
smartwire_async.connect = _record
try:
    got = recorded(CFG)
    check("no key: latin9 reaches connect", got == "latin9", repr(got))
    for value in ("latin1", "utf8", "ISO-8859-15"):
        got = recorded(dict(CFG, char_varchar_encoding=value))
        check("%s reaches connect" % value, got == value, repr(got))
    # The entry point that Singer and Meltano call reads the key from the file.
    SEEN.clear()
    try:
        main_with(dict(CFG, char_varchar_encoding="utf8"))
    except _Stop:
        pass
    got = SEEN[-1].get("char_varchar_encoding") if SEEN else None
    check("tap.main: utf8 from the config file reaches connect", got == "utf8", repr(got))
finally:
    smartwire_async.connect = REAL_CONNECT

# 2. An unknown value (or JSON null) fails before any network I/O.
OPENED = []
real_open = asyncio.open_connection


async def _no_net(*a, **k):
    OPENED.append(a)
    raise AssertionError("open_connection called")


asyncio.open_connection = _no_net
try:
    for value in ("ebcdic", None):
        OPENED.clear()
        try:
            main_with(dict(CFG, char_varchar_encoding=value))
            check("%r raises" % (value,), False, "no error")
        except smartwire_async.SmartWireError as e:
            check("%r raises a clear error" % (value,),
                  "char_varchar_encoding" in str(e) and repr(value) in str(e), str(e))
        check("%r: no network I/O" % (value,), not OPENED, repr(OPENED))
finally:
    asyncio.open_connection = real_open

if failures:
    print("%d FAILED" % failures)
    sys.exit(1)
print("all ok")
