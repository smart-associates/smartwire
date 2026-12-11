"""Live: the char_varchar_encoding option of the arrow readers (#958).

Needs SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB. Makes the tables i958_enc
and i958_utf8 and drops them at the end. Small queries only.
Exit 0 ok, 1 fail, 2 no host.
Run (from smartwire-drivers): python smartwire-arrow/test/encoding_958_live.py

Checks on each host, through smartwire_arrow.to_arrow:
  - latin9 (the default) reads '€uro Š ž œ Ÿ' unchanged;
  - latin1 reads the same bytes as '¤uro ¦ ¸ ½ ¾';
  - utf8 reads the UTF-8 bytes of 'café ż €' (made with chr()) exactly;
  - an unknown value raises SmartWireError.
"""
import asyncio
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, ".."),
                os.path.join(HERE, "..", "..", "smartwire-python-async")]
import smartwire_async as sa  # noqa: E402
import smartwire_arrow as na  # noqa: E402

TEXT = "€uro Š ž œ Ÿ"      # '€uro Š ž œ Ÿ'
AS_LATIN1 = "¤uro ¦ ¸ ½ ¾"  # '¤uro ¦ ¸ ½ ¾'
UTF8_TEXT = "café ż €"                # 'café ż €'
# One chr() for each UTF-8 byte, so that no conversion changes the bytes.
UTF8_SQL = " || ".join("chr(%d)" % b for b in UTF8_TEXT.encode("utf-8"))
TABLES = ("i958_enc", "i958_utf8")


def kw(host):
    return dict(host=host, database=os.environ["SMARTWIRE_TEST_DB"],
                user=os.environ["SMARTWIRE_TEST_USER"],
                password=os.environ["SMARTWIRE_TEST_PASSWORD"])


def report(ok, what):
    print(("ok   " if ok else "FAIL ") + what)
    return ok


async def setup(host, create):
    c = await sa.connect(**kw(host))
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
            await c.query("CREATE TABLE i958_enc (v VARCHAR(40)) DISTRIBUTE ON RANDOM")
            await c.query("INSERT INTO i958_enc VALUES ('%s')" % TEXT)
            await c.query("CREATE TABLE i958_utf8 (u VARCHAR(40)) DISTRIBUTE ON RANDOM")
            await c.query("INSERT INTO i958_utf8 VALUES (%s)" % UTF8_SQL)
    finally:
        await c.close()


def read(host, sql, **opt):
    return na.to_arrow(sql=sql, **kw(host), **opt).column(0).to_pylist()


def run(host):
    ok = True
    asyncio.run(setup(host, True))
    try:
        got = read(host, "SELECT v FROM i958_enc")
        ok &= report(got == [TEXT], "default (latin9) reads %r" % got)
        got = read(host, "SELECT v FROM i958_enc", char_varchar_encoding="latin9")
        ok &= report(got == [TEXT], "latin9 reads %r" % got)
        got = read(host, "SELECT v FROM i958_enc", char_varchar_encoding="latin1")
        ok &= report(got == [AS_LATIN1], "latin1 reads %r" % got)
        got = read(host, "SELECT u FROM i958_utf8", char_varchar_encoding="utf8")
        ok &= report(got == [UTF8_TEXT], "utf8 reads %r" % got)
        try:
            read(host, "SELECT v FROM i958_enc", char_varchar_encoding="cp1252")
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
for i, h in enumerate(hosts, 1):
    print("-- host %d of %d" % (i, len(hosts)))
    all_ok &= run(h)
sys.exit(0 if all_ok else 1)
