"""Offline test for #958: the arrow reader functions take
char_varchar_encoding (default latin9) and pass it to smartwire_async.connect.
An unknown value fails with a clear error before any network I/O.
No appliance. Run (from smartwire-drivers): python smartwire-arrow/test/encoding_958_test.py
"""
import asyncio
import inspect
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python-async"))
import smartwire_async  # noqa: E402
import smartwire_arrow  # noqa: E402

REAL_CONNECT = smartwire_async.connect
SEEN = []


class _Stop(Exception):
    pass


async def _record(**kw):
    SEEN.append(kw)
    raise _Stop()


CFG = dict(host="h", database="d", user="u", password="p")
READERS = {
    "fetch_arrow": lambda **kw: smartwire_arrow.fetch_arrow(sql="select 1", **CFG, **kw),
    "to_arrow": lambda **kw: smartwire_arrow.to_arrow(sql="select 1", **CFG, **kw),
    "fetch_arrow_async": lambda **kw: asyncio.run(
        smartwire_arrow.fetch_arrow_async(sql="select 1", **CFG, **kw)),
}


def recorded(call, **kw):
    SEEN.clear()
    try:
        call(**kw)
    except _Stop:
        pass
    assert SEEN, "connect not called"
    return SEEN[-1]


failures = 0


def check(label, cond, detail=""):
    global failures
    print(("ok   " if cond else "FAIL ") + label + ("" if cond else ": " + detail))
    if not cond:
        failures += 1


# 1. The option is a documented keyword with the default latin9.
for name in ("fetch_arrow", "fetch_arrow_async", "query_duckdb"):
    p = inspect.signature(getattr(smartwire_arrow, name)).parameters.get("char_varchar_encoding")
    check("%s has keyword char_varchar_encoding='latin9'" % name,
          p is not None and p.default == "latin9", repr(p))

# 2. The value reaches smartwire_async.connect, the default too.
smartwire_async.connect = _record
try:
    for name, call in READERS.items():
        kw = recorded(call)
        check("%s: default latin9 reaches connect" % name,
              kw.get("char_varchar_encoding") == "latin9", repr(kw.get("char_varchar_encoding")))
        for value in ("latin1", "UTF-8"):
            kw = recorded(call, char_varchar_encoding=value)
            check("%s: %s reaches connect" % (name, value),
                  kw.get("char_varchar_encoding") == value, repr(kw.get("char_varchar_encoding")))
finally:
    smartwire_async.connect = REAL_CONNECT

# 3. An unknown value fails before any network I/O, with the option name.
OPENED = []
real_open = asyncio.open_connection


async def _no_net(*a, **k):
    OPENED.append(a)
    raise AssertionError("open_connection called")


asyncio.open_connection = _no_net
try:
    for name, call in READERS.items():
        OPENED.clear()
        try:
            call(char_varchar_encoding="ebcdic")
            check("%s: unknown value raises" % name, False, "no error")
        except smartwire_async.SmartWireError as e:
            check("%s: unknown value raises a clear error" % name,
                  "char_varchar_encoding" in str(e) and "ebcdic" in str(e), str(e))
        check("%s: no network I/O for an unknown value" % name, not OPENED, repr(OPENED))
finally:
    asyncio.open_connection = real_open

if failures:
    print("%d FAILED" % failures)
    sys.exit(1)
print("all ok")
