"""Offline: python-async announces its client version after login (#1024).

NPS 11.2 refuses JSON, JSONB and JSONPATH values to a session with no or an
old CLIENT_VERSION ("Client does not support JSON datatype"). Owner decision
(2026-12-11): every driver sends SET CLIENT_VERSION = 'Release 12.0.5.0' as
its first session statement after login, as the Go driver does. The rules:
  - the first statement after login is that SET, before the bootstrap SETs;
  - the value is the one of the Go driver (driver-src/version.go);
  - a failed SET fails connect(), and the driver closes the socket.

A fake server runs the login handshake (version 6, cleartext, auth OK) and
records each statement. No appliance needed.
Run: python3 test/client_version_1024_test.py
"""
import asyncio
import os
import re
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
os.environ["SMARTWIRE_SESSION_MACHINE_FILE"] = ""
os.environ["SMARTWIRE_SESSION_USER_FILE"] = ""
import smartwire_async as sa  # noqa: E402
from smartwire_async import SmartWireError  # noqa: E402

checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


def frame(ch, body):
    return ch.encode() + b"\xff\xff\xff\xff" + struct.pack(">i", len(body)) + body


class FakeLogin:
    """The 8 handshake messages get 'N' (7 times), then auth OK and 'Z'.
    Then each statement gets a SET tag, or an error when it has FAILME."""

    def __init__(self, fail=None):
        self.sql = []
        self.eof = asyncio.Event()
        self.fail = fail

    async def serve(self, reader, writer):
        try:
            for k in range(8):
                n = struct.unpack(">i", await reader.readexactly(4))[0]
                await reader.readexactly(n - 4)
                writer.write(b"N" if k < 7 else b"R" + struct.pack(">i", 0) + b"Z" + b"\0" * 8)
                await writer.drain()
            await reader.readexactly(5)
            while True:
                sql = (await reader.readuntil(b"\0"))[:-1].decode()
                self.sql.append(sql)
                if self.fail and self.fail in sql:
                    out = frame("E", b"ERROR:  refused (test)\n\0")
                else:
                    out = frame("C", b"SET VARIABLE\0")
                writer.write(out + frame("Z", b""))
                await writer.drain()
                await reader.readexactly(5)
        except (asyncio.IncompleteReadError, ConnectionError):
            self.eof.set()
        finally:
            writer.close()


async def run(fake, **kw):
    server = await asyncio.start_server(fake.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    try:
        return await asyncio.wait_for(
            sa.connect(host="127.0.0.1", port=port, database="d", user="u", password="p", **kw),
            10), server
    except BaseException:
        server.close()
        raise


def go_version():
    path = os.path.join(HERE, "..", "..", "smartwire-go", "driver-src", "version.go")
    with open(path) as f:
        m = re.search(r'smartwire_client_version\s*=\s*"([^"]+)"', f.read())
    check(m is not None, f"the Go constant is in {path}")
    return m.group(1)


async def t_first_statement():
    fake = FakeLogin()
    conn, server = await run(fake, session={"client_application_name": "etl"})
    try:
        check(fake.sql[:3] == ["SET CLIENT_VERSION = 'Release 12.0.5.0'",
                               "set nz_encoding to 'utf8'", "set DateStyle to 'ISO'"],
              f"SET CLIENT_VERSION is the first statement after login: {fake.sql}")
        check(fake.sql[3:] == ["SET CLIENT_APPLICATION_NAME TO 'etl'"],
              f"the session settings come after the bootstrap: {fake.sql}")
        check(sa._CLIENT_VERSION == go_version(),
              f"the same value as the Go driver: {sa._CLIENT_VERSION} {go_version()}")
    finally:
        await conn.close()
        server.close()
    print("  ok t_first_statement")


async def t_failed_set_closes():
    fake = FakeLogin(fail="CLIENT_VERSION")
    try:
        conn, server = await run(fake)
        await conn.close()
        server.close()
        check(False, "a failed SET CLIENT_VERSION must fail connect()")
    except SmartWireError as e:
        check("refused (test)" in str(e), f"the server text: {e}")
    await asyncio.wait_for(fake.eof.wait(), 5)
    check(fake.sql == ["SET CLIENT_VERSION = 'Release 12.0.5.0'"],
          f"nothing more was sent; the socket is closed: {fake.sql}")
    print("  ok t_failed_set_closes")


async def amain():
    await t_first_statement()
    await t_failed_set_closes()


def main():
    asyncio.run(amain())
    print(f"all ok ({checks} checks)")


main()
