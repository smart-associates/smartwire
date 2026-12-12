"""Offline: decoding of JSON, JSONB and JSONPATH values (issue #1063).

NPS 11.2 has no fixed wire encoding for these types (measured, see
docs/session-settings.md 9.11). When every character of a value exists in
LATIN9, the server sends LATIN9 bytes ('é' is e9, '€' is a4). When one
character does not exist in LATIN9, the server sends the UTF-8 bytes of
the whole value. Before the fix the driver read these types as strict
UTF-8: '{"a":"é"}' raised 22021.

The rule now, for the table path ('Y') and the text-row path ('D'):
  - json_encoding "auto" (default): decode as UTF-8; when the bytes are
    not valid UTF-8, decode as LATIN9. Never 22021.
  - json_encoding "utf8": strict UTF-8; bad bytes raise 22021 after the
    'Z', the value stays raw bytes in e.results, the transaction is not
    marked failed.
  - json_encoding "latin9": always LATIN9.
  - any other value raises before any network I/O.
  - NCHAR and NVARCHAR stay strict UTF-8. The unknown type 18 decodes
    through char_varchar_encoding.

A fake server sends real 'T', 'D', 'X' and 'Y' frames. No appliance needed.
Run: python3 test/json_encoding_1063_test.py
"""
import asyncio
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402
from smartwire_async import Connection, SmartWireError  # noqa: E402

checks = 0

# The bytes that NPS 11.2 sent for these values (issue #1063, measured).
LATIN9 = b'{"a":"\xe9\xa4"}'                               # {"a":"é€"}
UTF8 = b'{"a":"\xc3\xa9\xe2\x82\xac\xc5\xbc"}'             # {"a":"é€ż"}
ASCII = b'{"a":1}'
BOTH = b'{"a":"\xc3\xa9"}'          # LATIN9 "Ã©" or UTF-8 "é": the server limit
PATH_LATIN9 = b'$."\xe9\xa4"'
ROWS = [LATIN9, UTF8, ASCII, BOTH]
AUTO = ['{"a":"é€"}', '{"a":"é€ż"}', '{"a":1}', '{"a":"é"}']
OID = {"JSON": 2652, "JSONB": 2653, "JSONPATH": 2654}
DBOS = {"JSON": sa._T_JSON, "JSONB": sa._T_JSONB, "JSONPATH": sa._T_JSONPATH}


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


def frame(ch, body):
    return ch.encode() + b"\xff\xff\xff\xff" + struct.pack(">i", len(body)) + body


def z():
    return frame("Z", b"")


def tdesc(name, oid):
    return frame("T", struct.pack(">h", 1) + name.encode() + b"\0"
                 + struct.pack(">ihib", oid, -1, 24, 0))


def xdesc(ftype, fsize=40):
    return frame("X", struct.pack(">9i", 0, 0, 0, 0, 0, 0, 2, 0, 1)
                 + struct.pack(">9i", ftype, fsize, 0, 0, 0, 0, 0, 0, 0))


def yrow(raw):
    rec = b"\0\0" + struct.pack("<H", len(raw) + 2) + raw
    if len(rec) % 2:
        rec += b"\0"
    return frame("Y", struct.pack(">i", len(rec)) + rec)


def drow(raw):
    return frame("D", b"\x80" + struct.pack(">i", len(raw) + 4) + raw)


def answer(sql):
    """SQL text 'Y JSON' or 'D JSONB': the rows of ROWS in that type on the
    table path or the text-row path. 'Y UNKNOWN', 'Y NVARCHAR': LATIN9."""
    path, kind = sql.split()
    if kind == "UNKNOWN":
        return tdesc("u", 705) + xdesc(sa._T_UNKNOWN) + yrow(b"caf\xe9 \xa4")
    if kind == "NVARCHAR":
        return tdesc("nv", 2530) + xdesc(sa._T_NVARCHAR) + yrow(b"caf\xe9")
    if kind == "VARCHARTEXT":
        return tdesc("v", 1043) + drow(b"caf\xe9")
    rows = [PATH_LATIN9] if kind == "JSONPATH" else ROWS
    out = tdesc("j", OID[kind])
    if path == "Y":
        return out + xdesc(DBOS[kind]) + b"".join(yrow(r) for r in rows)
    return out + b"".join(drow(r) for r in rows)


async def serve(reader, writer):
    try:
        await reader.readexactly(5)
        while True:
            sql = (await reader.readuntil(b"\0"))[:-1].decode()
            if sql in ("BEGIN", "COMMIT", "ROLLBACK"):
                writer.write(frame("C", sql.encode() + b"\0") + z())
            elif sql == "SELECT 1":
                writer.write(tdesc("one", 23) + drow(b"1") + frame("C", b"SELECT\0") + z())
            else:
                writer.write(answer(sql) + frame("C", b"SELECT\0") + z())
            await writer.drain()
            await reader.readexactly(5)
    except (asyncio.IncompleteReadError, ConnectionError):
        pass
    finally:
        writer.close()


async def with_conn(fn):
    server = await asyncio.start_server(serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, "127.0.0.1", "testdb", "u")
    conn.port = port
    try:
        await asyncio.wait_for(fn(conn), 30)
    finally:
        await conn.close()
        server.close()
    print(f"  ok {fn.__name__}")


async def t_auto_reads_both_encodings(conn):
    check(conn._json_encoding == "auto", "the default of json_encoding is auto")
    for path in ("Y", "D"):
        for kind in ("JSON", "JSONB"):
            r = await conn.query(f"{path} {kind}")
            check(r.rows == [[v] for v in AUTO], f"{path} {kind}: {r.rows!r}")
        r = await conn.query(f"{path} JSONPATH")
        check(r.rows == [['$."é€"']], f"{path} JSONPATH: {r.rows!r}")
    check(not conn._closed, "the connection stays open")


async def t_utf8_is_strict(conn):
    conn._json_encoding = "utf8"
    for path in ("Y", "D"):
        await conn.begin()
        try:
            r = await conn.query(f"{path} JSON")
            check(False, f"{path}: LATIN9 bytes with json_encoding=utf8 must raise, got {r.rows!r}")
        except SmartWireError as e:
            check(e.sqlstate == "22021", f"{path}: sqlstate 22021, not {e.sqlstate}: {e}")
            check("column 1 (j)" in str(e) and "json_encoding" in str(e),
                  f"{path}: the message names the column and the option: {e}")
            rows = e.results[0].rows
            check(rows[0] == [LATIN9] and rows[1] == ['{"a":"é€ż"}'],
                  f"{path}: the bad value stays raw bytes, the others are text: {rows!r}")
        # The decode-error rule: 22021 does not mark the transaction failed.
        check(conn._in_tx and not conn._tx_failed, f"{path}: the transaction is not failed")
        r = await conn.query("SELECT 1")
        check(r.rows == [[1]], f"{path}: the next statement works: {r.rows!r}")
        await conn.commit()


async def t_latin9_is_forced(conn):
    conn._json_encoding = "latin9"
    for path in ("Y", "D"):
        r = await conn.query(f"{path} JSON")
        want = [[b.decode("iso8859-15")] for b in ROWS]
        check(r.rows == want and r.rows[3] == ['{"a":"Ã©"}'], f"{path}: {r.rows!r}")


async def t_other_types_keep_their_rule(conn):
    # The unknown type 18 decodes through char_varchar_encoding (LATIN9).
    r = await conn.query("Y UNKNOWN")
    check(r.rows == [["café €"]], f"unknown type, LATIN9 by default: {r.rows!r}")
    conn._char_varchar_encoding = "utf-8"
    try:
        await conn.query("Y UNKNOWN")
        check(False, "unknown type with char_varchar_encoding=utf8 and LATIN9 bytes must raise")
    except SmartWireError as e:
        check(e.sqlstate == "22021", f"unknown type: 22021, not {e.sqlstate}")
    # NVARCHAR and a VARCHAR text row stay strict UTF-8: no LATIN9 fallback.
    for sql in ("Y NVARCHAR", "D VARCHARTEXT"):
        try:
            r = await conn.query(sql)
            check(False, f"{sql}: bytes that are not UTF-8 must raise, got {r.rows!r}")
        except SmartWireError as e:
            check(e.sqlstate == "22021", f"{sql}: 22021, not {e.sqlstate}")
    check(not conn._closed, "the connection stays open")


async def t_stream_auto(conn):
    got = []
    async with conn.stream("Y JSON") as s:
        async for row in s:
            got.append(row)
    check(got == [[v] for v in AUTO], f"a stream reads both encodings: {got!r}")


async def t_option_checked():
    for good, want in (("auto", "auto"), ("AUTO", "auto"), ("utf8", "utf8"), ("UTF-8", "utf8"),
                       ("latin9", "latin9"), ("Latin-9", "latin9"), ("iso-8859-15", "latin9")):
        check(sa._check_json_encoding(good) == want, f"json_encoding {good!r} is {want}")
    for bad in ("", "latin1", "ascii", "utf16", None, 1, True, "auto,utf8"):
        try:
            # Port 1: a connect attempt would raise another error text.
            await sa.connect(host="127.0.0.1", port=1, database="d", user="u", password="p",
                             json_encoding=bad)
            check(False, f"json_encoding={bad!r} must be refused")
        except SmartWireError as e:
            check("json_encoding" in str(e) and "no connection was opened" in str(e),
                  f"json_encoding={bad!r}: refused before any network I/O: {e}")
    print("  ok t_option_checked")


async def t_connect_sets_the_option():
    """connect(json_encoding=...) reaches the Connection: the real connect
    path against a server that closes during the login. The failed connect
    hands its Connection to _close_failed_connect."""
    async def refuse(reader, writer):
        writer.close()
    server = await asyncio.start_server(refuse, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    seen = []
    real = sa._close_failed_connect

    def spy(c, writer):
        seen.append(c)
        return real(c, writer)
    sa._close_failed_connect = spy
    try:
        try:
            await sa.connect(host="127.0.0.1", port=port, database="d", user="u", password="p",
                             json_encoding="Latin9")
            check(False, "the login against a server that closes must fail")
        except SmartWireError:
            pass
        check(len(seen) == 1 and seen[0] is not None and seen[0]._json_encoding == "latin9",
              f"connect() sets the checked value on the connection: {seen!r}")
    finally:
        sa._close_failed_connect = real
        server.close()
    print("  ok t_connect_sets_the_option")


async def amain():
    for t in (t_auto_reads_both_encodings, t_utf8_is_strict, t_latin9_is_forced,
              t_other_types_keep_their_rule, t_stream_auto):
        await with_conn(t)
    await t_option_checked()
    await t_connect_sets_the_option()


def main():
    asyncio.run(amain())
    print(f"json_encoding_1063_test: {checks} checks passed")


if __name__ == "__main__":
    main()
