"""Offline: the char_varchar_encoding connect option (issue #945, part 3).

The option selects how the driver decodes the bytes of CHAR, VARCHAR and
VARFIXEDCHAR values: latin9 (the default), latin1 or utf8. NCHAR and
NVARCHAR stay UTF-8; JSON follows json_encoding (#1063). The rules:
  - every spelling that smartwire-python accepts for the three encodings
    works, in any case;
  - an unknown value raises SmartWireError before any network I/O;
  - with utf8, bytes that are not valid UTF-8 raise SmartWireError
    (sqlstate 22021) after the end of the answer; the value never reads
    as NULL, an empty string or a replacement character, and the
    connection stays usable;
  - a stream gives no row at or after the bad value and raises.

A fake server sends real 'T', 'X' and 'Y' frames. No appliance needed.
Run: python3 test/char_encoding_945_test.py
"""
import asyncio
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402
from smartwire_async import Connection, SmartWireError  # noqa: E402

checks = 0

TEXT = "€uro Š ž œ Ÿ"        # '€uro Š ž œ Ÿ'
LATIN9_BYTES = TEXT.encode("iso8859-15")              # b'\xa4uro \xa6 \xb8 \xbd \xbe'
AS_LATIN1 = "¤uro ¦ ¸ ½ ¾"   # '¤uro ¦ ¸ ½ ¾'
BAD_UTF8 = b"ok \xff\xfe end"


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


# ---- the real _Dbos decoder on one in-memory record ----------------------

def decode(ftype, raw, encoding, fsize=None):
    """One field through _Dbos.decode. Returns (value, char_error)."""
    fixed = ftype == sa._T_CHAR
    hdr = struct.pack(">9i", 0, 0, 0, 0, 0, 0, 2 + (len(raw) if fixed else 0), 0, 1)
    fld = struct.pack(">9i", ftype, fsize if fsize is not None else len(raw), 0,
                      2 if fixed else 0, 0, 0, 0, 1 if fixed else 0, 0)
    d = sa._Dbos(hdr + fld, False, encoding)
    if fixed:
        rec = b"\0\0" + raw
    else:
        rec = b"\0\0" + struct.pack("<H", len(raw) + 2) + raw
    return d.decode(struct.pack(">i", len(rec)) + rec, 1)[0], d.char_error


def t_option_values():
    for spelling, codec in [("latin9", "iso8859-15"), ("latin-9", "iso8859-15"),
                            ("iso-8859-15", "iso8859-15"), ("LATIN9", "iso8859-15"),
                            ("ISO-8859-15", "iso8859-15"),
                            ("latin1", "iso8859-1"), ("latin", "iso8859-1"),
                            ("iso-8859-1", "iso8859-1"), ("Latin1", "iso8859-1"),
                            ("utf8", "utf-8"), ("utf-8", "utf-8"), ("UTF8", "utf-8"),
                            ("UTF-8", "utf-8")]:
        got = sa._check_char_encoding(spelling)
        check(got == codec, f"{spelling!r} gives {codec}: {got!r}")
    for bad in ["cp1252", "latin2", "utf16", "ascii", "nosuch", "", " ", None, 8, b"utf8", True]:
        try:
            sa._check_char_encoding(bad)
            check(False, f"{bad!r} must raise")
        except SmartWireError as e:
            check("char_varchar_encoding" in str(e) and "no connection was opened" in str(e),
                  f"clear error for {bad!r}: {e}")
    print("  ok t_option_values")


def t_decode_each_value():
    for t in (sa._T_CHAR, sa._T_VARCHAR, sa._T_VARFIXEDCHAR):
        v, err = decode(t, LATIN9_BYTES, "iso8859-15")
        check(v == TEXT and err is None, f"type {t} latin9: {v!r}")
        v, err = decode(t, LATIN9_BYTES, "iso8859-1")
        check(v == AS_LATIN1 and err is None, f"type {t} latin1: {v!r}")
        # The field size counts characters: VARFIXEDCHAR pads to it.
        v, err = decode(t, TEXT.encode("utf-8"), "utf-8",
                        fsize=len(TEXT) if t == sa._T_VARFIXEDCHAR else None)
        check(v == TEXT and err is None, f"type {t} utf8: {v!r}")
    # VARFIXEDCHAR pads to the declared size.
    v, _ = decode(sa._T_VARFIXEDCHAR, b"ab", "utf-8", fsize=5)
    check(v == "ab   ", f"VARFIXEDCHAR pads: {v!r}")
    # NCHAR and NVARCHAR stay UTF-8 whatever the option says.
    v, err = decode(sa._T_NVARCHAR, TEXT.encode("utf-8"), "iso8859-1")
    check(v == TEXT and err is None, f"NVARCHAR stays UTF-8 under latin1: {v!r}")
    print("  ok t_decode_each_value")


def t_decode_invalid_utf8():
    for t in (sa._T_CHAR, sa._T_VARCHAR, sa._T_VARFIXEDCHAR):
        v, err = decode(t, BAD_UTF8, "utf-8")
        check(err is not None and err[0] == 0, f"type {t}: the error is recorded: {err!r}")
        check(v == BAD_UTF8, f"type {t}: the row keeps the raw bytes, never text: {v!r}")
        check(v not in (None, "") and "�" not in repr(v), f"type {t}: no NULL/empty/U+FFFD")
    # The same bytes are valid LATIN9 and LATIN1: no error there.
    v, err = decode(sa._T_VARCHAR, BAD_UTF8, "iso8859-15")
    check(err is None and v == BAD_UTF8.decode("iso8859-15"), f"latin9 decodes every byte: {v!r}")
    print("  ok t_decode_invalid_utf8")


# ---- the query loop against a fake server --------------------------------

def frame(ch, body):
    return ch.encode() + b"\xff\xff\xff\xff" + struct.pack(">i", len(body)) + body


DESC = frame("T", struct.pack(">h", 1) + b"v\0" + struct.pack(">ihib", 1043, -1, 24, 0))
XDESC = frame("X", struct.pack(">9i", 0, 0, 0, 0, 0, 0, 2, 0, 1)
              + struct.pack(">9i", sa._T_VARCHAR, 20, 0, 0, 0, 0, 0, 0, 0))


def yrow(raw):
    rec = b"\0\0" + struct.pack("<H", len(raw) + 2) + raw
    if len(rec) % 2:
        rec += b"\0"
    return frame("Y", struct.pack(">i", len(rec)) + rec)


def z():
    return frame("Z", b"")


async def serve(reader, writer):
    try:
        await reader.readexactly(5)
        while True:
            sql = (await reader.readuntil(b"\0"))[:-1].decode()
            if sql == "BAD":       # good row, bad row, good row
                writer.write(DESC + XDESC + yrow(b"first") + yrow(BAD_UTF8) + yrow(b"last")
                             + frame("C", b"SELECT\0") + z())
            elif sql == "LATIN9":
                writer.write(DESC + XDESC + yrow(LATIN9_BYTES) + frame("C", b"SELECT\0") + z())
            else:
                writer.write(DESC + XDESC + yrow(TEXT.encode("utf-8"))
                             + frame("C", b"SELECT\0") + z())
            await writer.drain()
            await reader.readexactly(5)
    except (asyncio.IncompleteReadError, ConnectionError):
        pass
    finally:
        writer.close()


async def with_conn(fn, encoding=None):
    server = await asyncio.start_server(serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, "127.0.0.1", "testdb", "u")
    conn.port = port
    if encoding is not None:
        conn._char_varchar_encoding = encoding
    try:
        await asyncio.wait_for(fn(conn), 30)
    finally:
        await conn.close()
        server.close()
    print(f"  ok {fn.__name__} ({encoding or 'default'})")


async def t_default_is_latin9(conn):
    check(conn._char_varchar_encoding == "iso8859-15", "the Connection default is latin9")
    r = await conn.query("LATIN9")
    check(r.rows == [[TEXT]], f"latin9 by default: {r.rows!r}")


async def t_utf8_query(conn):
    r = await conn.query("UTF8")
    check(r.rows == [[TEXT]], f"utf8 decodes UTF-8 bytes: {r.rows!r}")


async def t_latin1_query(conn):
    r = await conn.query("LATIN9")
    check(r.rows == [[AS_LATIN1]], f"latin1 shows the LATIN1 form: {r.rows!r}")


async def t_invalid_utf8_raises(conn):
    try:
        r = await conn.query("BAD")
        check(False, f"invalid UTF-8 must raise, got {r.rows!r}")
    except SmartWireError as e:
        check(e.sqlstate == "22021", f"sqlstate 22021: {e.sqlstate}")
        check("column 1 (v)" in str(e) and "utf-8" in str(e)
              and "char_varchar_encoding" in str(e), f"the message names the column: {e}")
        rows = e.results[0].rows if e.results else []
        check(rows[1] == [BAD_UTF8], f"the bad value stays raw bytes in e.results: {rows!r}")
    check(not conn._closed, "the connection stays open")
    r = await conn.query("UTF8")
    check(r.rows == [[TEXT]], f"the next query reads its own answer: {r.rows!r}")


async def t_invalid_utf8_stream(conn):
    got = []
    try:
        async for row in conn.stream("BAD"):
            got.append(row)
        check(False, "a stream with invalid UTF-8 must raise")
    except SmartWireError as e:
        check(e.sqlstate == "22021", f"stream sqlstate 22021: {e.sqlstate}")
    check(got == [["first"]], f"no row at or after the bad value: {got!r}")
    r = await conn.query("UTF8")
    check(r.rows == [[TEXT]], f"the connection is free after the stream: {r.rows!r}")


async def t_connect_refuses_unknown():
    """An unknown value raises before any TCP connection."""
    accepted = []

    async def note(reader, writer):
        accepted.append(1)
        writer.close()

    server = await asyncio.start_server(note, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    try:
        for bad in ("cp1252", "", None, 1):
            try:
                await sa.connect(host="127.0.0.1", port=port, database="d", user="u",
                                 password="p", char_varchar_encoding=bad)
                check(False, f"connect with {bad!r} must raise")
            except SmartWireError as e:
                check("char_varchar_encoding" in str(e), f"clear connect error: {e}")
        await asyncio.sleep(0.05)
        check(accepted == [], f"no TCP connection was made: {accepted}")
    finally:
        server.close()
    print("  ok t_connect_refuses_unknown")


async def t_connect_keeps_value():
    """connect() hands the checked codec to the Connection; latin9 by default."""
    async def idle(reader, writer):
        await asyncio.sleep(0.2)
        writer.close()

    async def no_login(c, reader, writer, **kw):
        return None

    real_login = sa._login
    sa._login = no_login
    server = await asyncio.start_server(idle, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    try:
        for kwargs, codec in [({}, "iso8859-15"), ({"char_varchar_encoding": "UTF-8"}, "utf-8"),
                              ({"char_varchar_encoding": "latin"}, "iso8859-1")]:
            c = await sa.connect(host="127.0.0.1", port=port, database="d", user="u",
                                 password="p", **kwargs)
            check(c._char_varchar_encoding == codec, f"{kwargs} gives {codec}: "
                                                     f"{c._char_varchar_encoding}")
            c._w.close()
    finally:
        sa._login = real_login
        server.close()
    print("  ok t_connect_keeps_value")


async def amain():
    await with_conn(t_default_is_latin9)
    await with_conn(t_utf8_query, "utf-8")
    await with_conn(t_latin1_query, "iso8859-1")
    await with_conn(t_invalid_utf8_raises, "utf-8")
    await with_conn(t_invalid_utf8_stream, "utf-8")
    await t_connect_refuses_unknown()
    await t_connect_keeps_value()


def main():
    t_option_values()
    t_decode_each_value()
    t_decode_invalid_utf8()
    asyncio.run(amain())
    print(f"all ok ({checks} checks)")


main()
