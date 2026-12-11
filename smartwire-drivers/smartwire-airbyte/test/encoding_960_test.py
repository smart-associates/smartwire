"""Offline test for #960: the connector spec field char_varchar_encoding
(default latin9) reaches smartwire_async.connect. An unknown value fails
with a clear error before any network I/O. No appliance.
Run (from smartwire-drivers): python smartwire-airbyte/test/encoding_960_test.py
"""
import asyncio
import io
import json
import os
import sys
import tempfile
from contextlib import redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python-async"))
import smartwire_async  # noqa: E402
from smartwire_airbyte import connector  # noqa: E402

REAL_CONNECT = smartwire_async.connect
SEEN = []
CFG = dict(host="h", database="d", user="u", password="p",
           streams=[{"name": "s", "sql": "select 1"}])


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


def run_main(command, cfg):
    """Run the connector entry point with cfg as the --config file; return
    (exit code, the emitted messages)."""
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as fh:
        json.dump(cfg, fh)
    buf = io.StringIO()
    try:
        with redirect_stdout(buf):
            rc = connector.main([command, "--config", fh.name])
    finally:
        os.unlink(fh.name)
    return rc, [json.loads(line) for line in buf.getvalue().splitlines()]


# 1. The spec shows the field, with the default latin9.
field = connector._SPEC["connectionSpecification"]["properties"].get("char_varchar_encoding")
check("spec has char_varchar_encoding, default latin9",
      bool(field) and field.get("default") == "latin9" and field.get("type") == "string",
      repr(field))
check("spec lists latin9, latin1 and utf8",
      bool(field) and field.get("enum") == ["latin9", "latin1", "utf8"], repr(field))
rc, msgs = run_main("spec", {})
spec_props = msgs[0]["spec"]["connectionSpecification"]["properties"] if msgs else {}
check("the spec command emits the field", "char_varchar_encoding" in spec_props, repr(msgs)[:200])

# 2. The value reaches smartwire_async.connect, the default too.
smartwire_async.connect = _record
try:
    for label, cfg, want in (("no field", CFG, "latin9"),
                             ("latin1", dict(CFG, char_varchar_encoding="latin1"), "latin1"),
                             ("utf8", dict(CFG, char_varchar_encoding="utf8"), "utf8")):
        SEEN.clear()
        try:
            asyncio.run(connector._connect(cfg))
        except _Stop:
            pass
        got = SEEN[-1].get("char_varchar_encoding") if SEEN else None
        check("%s: %s reaches connect" % (label, want), got == want, repr(got))
    # The entry point that Airbyte calls reads the field from the config file.
    for command in ("check", "read"):
        SEEN.clear()
        run_main(command, dict(CFG, char_varchar_encoding="utf8"))
        got = SEEN[-1].get("char_varchar_encoding") if SEEN else None
        check("main %s: utf8 from the config file reaches connect" % command,
              got == "utf8", repr(got))
finally:
    smartwire_async.connect = REAL_CONNECT

# 3. An unknown value fails before any network I/O, with a clear message.
OPENED = []
real_open = asyncio.open_connection


async def _no_net(*a, **k):
    OPENED.append(a)
    raise AssertionError("open_connection called")


asyncio.open_connection = _no_net
try:
    OPENED.clear()
    rc, msgs = run_main("check", dict(CFG, char_varchar_encoding="ebcdic"))
    status = msgs[-1].get("connectionStatus", {}) if msgs else {}
    check("check: ebcdic gives FAILED with a clear message",
          status.get("status") == "FAILED"
          and "char_varchar_encoding" in status.get("message", "")
          and "ebcdic" in status.get("message", ""), repr(msgs))
    check("check: no network I/O for ebcdic", not OPENED, repr(OPENED))
    OPENED.clear()
    rc, msgs = run_main("read", dict(CFG, char_varchar_encoding="ebcdic"))
    text = json.dumps(msgs)
    check("read: ebcdic exits 1 with a clear error",
          rc == 1 and "char_varchar_encoding" in text and "RECORD" not in text,
          "rc=%r %s" % (rc, text[:200]))
    check("read: no network I/O for ebcdic", not OPENED, repr(OPENED))
finally:
    asyncio.open_connection = real_open

if failures:
    print("%d FAILED" % failures)
    sys.exit(1)
print("all ok")
