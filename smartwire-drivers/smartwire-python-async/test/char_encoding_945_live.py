"""Live: the char_varchar_encoding connect option (issue #945, part 3).

Needs SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD; SMARTWIRE_TEST_DB (SWTEST). Makes the table
i945_enc and drops it at the end. Small queries only (NPS 7.2 is fragile).
Exit 0 ok, 1 fail, 2 no host.

Checks on each host:
  - latin9 (the default) reads '€uro Š ž œ Ÿ' unchanged;
  - latin1 reads the same bytes as '¤uro ¦ ¸ ½ ¾';
  - utf8 raises SmartWireError (sqlstate 22021) for the LATIN9 bytes and
    the connection stays usable;
  - an unknown value raises before any network I/O;
  - utf8 reads valid UTF-8 bytes in a VARCHAR ('café ż €', inserted byte
    by byte with chr(), because NPS keeps any byte in a LATIN9 column) as
    the exact string; latin1 reads the same bytes one character per byte.
"""
import asyncio
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402

TEXT = "€uro Š ž œ Ÿ"        # '€uro Š ž œ Ÿ'
AS_LATIN1 = "¤uro ¦ ¸ ½ ¾"   # '¤uro ¦ ¸ ½ ¾'
SELECT = "SELECT v FROM i945_enc"
UTF8_TEXT = "caf\u00e9 \u017c \u20ac"                   # 'café ż €'
UTF8_BYTES = UTF8_TEXT.encode("utf-8")
# The UTF-8 bytes as an NPS expression, one chr() for each byte, so that
# no client or server conversion changes them.
UTF8_SQL = " || ".join(f"chr({b})" for b in UTF8_BYTES)
SELECT_U = "SELECT u FROM i945_enc_u"


async def conn(host, **kw):
    return await sa.connect(host=host, database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
                            user=os.environ["SMARTWIRE_TEST_USER"],
                            password=os.environ["SMARTWIRE_TEST_PASSWORD"], **kw)


def report(ok, what):
    print(("ok   " if ok else "FAIL ") + what)
    return ok


async def run(host):
    ok = True
    c = await conn(host)
    try:
        for t in ("i945_enc", "i945_enc_u"):
            try:
                await c.query(f"DROP TABLE {t}")
            except sa.SmartWireError:
                pass                                # not there: a clean start
        await c.query("CREATE TABLE i945_enc (v VARCHAR(40)) DISTRIBUTE ON RANDOM")
        await c.query(f"INSERT INTO i945_enc VALUES ('{TEXT}')")
        got = (await c.query(SELECT)).rows
        ok &= report(got == [[TEXT]], f"latin9 (default) reads {got!r}")

        c1 = await conn(host, char_varchar_encoding="latin1")
        try:
            got = (await c1.query(SELECT)).rows
            ok &= report(got == [[AS_LATIN1]], f"latin1 reads {got!r}")
        finally:
            await c1.close()

        c9 = await conn(host, char_varchar_encoding="ISO-8859-15")
        try:
            got = (await c9.query(SELECT)).rows
            ok &= report(got == [[TEXT]], f"ISO-8859-15 reads {got!r}")
        finally:
            await c9.close()

        c8 = await conn(host, char_varchar_encoding="utf8")
        try:
            try:
                got = (await c8.query(SELECT)).rows
                ok &= report(False, f"utf8 must raise for LATIN9 bytes, got {got!r}")
            except sa.SmartWireError as e:
                ok &= report(e.sqlstate == "22021", f"utf8 raises {e.sqlstate}: {e}")
            got = (await c8.query("SELECT 1")).rows
            ok &= report(got == [[1]], "the utf8 connection stays usable")
        finally:
            await c8.close()

        await c.query("CREATE TABLE i945_enc_u (u VARCHAR(40)) DISTRIBUTE ON RANDOM")
        await c.query(f"INSERT INTO i945_enc_u VALUES ({UTF8_SQL})")
        c1 = await conn(host, char_varchar_encoding="latin1")
        try:
            got = (await c1.query(SELECT_U)).rows
            want = UTF8_BYTES.decode("iso8859-1")
            ok &= report(got == [[want]], f"the stored bytes are the UTF-8 bytes (latin1 view) {got!r}")
        finally:
            await c1.close()
        c8 = await conn(host, char_varchar_encoding="utf8")
        try:
            got = (await c8.query(SELECT_U)).rows
            ok &= report(got == [[UTF8_TEXT]], f"utf8 reads valid UTF-8 bytes as {got!r}")
        finally:
            await c8.close()

        try:
            await conn(host, char_varchar_encoding="cp1252")
            ok &= report(False, "cp1252 must raise")
        except sa.SmartWireError as e:
            ok &= report("char_varchar_encoding" in str(e), f"unknown value refused: {e}")
    finally:
        try:
            for t in ("i945_enc", "i945_enc_u"):
                try:
                    await c.query(f"DROP TABLE {t}")
                    print(f"ok   table {t} dropped")
                except sa.SmartWireError as e:
                    print(f"note DROP TABLE {t}: {e}")
        finally:
            await c.close()
    return ok


async def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        return 2
    ok = True
    for i, host in enumerate(hosts, 1):
        print(f"-- host {i}")
        ok &= await run(host)
    return 0 if ok else 1


sys.exit(asyncio.run(main()))
