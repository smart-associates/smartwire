"""Live: the tap config key char_varchar_encoding (#959).

Needs SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB. Makes the tables i959_enc
and i959_utf8 and drops them at the end. Small queries only.
Exit 0 ok, 1 fail, 2 no host.
Run (from smartwire-drivers): python smartwire-singer/test/encoding_959_live.py

Checks on each host, through the tap entry point (tap.main --config):
  - no key (latin9) reads '€uro Š ž œ Ÿ' unchanged;
  - latin1 reads the same bytes as '¤uro ¦ ¸ ½ ¾';
  - utf8 reads the UTF-8 bytes of 'café ż €' (made with chr()) exactly;
  - an unknown value raises SmartWireError.
"""
import asyncio
import io
import json
import os
import shutil
import sys
import tempfile
from contextlib import redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, ".."),
                os.path.join(HERE, "..", "..", "smartwire-python-async")]
import smartwire_async as sa  # noqa: E402
from smartwire_singer import tap  # noqa: E402

TEXT = "€uro Š ž œ Ÿ"      # '€uro Š ž œ Ÿ'
AS_LATIN1 = "¤uro ¦ ¸ ½ ¾"  # '¤uro ¦ ¸ ½ ¾'
UTF8_TEXT = "café ż €"                # 'café ż €'
# One chr() for each UTF-8 byte, so that no conversion changes the bytes.
UTF8_SQL = " || ".join("chr(%d)" % b for b in UTF8_TEXT.encode("utf-8"))
TABLES = ("i959_enc", "i959_utf8")
TMP = tempfile.mkdtemp()   # mode 0700: the config file holds the password


def cfg(host, **extra):
    return dict(host=host, database=os.environ["SMARTWIRE_TEST_DB"],
                user=os.environ["SMARTWIRE_TEST_USER"],
                password=os.environ["SMARTWIRE_TEST_PASSWORD"], **extra)


def report(ok, what):
    print(("ok   " if ok else "FAIL ") + what)
    return ok


async def setup(host, create):
    c = await sa.connect(**cfg(host))
    try:
        for t in TABLES:
            try:
                await c.query("DROP TABLE %s" % t)
                if not create:
                    print("ok   table %s dropped" % t)
            except sa.SmartWireError as e:
                if not create:
                    print("note DROP TABLE %s: %s" % (t, e))
        if create:
            await c.query("CREATE TABLE i959_enc (v VARCHAR(40)) DISTRIBUTE ON RANDOM")
            await c.query("INSERT INTO i959_enc VALUES ('%s')" % TEXT)
            await c.query("CREATE TABLE i959_utf8 (u VARCHAR(40)) DISTRIBUTE ON RANDOM")
            await c.query("INSERT INTO i959_utf8 VALUES (%s)" % UTF8_SQL)
    finally:
        await c.close()


def tap_records(host, table, **extra):
    path = os.path.join(TMP, "cfg.json")
    with open(path, "w") as fh:
        json.dump(cfg(host, table=table, **extra), fh)
    buf = io.StringIO()
    try:
        with redirect_stdout(buf):
            tap.main(["--config", path])
    finally:
        os.unlink(path)
    msgs = [json.loads(line) for line in buf.getvalue().splitlines()]
    return [list(m["record"].values())[0] for m in msgs if m["type"] == "RECORD"]


def run(host):
    ok = True
    asyncio.run(setup(host, True))
    try:
        got = tap_records(host, "i959_enc")
        ok &= report(got == [TEXT], "no key (latin9) emits %r" % got)
        got = tap_records(host, "i959_enc", char_varchar_encoding="latin9")
        ok &= report(got == [TEXT], "latin9 emits %r" % got)
        got = tap_records(host, "i959_enc", char_varchar_encoding="latin1")
        ok &= report(got == [AS_LATIN1], "latin1 emits %r" % got)
        got = tap_records(host, "i959_utf8", char_varchar_encoding="utf8")
        ok &= report(got == [UTF8_TEXT], "utf8 emits %r" % got)
        try:
            tap_records(host, "i959_enc", char_varchar_encoding="cp1252")
            ok &= report(False, "cp1252 must raise")
        except sa.SmartWireError as e:
            ok &= report("char_varchar_encoding" in str(e), "unknown value refused: %s" % e)
    finally:
        asyncio.run(setup(host, False))
    return ok


hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
if not hosts:
    print("no SMARTWIRE_TEST_HOSTS")
    sys.exit(2)
all_ok = True
try:
    for i, h in enumerate(hosts, 1):
        print("-- host %d of %d" % (i, len(hosts)))
        all_ok &= run(h)
finally:
    shutil.rmtree(TMP, ignore_errors=True)
sys.exit(0 if all_ok else 1)
