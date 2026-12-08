#!/usr/bin/env python3
"""Live proof of issues #246 (commit outcome) and #233 (connect cleanup).

Short statements only. A local TCP proxy between the driver and the
appliance cuts the link during COMMIT: it forwards COMMIT, waits until the
server's answer has arrived (the server is idle again, so no statement
runs when the proxy closes the server side, rule #188), and never relays
the answer. The driver must report "outcome unknown" (08007), and a new
connection shows that the server committed.

The ROLLBACK-tag check of #246 has no live proof: NPS answers the COMMIT
of a failed transaction with the tag COMMIT (issue #243 comment).

  SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_USER=u SMARTWIRE_TEST_PASSWORD=p \\
  [SMARTWIRE_TEST_DB=SWTEST] python3 test/commit_connect_246_233_e2e.py

It creates the table SW246_T and drops it at the end.
"""
import asyncio
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))
import smartwire_async as sw  # noqa: E402

TABLE = "SW246_T"
passed = failed = 0


def check(cond, msg):
    global passed, failed
    if cond:
        passed += 1
        print(f"  ok   {msg}")
    else:
        failed += 1
        print(f"  FAIL {msg}")


def fds():
    return len(os.listdir("/proc/self/fd"))


class CutProxy:
    """Forwards bytes both ways. When the client sends a message with
    COMMIT and `cut` is set, it forwards the message, reads the server's
    answer, drops it, and closes the client side."""

    def __init__(self, host, port):
        self.host, self.port, self.cut = host, port, False
        self.cut_done = False

    async def handle(self, cr, cw):
        sr, sw_ = await asyncio.open_connection(self.host, self.port)
        dropping = asyncio.Event()

        async def up():
            try:
                while True:
                    data = await cr.read(65536)
                    if not data:
                        break
                    if self.cut and b"COMMIT" in data.upper() and data.startswith(b"P\xff\xff\xff\xff"):
                        dropping.set()
                        sw_.write(data)
                        await sw_.drain()
                        await asyncio.sleep(1.0)   # the server answers and is idle
                        self.cut_done = True
                        cw.close()
                        break
                    sw_.write(data)
                    await sw_.drain()
            except ConnectionError:
                pass

        async def down():
            try:
                while True:
                    data = await sr.read(65536)
                    if not data:
                        break
                    if dropping.is_set():
                        continue                  # the answer to COMMIT is lost
                    cw.write(data)
                    await cw.drain()
            except ConnectionError:
                pass

        t_up = asyncio.ensure_future(up())
        t_down = asyncio.ensure_future(down())
        await t_up
        await asyncio.sleep(0.2)
        sw_.close()                               # the server is idle here
        t_down.cancel()
        cw.close()


async def expect(coro, sqlstate, what):
    try:
        await coro
    except sw.SmartWireError as e:
        check(e.sqlstate == sqlstate, f"{what}: sqlstate {e.sqlstate!r} ({e})")
        return e
    except Exception as e:
        check(False, f"{what}: {e!r}")
        return e
    check(False, f"{what}: returned success")


async def count(c):
    return int((await c.query(f"SELECT COUNT(*) FROM {TABLE}")).rows[0][0])


async def run(host, user, pwd, db):
    def conn(**kw):
        return sw.connect(host=host, database=db, user=user, password=pwd, **kw)

    c = await conn()
    try:
        await c.query(f"CREATE TABLE {TABLE} (ID INTEGER)")
        # 1. a normal commit, API and text
        await c.begin()
        await c.query(f"INSERT INTO {TABLE} VALUES (1)")
        await c.commit()
        await c.query("BEGIN")
        await c.query(f"INSERT INTO {TABLE} VALUES (2)")
        r = await c.query("COMMIT WORK")
        check(r.command_tag == "COMMIT" and await count(c) == 2, "commit() and COMMIT WORK commit")
        # 2. a failed transaction: commit() and text COMMIT give 40000
        await c.begin()
        await c.query(f"INSERT INTO {TABLE} VALUES (3)")
        try:
            await c.query("SELECT 1/0")
        except sw.SmartWireError:
            pass
        await expect(c.commit(), "40000", "commit() of a failed transaction")
        await c.query("BEGIN")
        await c.query(f"INSERT INTO {TABLE} VALUES (4)")
        try:
            await c.query("SELECT 1/0")
        except sw.SmartWireError:
            pass
        await expect(c.query("COMMIT"), "40000", "text COMMIT of a failed transaction")
        check(await count(c) == 2, "the failed transactions are not committed")

        # 3. #246: the link is lost during COMMIT
        proxy = CutProxy(host, 5480)
        srv = await asyncio.start_server(proxy.handle, "127.0.0.1", 0)
        pport = srv.sockets[0].getsockname()[1]
        try:
            p = await sw.connect(host="127.0.0.1", port=pport, database=db, user=user,
                                 password=pwd, security_level=1)
            await p.begin()
            await p.query(f"INSERT INTO {TABLE} VALUES (5)")
            proxy.cut = True
            e = await expect(p.commit(), "08007", "commit() with a lost link")
            check(isinstance(e, sw.CommitOutcomeUnknownError), "CommitOutcomeUnknownError")
            check(proxy.cut_done, "the proxy cut the link after the server answered")
            await p.close()
            check(await count(c) == 3, "the server committed: 'rolled back' would be false")
            # The same for COMMIT as SQL text.
            proxy.cut = False
            p = await sw.connect(host="127.0.0.1", port=pport, database=db, user=user,
                                 password=pwd, security_level=1)
            await p.query("BEGIN")
            await p.query(f"INSERT INTO {TABLE} VALUES (6)")
            proxy.cut = True
            await expect(p.query("COMMIT"), "08007", "text COMMIT with a lost link")
            await p.close()
            check(await count(c) == 4, "the server committed the text COMMIT")
        finally:
            srv.close()
            await srv.wait_closed()

        # 4. #233: invalid security_level and failed connects leak nothing
        await asyncio.sleep(0.5)          # the proxy sockets above close first
        base = fds()
        for bad in (9, -1, "2", True):
            await expect(conn(security_level=bad), None, f"security_level={bad!r} refused")
        cancelled = 0
        for i in range(12):
            delay = 0.001 + i * 0.002     # cancels at points along the handshake
            try:
                ok = await asyncio.wait_for(conn(), delay)
                await ok.close()          # it finished first: close it, no leak
            except asyncio.TimeoutError:
                cancelled += 1
        await asyncio.sleep(1.5)          # a bootstrap drain may still close
        check(cancelled >= 3, f"{cancelled} of 12 connects cancelled during the login")
        await expect(sw.connect(host=host, database="SW246_NO_SUCH_DB", user=user, password=pwd),
                     None, "connect() to a missing database fails")
        await expect(sw.connect(host=host, database=db, user=user, password="wrong-password"),
                     None, "connect() with a wrong password fails")
        await asyncio.sleep(0.5)
        check(fds() <= base, f"no socket leaked by failed connects ({base} -> {fds()})")
    finally:
        try:
            await c.query(f"DROP TABLE {TABLE}")
        except sw.SmartWireError as e:
            print(f"  note: drop failed: {e}")
        await c.close()


async def main():
    hosts = [h for h in os.environ["SMARTWIRE_TEST_HOSTS"].split(",") if h]
    user = os.environ["SMARTWIRE_TEST_USER"]
    pwd = os.environ["SMARTWIRE_TEST_PASSWORD"]
    db = os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")
    for i, h in enumerate(hosts, 1):
        print(f"host {i}:")
        await run(h, user, pwd, db)
    print(f"commit_connect_246_233_e2e: {passed} passed, {failed} failed")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    asyncio.run(main())
