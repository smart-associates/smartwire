"""Regression tests for issue #817: a server error has a SQLSTATE.

NPS sends an error as text only. The sync Python driver maps the text to a
SQLSTATE with error-rules.json (#337). smartwire_async must do the same:
`e.sqlstate`, `e.sqlstate_source` ("rule") and `e.rule` (the rule_order).
The server text stays unchanged. A text that no rule matches gives None.
The rules file must stay byte-equal to the sync driver's copy.

Run: python3 test/sqlstate_817_test.py
"""
import asyncio
import os
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))

import smartwire_async  # noqa: E402
from smartwire_async import Connection, SmartWireError  # noqa: E402

checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


def frame(ch, body):
    return ch.encode() + b"\xff\xff\xff\xff" + struct.pack(">i", len(body)) + body


ERRORS = {
    "MISSING": b"ERROR:  relation does not exist SWTEST.ADMIN.NO_SUCH_TAB_XYZ\n\0",
    "DIV": b"ERROR:  Divide by 0\n\0",
    "ODD": b"ERROR:  something no rule knows\n\0",
}


async def serve(reader, writer):
    try:
        await reader.readexactly(5)
        while True:
            sql = (await reader.readuntil(b"\0"))[:-1].decode()
            if sql in ERRORS:
                writer.write(frame("E", ERRORS[sql]) + frame("Z", b""))
            else:
                writer.write(frame("C", b"SELECT\0") + frame("Z", b""))
            await writer.drain()
            await reader.readexactly(5)
    except (asyncio.IncompleteReadError, ConnectionError):
        pass
    finally:
        writer.close()


async def error_of(conn, sql):
    try:
        await conn.query(sql)
    except SmartWireError as e:
        return e
    check(False, f"{sql}: an error must be raised")


async def main():
    server = await asyncio.start_server(serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    r, w = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(r, w, "fake", "SWTEST", "u")
    try:
        e = await error_of(conn, "MISSING")
        check(e.sqlstate == "42P01", f"missing table gives 42P01: {e.sqlstate!r}")
        check(e.sqlstate_source == "rule", f"sqlstate_source: {e.sqlstate_source!r}")
        check(isinstance(e.rule, int), f"rule is the rule_order: {e.rule!r}")
        check(str(e) == "ERROR:  relation does not exist SWTEST.ADMIN.NO_SUCH_TAB_XYZ",
              f"the server text stays unchanged: {str(e)!r}")
        e = await error_of(conn, "DIV")
        check(e.sqlstate == "22012", f"divide by 0 gives 22012: {e.sqlstate!r}")
        e = await error_of(conn, "ODD")
        check((e.sqlstate, e.sqlstate_source, e.rule) == (None, None, None),
              f"no match gives None: {(e.sqlstate, e.sqlstate_source, e.rule)}")
        r2 = await conn.query("SELECT 1")
        check(r2.command_tag == "SELECT", "the connection stays usable after the errors")
        # A rule added at run time changes the mapping (rules are data).
        smartwire_async.ERROR_RULES.insert(0, {"rule_order": 1, "is_active": True,
                                               "match": "no rule knows", "sqlstate": "XX999",
                                               "class": "ProgrammingError"})
        try:
            e = await error_of(conn, "ODD")
            check(e.sqlstate == "XX999" and e.rule == 1, f"a new row maps the text: {e.sqlstate}")
        finally:
            del smartwire_async.ERROR_RULES[0]
        # Driver errors keep their own sqlstate and have no rule.
        check(SmartWireError("x", sqlstate="25P02").sqlstate_source is None, "driver error: no source")
    finally:
        await conn.close()
        server.close()

    # Drift check: the packaged rules are a byte copy of the sync driver's.
    ours = os.path.join(HERE, "..", "smartwire_async", "error-rules.json")
    sync = os.path.join(HERE, "..", "..", "smartwire-python", "driver-src", "smartwire",
                        "error-rules.json")
    with open(ours, "rb") as a, open(sync, "rb") as b:
        check(a.read() == b.read(), "error-rules.json is byte-equal to the sync driver's copy")


if __name__ == "__main__":
    asyncio.run(main())
    print(f"sqlstate_817_test: {checks} checks passed")
