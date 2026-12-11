"""Offline: the pool never reuses a session that a statement changed.

Rule (the same as the .NET driver): a pooled connection that ran SET, ALTER
SESSION, CALL, EXEC, EXECUTE, CREATE TEMP TABLE, SELECT ... INTO TEMP or any
statement that the driver does not know is closed at release(), not given
to the next caller. The list is an allowlist and fails closed: a statement
is clean only when the driver knows that it cannot change the session. A
false "changed" costs one new connection. A false "clean" gives the next
caller a changed session and wrong data with no error.

Before the fix, release() kept such a connection: the next caller got the
schema, the settings and the temporary tables of the caller before.

A fake server answers; _login is replaced (the fake has no handshake).
Run: python3 test/pool_session_dirty_test.py
"""
import asyncio
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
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


class FakeNps:
    def __init__(self):
        self.accepted = 0

    async def serve(self, reader, writer):
        self.accepted += 1
        try:
            await reader.readexactly(5)
            while True:
                sql = (await reader.readuntil(b"\0"))[:-1].decode()
                head = (sql.split() or ["X"])[0].upper()
                if head == "SELECT" and "INTO" not in sql.upper():
                    v = sql.split()[-1]
                    v = (v if v.isdigit() else "0").encode()
                    out = (frame("T", struct.pack(">h", 1) + b"x\0" + struct.pack(">ihib", 23, 4, -1, 0))
                           + frame("D", b"\x80" + struct.pack(">i", len(v) + 4) + v)
                           + frame("C", b"SELECT\0"))
                else:
                    out = frame("C", head.encode() + b"\0")
                writer.write(out + frame("Z", b""))
                await writer.drain()
                await reader.readexactly(5)
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            writer.close()


async def no_login(c, reader, writer, **kw):
    c._backend_key = (1, 2)


CHANGES = [
    "SET SCHEMA other", "set search_path = a", "RESET ALL", "ALTER SESSION SET PRIORITY TO HIGH",
    "CALL my_proc()", "EXEC my_proc()", "EXECUTE my_proc()", "EXECUTE PROCEDURE my_proc()",
    "CREATE TEMP TABLE t (a INT)", "CREATE TEMPORARY TABLE t (a INT)", "create  temp table t as select 1",
    "CREATE GLOBAL TEMPORARY TABLE t (a INT)", "CREATE LOCAL TEMP TABLE t (a INT)",
    "SELECT a INTO TEMP t FROM s", "SELECT a INTO TEMPORARY TABLE t FROM s",
    "WITH c AS (SELECT 1) SELECT * INTO TEMP t FROM c",
    "/* note */ SET SCHEMA other", "-- note\nSET SCHEMA other",
    "SELECT 1; SET SCHEMA other", "INSERT INTO t VALUES (1);\n  CALL p()",
    "VACUUM", "LOCK TABLE t IN EXCLUSIVE MODE", "NEWWORD x",      # not known: a change
    "CREATE", "ALTER",                                             # no second word: not understood
    "SELECT 'a",                                                   # cannot be split: a change
]
CLEAN = [
    "SELECT 1", "select a from t where b = 'SET x; CALL p()'", "SELECT \"SET\" FROM t -- CALL p()",
    "WITH c AS (SELECT 1) SELECT * FROM c", "INSERT INTO t VALUES (1)", "INSERT INTO temp VALUES (1)",
    "UPDATE t SET a = 1", "DELETE FROM t", "TRUNCATE TABLE t", "BEGIN", "COMMIT", "ROLLBACK",
    "CREATE TABLE t (a INT)", "CREATE TABLE t AS SELECT 1", "CREATE VIEW v AS SELECT 1",
    "CREATE EXTERNAL TABLE 'f' USING (REMOTESOURCE 'x') AS SELECT 1", "ALTER TABLE t ADD COLUMN b INT",
    "DROP TABLE t", "GRANT SELECT ON t TO u", "COMMENT ON TABLE t IS 'SET'", "GENERATE STATISTICS ON t",
    "GROOM TABLE t", "EXPLAIN SELECT 1", "SHOW SCHEMA", "SELECT 1; SELECT 2;", "", "  -- only a comment",
    "INSERT INTO t SELECT a FROM s", "SELECT into_temp FROM t",
]


def t_the_rule():
    for sql in CHANGES:
        check(sa._changes_session(sql), f"a session change: {sql!r}")
    for sql in CLEAN:
        check(not sa._changes_session(sql), f"no session change: {sql!r}")
    print("  ok t_the_rule")


async def with_pool(fn):
    nps = FakeNps()
    server = await asyncio.start_server(nps.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    real = sa._login
    sa._login = no_login
    try:
        async with sa.create_pool(host="127.0.0.1", port=port, database="d", user="u", password="p",
                                  min_size=1, max_size=2) as pool:
            await asyncio.wait_for(fn(nps, pool), 30)
    finally:
        sa._login = real
        server.close()
    print(f"  ok {fn.__name__}")


async def t_clean_session_is_reused(nps, pool):
    async with pool.acquire() as c1:
        check(not c1._session_dirty, "a new pooled connection is clean (the connect statements do not count)")
        await c1.query("SELECT 1")
        await c1.execute("INSERT INTO t VALUES (1)")
        async with c1.transaction():
            await c1.execute("UPDATE t SET a = 2")
    async with pool.acquire() as c2:
        check(c2 is c1 and nps.accepted == 1, "a clean connection is reused")


async def t_changed_session_is_closed(nps, pool):
    for sql in ("SET SCHEMA other", "CREATE TEMP TABLE t (a INT)", "CALL p()", "SELECT 1; SET SCHEMA x"):
        before = nps.accepted
        async with pool.acquire() as c1:
            await c1.query_all(sql)
            check(c1._session_dirty, f"{sql!r} marks the session as changed")
        await asyncio.sleep(0.05)
        check(c1._closed and pool.size == 0, f"{sql!r}: release() closes the connection: size {pool.size}")
        async with pool.acquire() as c2:
            check(c2 is not c1 and nps.accepted == before + 1, f"{sql!r}: the next caller gets a new session")
            check((await c2.query("SELECT 7")).rows == [[7]], "the new connection works")
    # The same through the other statement paths.
    async with pool.acquire() as c1:
        await c1.query_params("SET SCHEMA ?", ["x"])
    check(c1._session_dirty, "query_params() is checked too")
    async with pool.acquire() as c1:
        async with c1.stream("CALL p()") as st:
            async for _ in st:
                pass
    check(c1._session_dirty, "stream() is checked too")
    async with pool.acquire() as c1:
        await c1.executemany("EXEC p(?)", [[1], [2]])
    check(c1._session_dirty, "executemany() is checked too")


async def t_mark_session_dirty(nps, pool):
    async with pool.acquire() as c1:
        await c1.query("SELECT 1")      # stands for SELECT my_proc(): the driver cannot see it
        c1.mark_session_dirty()
    await asyncio.sleep(0.05)
    check(c1._closed, "mark_session_dirty(): release() closes the connection")
    async with pool.acquire() as c2:
        check(c2 is not c1, "the next caller gets a new session")
    try:
        c1.mark_session_dirty()
        check(False, "mark_session_dirty() on a closed connection must raise")
    except SmartWireError as e:
        check("closed" in str(e), str(e))


async def amain():
    t_the_rule()
    for fn in (t_clean_session_is_reused, t_changed_session_is_closed, t_mark_session_dirty):
        await with_pool(fn)


def main():
    asyncio.run(amain())
    print(f"pool_session_dirty_test: {checks} checks passed")


if __name__ == "__main__":
    main()
