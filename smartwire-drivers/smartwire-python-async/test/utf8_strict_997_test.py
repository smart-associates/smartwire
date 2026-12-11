"""Offline: invalid UTF-8 in NCHAR, NVARCHAR, JSON and text rows (issue #997).

Since #1063, JSON, JSONB and JSONPATH follow json_encoding (strict UTF-8
only with "utf8"), and the unknown type follows char_varchar_encoding.

Before the fix, the dbos decoder read NCHAR, NVARCHAR, JSON, JSONB,
JSONPATH and unknown-type values with errors="replace": bytes that are not
UTF-8 became U+FFFD with no error. The 'D' (text row) path raised a raw
UnicodeDecodeError in the middle of the answer, and the driver closed the
connection. The rules now:
  - a value that is not valid UTF-8 raises SmartWireError, sqlstate 22021,
    after the answer is read to its 'Z'; the message names the column;
  - the value stays raw bytes in e.results, never U+FFFD;
  - the connection stays usable;
  - (coordinator rule) a 22021 is a client-side read error: it does not
    mark the transaction failed, and the next statement and COMMIT work;
  - (coordinator rule) rows that the caller never fetched (an early close
    of a stream, drained to the end) do not raise.

A fake server sends real 'T', 'D', 'X' and 'Y' frames. No appliance needed.
Run: python3 test/utf8_strict_997_test.py
"""
import asyncio
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402
from smartwire_async import Connection, SmartWireError  # noqa: E402

checks = 0

GOOD = ["€uro Š ž œ Ÿ", "café ż €"]
BAD_UTF8 = b"ok \xff\xfe end"
BAD_JSON = b'{"a": "\xc3"}'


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


# SQL text -> (column name, oid, dbos type or None for the 'D' path, rows)
TABLES = {
    "NVARCHAR": ("nv", 2530, sa._T_NVARCHAR, [GOOD[0].encode(), BAD_UTF8, GOOD[1].encode()]),
    "NCHAR": ("nc", 2522, sa._T_NCHAR, [b"ab", BAD_UTF8, b"cd"]),
    "JSON": ("j", 3802, sa._T_JSON, [b'{"a": 1}', BAD_JSON, b'{"b": 2}']),
    "JSONB": ("jb", 3802, sa._T_JSONB, [b'{"a": 1}', BAD_JSON]),
    "JSONPATH": ("jp", 3802, sa._T_JSONPATH, [b"$.a", BAD_UTF8]),
    "UNKNOWN": ("u", 705, sa._T_UNKNOWN, [b"x", BAD_UTF8]),
    "TEXTROW": ("t", 1043, None, [b"first", BAD_UTF8, b"last"]),
    "GOODN": ("nv", 2530, sa._T_NVARCHAR, [g.encode() for g in GOOD]),
    "GOODTEXT": ("t", 1043, None, [g.encode() for g in GOOD]),
    "LATEBAD": ("nv", 2530, sa._T_NVARCHAR, [b"r%d" % i for i in range(50)] + [BAD_UTF8]),
}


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
                name, oid, ftype, rows = TABLES[sql]
                out = tdesc(name, oid)
                if ftype is None:
                    out += b"".join(drow(r) for r in rows)
                else:
                    out += xdesc(ftype) + b"".join(yrow(r) for r in rows)
                writer.write(out + frame("C", b"SELECT\0") + z())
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


async def expect_22021(conn, sql, col_text, bad):
    try:
        r = await conn.query(sql)
        check(False, f"{sql}: invalid UTF-8 must raise, got {r.rows!r}")
    except SmartWireError as e:
        check(e.sqlstate == "22021", f"{sql}: sqlstate 22021, not {e.sqlstate}: {e}")
        check(col_text in str(e) and "UTF-8" in str(e), f"{sql}: the message names the column: {e}")
        rows = e.results[0].rows if e.results else []
        check([bad] in rows, f"{sql}: the bad value stays raw bytes in e.results: {rows!r}")
        check(all("�" not in repr(v) for row in rows for v in row),
              f"{sql}: no U+FFFD in any value: {rows!r}")
    check(not conn._closed, f"{sql}: the connection stays open")
    r = await conn.query("SELECT 1")
    check(r.rows == [[1]], f"{sql}: the next query reads its own answer: {r.rows!r}")


async def t_each_type_raises(conn):
    await expect_22021(conn, "NVARCHAR", "column 1 (nv)", BAD_UTF8)
    await expect_22021(conn, "NCHAR", "column 1 (nc)", BAD_UTF8)
    # #1063 (docs/session-settings.md 9.11): JSON, JSONB and JSONPATH are
    # strict UTF-8 only with json_encoding "utf8"; the default "auto" reads
    # such bytes as LATIN9 (test/json_encoding_1063_test.py). The unknown
    # type decodes through char_varchar_encoding: strict only with "utf8".
    conn._json_encoding = "utf8"
    await expect_22021(conn, "JSON", "column 1 (j)", BAD_JSON)
    await expect_22021(conn, "JSONB", "column 1 (jb)", BAD_JSON)
    await expect_22021(conn, "JSONPATH", "column 1 (jp)", BAD_UTF8)
    conn._json_encoding = "auto"
    r = await conn.query("JSON")
    check(r.rows[1] == [BAD_JSON.decode("iso8859-15")], f"JSON, auto: LATIN9, no error: {r.rows!r}")
    conn._char_varchar_encoding = "utf-8"
    try:
        r = await conn.query("UNKNOWN")
        check(False, f"unknown type, utf8: invalid UTF-8 must raise, got {r.rows!r}")
    except SmartWireError as e:
        check(e.sqlstate == "22021" and "column 1 (u)" in str(e)
              and [BAD_UTF8] in e.results[0].rows, f"unknown type, utf8: 22021, raw bytes: {e}")
    conn._char_varchar_encoding = "iso8859-15"
    r = await conn.query("UNKNOWN")
    check(r.rows[1] == [BAD_UTF8.decode("iso8859-15")], f"unknown type, LATIN9: {r.rows!r}")


async def t_text_row_raises(conn):
    # Before the fix: a raw UnicodeDecodeError mid-answer closed the connection.
    await expect_22021(conn, "TEXTROW", "column 1 (t)", BAD_UTF8)


async def t_valid_unchanged(conn):
    r = await conn.query("GOODN")
    check(r.rows == [[g] for g in GOOD], f"valid NVARCHAR reads unchanged: {r.rows!r}")
    r = await conn.query("GOODTEXT")
    check(r.rows == [[g] for g in GOOD], f"valid text rows read unchanged: {r.rows!r}")
    # NCHAR keeps its padding to the declared size; JSON stays text.
    d = sa._Dbos(struct.pack(">9i", 0, 0, 0, 0, 0, 0, 2, 0, 1)
                 + struct.pack(">9i", sa._T_NCHAR, 6, 0, 0, 0, 0, 0, 0, 0), False)
    rec = b"\0\0" + struct.pack("<H", len("żé".encode()) + 2) + "żé".encode()
    v = d.decode(struct.pack(">i", len(rec)) + rec, 1)[0]
    check(v == "żé    " and d.utf8_error is None, f"NCHAR pads to 6 characters: {v!r}")


async def t_transaction_not_failed(conn):
    await conn.begin()
    try:
        await conn.query("NVARCHAR")
        check(False, "must raise")
    except SmartWireError as e:
        check(e.sqlstate == "22021", f"22021 in the transaction: {e.sqlstate}")
    check(conn.in_transaction, "the transaction stays open")
    check(not conn.transaction_failed, "a client-side decode error does not fail the transaction")
    r = await conn.query("SELECT 1")
    check(r.rows == [[1]], f"the next statement in the transaction works: {r.rows!r}")
    await conn.commit()
    check(not conn.in_transaction, "COMMIT works after the 22021")


async def t_stream_raises_when_fetched(conn):
    got = []
    try:
        async for row in conn.stream("NVARCHAR"):
            got.append(row)
        check(False, "a stream that reaches the bad value must raise")
    except SmartWireError as e:
        check(e.sqlstate == "22021", f"stream 22021: {e.sqlstate}")
    check(got == [[GOOD[0]]], f"no row at or after the bad value: {got!r}")
    r = await conn.query("SELECT 1")
    check(r.rows == [[1]], f"the connection is free after the stream: {r.rows!r}")


async def t_stream_early_close_no_raise(conn):
    # The caller closes after one row; the bad row is never fetched.
    async with conn.stream("LATEBAD", fetch_size=1) as rows:
        async for row in rows:
            check(row == ["r0"], f"the first row: {row!r}")
            break
    check(not conn._closed, "the early close keeps the connection")
    r = await conn.query("SELECT 1")
    check(r.rows == [[1]], f"the next query works after the early close: {r.rows!r}")
    # A plain async for with a break (the stream is dropped and drains).
    async for row in conn.stream("LATEBAD", fetch_size=1):
        break
    r = await conn.query("SELECT 1")
    check(r.rows == [[1]], f"the next query works after a dropped stream: {r.rows!r}")


async def amain():
    await with_conn(t_each_type_raises)
    await with_conn(t_text_row_raises)
    await with_conn(t_valid_unchanged)
    await with_conn(t_transaction_not_failed)
    await with_conn(t_stream_raises_when_fetched)
    await with_conn(t_stream_early_close_no_raise)


def main():
    asyncio.run(amain())
    print(f"all ok ({checks} checks)")


main()
