"""Offline: the small API items of CATALOG-AND-LOAD.md section 6 in smartwire_async.

  - conn.transaction(): refuses a nested block and an open or failed
    transaction, refuses commit(), rollback() and COMMIT or ROLLBACK as SQL
    text inside, raises TransactionRolledBackError when a statement of the
    block failed, and logs a failed ROLLBACK as a WARNING while the error
    of the block propagates. It gives the pooled connection itself.
  - connect(on_connect=callable): a callable (or an async function) that
    runs after the login and before connect() returns; checked before any
    I/O; a failure or an open transaction closes the connection.
  - Pool.stats(): size, idle, in_use, min_size, max_size, waits, timeouts,
    discarded, closed.
  - Connection.callproc(name, params): CALL name(?, ...) with bound values;
    the name is checked.
  - RowStream.rownumber: the index of the next row.
  - Result.command_tag is the status message of a statement (the async
    driver has no cursor object).

A fake server answers; _login is replaced (the fake has no handshake).
Run: python3 test/api_items_b1_test.py
"""
import asyncio
import logging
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
    """Answers a statement with its own first word as the tag. SELECT n gives
    one row n and ten rows for 'SELECT MANY'. A statement with FAILME is a
    server error. fail_rollback makes ROLLBACK a server error."""

    def __init__(self):
        self.sql = []
        self.accepted = 0
        self.closed = 0
        self.fail_rollback = False

    async def serve(self, reader, writer):
        self.accepted += 1
        try:
            await reader.readexactly(5)
            while True:
                sql = (await reader.readuntil(b"\0"))[:-1].decode()
                self.sql.append(sql)
                words = sql.replace(";", " ").split()
                head = (words[0] if words else "X").upper()
                if "FAILME" in sql or (head == "ROLLBACK" and self.fail_rollback):
                    out = frame("E", b"ERROR:  boom\n\0")
                elif head == "SELECT":
                    n = 10 if "MANY" in sql.upper() else 1
                    out = frame("T", struct.pack(">h", 1) + b"x\0" + struct.pack(">ihib", 23, 4, -1, 0))
                    for i in range(n):
                        v = str(i).encode() if n > 1 else (words[-1] if words[-1].isdigit() else "0").encode()
                        out += frame("D", b"\x80" + struct.pack(">i", len(v) + 4) + v)
                    out += frame("C", b"SELECT\0")
                else:
                    out = frame("C", head.encode() + b"\0")
                writer.write(out + frame("Z", b""))
                await writer.drain()
                await reader.readexactly(5)
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            self.closed += 1
            writer.close()


async def no_login(c, reader, writer, **kw):
    c._backend_key = (1, 2)


class Env:
    async def __aenter__(self):
        self.nps = FakeNps()
        self.server = await asyncio.start_server(self.nps.serve, "127.0.0.1", 0)
        self.port = self.server.sockets[0].getsockname()[1]
        self.real = sa._login
        sa._login = no_login
        return self

    async def __aexit__(self, *a):
        sa._login = self.real
        self.server.close()

    def kw(self, **more):
        return dict(host="127.0.0.1", port=self.port, database="d", user="u", password="p", **more)


async def raises(kind, awaitable, text, what):
    try:
        got = await awaitable
    except kind as e:
        check(text in str(e), f"{what}: the message has {text!r}: {e}")
        return e
    except Exception as e:
        check(False, f"{what}: raised {type(e).__name__}, not {kind.__name__}: {e}")
    check(False, f"{what}: no {kind.__name__}, got {got!r}")


async def t_transaction_commits_and_rolls_back():
    async with Env() as env:
        c = await sa.connect(**env.kw())
        async with c.transaction() as t:
            check(t is c, "transaction() gives the connection")
            await c.execute("INSERT INTO t VALUES (1)")
        check(env.nps.sql == ["BEGIN", "INSERT INTO t VALUES (1)", "COMMIT"], f"commit at the end: {env.nps.sql}")
        env.nps.sql.clear()
        try:
            async with c.transaction():
                await c.execute("INSERT INTO t VALUES (2)")
                raise KeyError("block")
        except KeyError:
            pass
        else:
            check(False, "the error of the block must propagate")
        check(env.nps.sql == ["BEGIN", "INSERT INTO t VALUES (2)", "ROLLBACK"], f"rollback on an error: {env.nps.sql}")
        check(not c.in_transaction, "no transaction is left")
        await c.close()


async def t_transaction_refuses_nested_and_open():
    async with Env() as env:
        c = await sa.connect(**env.kw())
        async with c.transaction():
            sent = len(env.nps.sql)
            await raises(SmartWireError, _enter(c), "nested conn.transaction()", "a nested block")
            check(len(env.nps.sql) == sent, "a nested block sends nothing")
            await c.execute("INSERT INTO t VALUES (1)")
        check(env.nps.sql[-1] == "COMMIT", "the outer block still commits")
        # A transaction that is open before the block: the end would commit its work too.
        await c.begin()
        env.nps.sql.clear()
        await raises(SmartWireError, _enter(c), "conn.transaction(): a transaction is already open", "an open transaction")
        check(env.nps.sql == [], "an open transaction: nothing sent")
        check(c.in_transaction, "the caller's transaction is untouched")
        await c.rollback()
        # A failed transaction too.
        await c.begin()
        await raises(SmartWireError, c.query("SELECT FAILME"), "boom", "a failed statement")
        check(c.transaction_failed, "the transaction is failed")
        await raises(SmartWireError, _enter(c), "conn.transaction(): a transaction is already open", "a failed transaction")
        await c.rollback()
        # After all that, a block works again.
        async with c.transaction():
            await c.execute("INSERT INTO t VALUES (3)")
        check(env.nps.sql[-1] == "COMMIT", "a new block works")
        await c.close()


# A real NZPLSQL procedure: its body has END; and the words COMMIT and
# ROLLBACK in a comment and in a literal.
PROC = ("CREATE OR REPLACE PROCEDURE p(INTEGER) RETURNS INTEGER EXECUTE AS CALLER"
        " LANGUAGE NZPLSQL AS\nBEGIN_PROC\nDECLARE\n  n ALIAS FOR $1;\nBEGIN\n"
        "  -- COMMIT; ROLLBACK\n  RAISE NOTICE 'commit; end';\n  RETURN n + 1;\nEND;\nEND_PROC")


def _enter(c):
    async def go():
        async with c.transaction():
            pass
    return go()


async def t_transaction_refuses_an_early_end():
    async with Env() as env:
        c = await sa.connect(**env.kw())
        async with c.transaction():
            sent = len(env.nps.sql)
            await raises(SmartWireError, c.commit(), "commit() inside conn.transaction()", "commit()")
            await raises(SmartWireError, c.rollback(), "rollback() inside conn.transaction()", "rollback()")
            for text in ("COMMIT", "rollback", "END", "ABORT", "COMMIT WORK", "SELECT 1; COMMIT",
                         "SELECT 1; /* x */ ROLLBACK", "SELECT 'a'; END"):
                await raises(SmartWireError, c.query_all(text), "COMMIT or ROLLBACK in the SQL text", repr(text))
            # Review B1 of PR #1112: only a procedure body is exempt, never the
            # whole text. A BEGIN_PROC word in a name, in a comment, in an
            # alias, or a COMMIT after the body still ends the block.
            for text in ("CREATE TABLE begin_proc_log(a int); COMMIT",
                         "CREATE TABLE t(a int); COMMIT -- begin_proc",
                         PROC + "; COMMIT",
                         PROC + ";\nROLLBACK",
                         "CREATE TABLE x AS SELECT 1 AS begin_proc; COMMIT; SELECT 1 AS end_proc",
                         "COMMIT; " + PROC,
                         PROC + "; COMMIT; SELECT 1 AS end_proc",
                         "CREATE PROCEDURE begin_proc(); COMMIT; SELECT 1 AS end_proc",
                         "CREATE PROCEDURE p() RETURNS INTEGER LANGUAGE NZPLSQL AS BEGIN_PROC"
                         " BEGIN RETURN 1; END; COMMIT"):
                await raises(SmartWireError, c.query_all(text), "COMMIT or ROLLBACK in the SQL text", repr(text))
            await raises(SmartWireError, c.execute("COMMIT"), "COMMIT or ROLLBACK in the SQL text", "execute")
            await raises(SmartWireError, c.query_params("COMMIT -- ?", []), "COMMIT or ROLLBACK", "query_params")
            check(len(env.nps.sql) == sent, f"a refused call sends nothing: {env.nps.sql[sent:]}")
            check(c.in_transaction, "the block's transaction is still open")
            # Text that only holds the words runs: a literal, a comment, a name, a nested comment.
            # A real procedure runs inside a block: its body has its own END
            # (and here COMMIT, ROLLBACK and an open quote in a comment),
            # and the server reads the body as raw text.
            ok_texts = ("SELECT 'commit'", "SELECT 1 /* rollback */", 'SELECT "end" FROM t',
                        "SELECT 1 /* a /* nested */ abort */", "SELECT 1 -- commit",
                        "CREATE PROCEDURE p() RETURNS INTEGER LANGUAGE NZPLSQL AS\nBEGIN_PROC\nBEGIN\nRETURN 1;\nEND;\nEND_PROC",
                        PROC, PROC + ";", PROC + "; SELECT 1",
                        "ALTER PROCEDURE p() RETURNS INTEGER AS begin_proc\nBEGIN\n  -- don't COMMIT here\n"
                        "  ROLLBACK;\nEND;\nend_proc")
            for text in ok_texts:
                await c.query_all(text)
            check(len(env.nps.sql) == sent + len(ok_texts),
                  "text with the words in a literal, a comment or a procedure body runs")
        check(env.nps.sql[-1] == "COMMIT", "the block still commits at its end")
        # Outside a block the same SQL text is the caller's own business.
        await c.query_all("COMMIT")
        await c.close()


async def t_transaction_failed_statement_never_commits():
    async with Env() as env:
        c = await sa.connect(**env.kw())
        try:
            async with c.transaction():
                try:
                    await c.query("SELECT FAILME")
                except SmartWireError:
                    pass                     # the block swallows the failure
        except sa.TransactionRolledBackError as e:
            check(e.sqlstate == "40000" and isinstance(e, SmartWireError), f"sqlstate 40000: {e.sqlstate}")
        else:
            check(False, "a failed transaction must raise TransactionRolledBackError at the end")
        check(env.nps.sql[-1] == "ROLLBACK" and "COMMIT" not in env.nps.sql, f"it rolled back: {env.nps.sql}")
        check(not c.in_transaction and not c.transaction_failed, "the connection is clean")
        await c.close()


async def t_transaction_failed_rollback_is_a_warning():
    async with Env() as env:
        c = await sa.connect(**env.kw())
        records = []

        class H(logging.Handler):
            def emit(self, r):
                records.append(r)
        h = H()
        logging.getLogger("smartwire_async").addHandler(h)
        try:
            env.nps.fail_rollback = True
            try:
                async with c.transaction():
                    await c.execute("INSERT INTO t VALUES (1)")
                    raise KeyError("the block error")
            except KeyError:
                check(True, "the error of the block propagates, not the error of the ROLLBACK")
            except SmartWireError as e:
                check(False, f"the ROLLBACK error replaced the error of the block: {e}")
            else:
                check(False, "no error")
        finally:
            logging.getLogger("smartwire_async").removeHandler(h)
        warn = [r for r in records if r.levelno >= logging.WARNING and "ROLLBACK" in r.getMessage()]
        check(len(warn) == 1, f"one WARNING for the failed ROLLBACK: {[r.getMessage() for r in records]}")
        await c.close()


async def t_transaction_pooled_gives_the_pooled_object():
    async with Env() as env:
        async with sa.create_pool(**env.kw(), min_size=1, max_size=1) as pool:
            async with pool.acquire() as c:
                async with c.transaction() as t:
                    check(t is c, "the pooled object")
                    await t.execute("INSERT INTO t VALUES (1)")
            async with pool.acquire() as c2:
                check(c2 is c, "the connection is reused: a clean block marks nothing")


async def t_on_connect():
    async with Env() as env:
        seen = []

        def hook(conn):
            seen.append(conn)
        c = await sa.connect(**env.kw(), on_connect=hook)
        check(seen == [c], "on_connect gets the new connection")
        await c.close()

        async def ahook(conn):
            await conn.execute("SET SCHEMA mine")
        c = await sa.connect(**env.kw(), on_connect=ahook)
        check("SET SCHEMA mine" in env.nps.sql, "an async on_connect runs before connect() returns")
        await c.query("SELECT 1")
        await c.close()

        # Not a callable: refused before any I/O.
        before = env.nps.accepted
        for bad in (5, "x", [hook]):
            try:
                await sa.connect(**env.kw(), on_connect=bad)
            except SmartWireError as e:
                check("on_connect" in str(e) and "no connection was opened" in str(e), f"message: {e}")
            else:
                check(False, f"on_connect={bad!r} must raise")
        check(env.nps.accepted == before, "a wrong on_connect opens no connection")

        # A failure closes the connection and re-raises the same error.
        mine = KeyError("hook failed")
        got = []

        def boom(conn):
            got.append(conn)
            raise mine
        await asyncio.sleep(0.2)
        closed_before = env.nps.closed
        try:
            await sa.connect(**env.kw(), on_connect=boom)
        except KeyError as e:
            check(e is mine, "the error of on_connect reaches the caller")
        else:
            check(False, "no error")
        await asyncio.sleep(0.1)
        check(env.nps.closed == closed_before + 1, f"the server saw the close: {env.nps.closed} {closed_before}")
        check(got[0]._closed, "the connection object is closed")

        # A transaction that the hook leaves open is an error, and the connection is closed.
        async def leaves_open(conn):
            await conn.begin()
        await asyncio.sleep(0.2)
        closed_before = env.nps.closed
        try:
            await sa.connect(**env.kw(), on_connect=leaves_open)
        except SmartWireError as e:
            check("on_connect left a transaction open" in str(e), f"message: {e}")
        else:
            check(False, "an open transaction must raise")
        await asyncio.sleep(0.1)
        check(env.nps.closed == closed_before + 1, "the connection of an open transaction is closed")

        # The hook that commits is fine.
        async def commits(conn):
            await conn.begin()
            await conn.commit()
        c = await sa.connect(**env.kw(), on_connect=commits)
        await c.close()


async def t_on_connect_in_a_pool():
    async with Env() as env:
        calls = []

        async def hook(conn):
            calls.append(conn)
            await conn.execute("SET SCHEMA mine")
        try:
            sa.create_pool(**env.kw(), on_connect=5)
        except SmartWireError as e:
            check("on_connect" in str(e), f"the pool checks on_connect: {e}")
        else:
            check(False, "a pool with a wrong on_connect must raise at once")
        async with sa.create_pool(**env.kw(), min_size=1, max_size=2, on_connect=hook) as pool:
            check(len(calls) == 1, "on_connect runs for each new connection")
            async with pool.acquire() as c:
                check(not c._session_dirty, "the statements of on_connect are the base state")
            async with pool.acquire() as c2:
                check(c2 is c, "the connection is reused")
            check(len(calls) == 1, "a reused connection does not run on_connect again")


async def t_pool_stats():
    async with Env() as env:
        pool = sa.create_pool(**env.kw(), min_size=1, max_size=1, acquire_timeout=5)
        await pool.open()
        s = pool.stats()
        check(s == {"size": 1, "idle": 1, "in_use": 0, "min_size": 1, "max_size": 1, "waits": 0,
                    "timeouts": 0, "discarded": 0, "closed": False}, f"a new pool: {s}")
        c1 = await pool.acquire()
        check(pool.stats()["in_use"] == 1 and pool.stats()["idle"] == 0, "in use")
        # A caller that times out is counted as a wait and as a timeout.
        await raises(SmartWireError, pool.acquire(timeout=0.05), "no connection free", "the pool is full")
        s = pool.stats()
        check(s["waits"] == 1 and s["timeouts"] == 1, f"one wait and one timeout: {s}")
        # A caller that waits and gets the connection is a wait, no timeout.
        waiter = asyncio.ensure_future(pool.acquire(timeout=5))
        await asyncio.sleep(0.05)
        await pool.release(c1)
        c2 = await waiter
        s = pool.stats()
        check(s["waits"] == 2 and s["timeouts"] == 1, f"two waits, one timeout: {s}")
        # A connection that changed the session is closed at its release: it is discarded.
        await c2.query("SET SCHEMA x")
        await pool.release(c2)
        await asyncio.sleep(0.1)
        s = pool.stats()
        check(s["discarded"] == 1 and s["size"] == 0 and s["in_use"] == 0, f"one discarded: {s}")
        await pool.close()
        check(pool.stats()["closed"] is True, "closed")


async def t_callproc():
    async with Env() as env:
        c = await sa.connect(**env.kw())
        r = await c.callproc("my_proc", [1, "o'k"])
        check(env.nps.sql[-1].replace("  ", " ").startswith("CALL my_proc("), env.nps.sql[-1])
        check("1" in env.nps.sql[-1] and "'o''k'" in env.nps.sql[-1], f"the values are bound: {env.nps.sql[-1]}")
        check(r.command_tag == "CALL", f"the Result has the tag: {r.command_tag!r}")
        for good in ("p", "S.P", '"My Proc"', '"a""b".p', "ADMIN.proc_1$"):
            await c.callproc(good)
            check(env.nps.sql[-1].startswith(f"CALL {good}("), env.nps.sql[-1])
        sent = len(env.nps.sql)
        for bad in ("p(); DROP TABLE t", "p x", "", "a.b.c", '"a"b"', 'p"', "p;", "a-b", None, 5, "p\0"):
            await raises(SmartWireError, c.callproc(bad), "is not a procedure name", f"name {bad!r}")
        await raises(SmartWireError, c.callproc("p", "ab"), "list or a tuple", "a string as the parameters")
        await raises(SmartWireError, c.callproc("p", [object()]), "", "a value that has no literal")
        check(len(env.nps.sql) == sent, "a refused call sends nothing")
        await c.close()


async def t_rownumber_and_status():
    async with Env() as env:
        c = await sa.connect(**env.kw())
        async with c.stream("SELECT MANY", fetch_size=4) as rows:
            check(rows.rownumber is None, "no result set known before the first row")
            seen = []
            async for row in rows:
                seen.append(row[0])
                check(rows.rownumber == len(seen), f"rownumber is the index of the next row: {rows.rownumber}")
            check(rows.rownumber == 10 and len(seen) == 10, "at the end it is the row count")
            check(rows.result.command_tag == "SELECT", "the status message of a stream")
        async with c.stream("SELECT 1 WHERE FAILME") as rows:
            try:
                async for _ in rows:
                    pass
            except SmartWireError:
                pass
            check(rows.rownumber is None, "a failed statement has no row number")
        r = await c.query("INSERT INTO t VALUES (1)")
        check(r.command_tag == "INSERT", "Result.command_tag is the status message")
        await c.close()


async def amain():
    for t in (t_transaction_commits_and_rolls_back, t_transaction_refuses_nested_and_open,
              t_transaction_refuses_an_early_end, t_transaction_failed_statement_never_commits,
              t_transaction_failed_rollback_is_a_warning, t_transaction_pooled_gives_the_pooled_object,
              t_on_connect, t_on_connect_in_a_pool, t_pool_stats, t_callproc, t_rownumber_and_status):
        await asyncio.wait_for(t(), 60)
        print("  ok", t.__name__)


if __name__ == "__main__":
    asyncio.run(amain())
    print(f"api_items_b1_test: {checks} checks passed")
