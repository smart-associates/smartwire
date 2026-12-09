"""Offline: a failed multi-statement execute() says what ran and the commit state (#716).

Before the fix the error was the bare server text. Now it names the failed
statement k, the statements 1..k-1 that ran with their rows, and the commit
state. The word "committed" appears ONLY for a session in autocommit before
and after the text, with a normal statement error. Every other case keeps the
plain error: a text with COMMIT, ROLLBACK, ABORT, END or BEGIN, text that
cannot be split, a failure of statement 1, a 40000 or 25P02 error.

Uses the fake NPS server of query_protocol_156_test.py.
Run: python3 test/batch_failure_716_test.py
"""
import asyncio
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import query_protocol_156_test as base  # noqa: E402
import smartwire_async as sa  # noqa: E402


async def run(fn):
    nps = base.FakeNps()
    server = await asyncio.start_server(nps.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = base.Connection(reader, writer, "test-host", "SWTEST", "test-user")
    conn._text_values = True
    try:
        await asyncio.wait_for(fn(conn), 10)
    finally:
        await conn.close()
        server.close()
        await server.wait_closed()


def check(cond, what):
    if not cond:
        raise AssertionError(f"FAILED: {what}")
    print("ok  ", what)


async def fails(conn, sql):
    try:
        await conn.execute(sql)
    except base.SmartWireError as e:
        return e
    raise AssertionError(f"FAILED: no error for {sql!r}")


def no_claim(e, what):
    s = str(e)
    check("committed" not in s.lower() and "statement 3" not in s,
          what + f" (plain error: {s!r})")


async def t_autocommit(conn):
    e = await fails(conn, "INSERT INTO t VALUES (1); INSERT INTO t VALUES (2); SELECT 1/0; INSERT INTO t VALUES (4)")
    s = str(e)
    check("statement 3 failed" in s, "names statement 3")
    check("statements 1-2 ran (2 rows)" in s, "says statements 1-2 ran with 2 rows")
    check("and are committed" in s and "not committed" not in s, "autocommit: says committed")
    check("Divide by 0" in s, "keeps the server text")
    check(type(e) is base.SmartWireError and len(e.results) == 2, "same class, results kept")
    check(e.failed_statement == 3 and e.execute_rowcount == 2, "attributes failed_statement, execute_rowcount")


async def t_second_failed(conn):
    e = await fails(conn, "INSERT INTO t VALUES (1); SELECT 1/0")
    check("statement 2 failed" in str(e) and "statement 1 ran (1 row)" in str(e), "singular: statement 1 ran (1 row)")


async def t_first_fails(conn):
    e = await fails(conn, "SELECT 1/0; INSERT INTO t VALUES (1)")
    check(str(e) == "Divide by 0" or "statement" not in str(e), "failure of statement 1 keeps the plain error")


async def t_transaction(conn):
    await conn.execute("BEGIN")
    e = await fails(conn, "INSERT INTO t VALUES (1); INSERT INTO t VALUES (2); SELECT 1/0")
    s = str(e)
    check("statement 3 failed" in s and "(2 rows)" in s, "transaction: names statement 3, 2 rows")
    check("NOT committed" in s and "aborted" in s and "rollback" in s.lower(), "transaction: not committed, aborted")
    check(" and are committed" not in s, "transaction: never says committed")
    await conn.execute("ROLLBACK")


async def t_tx_words(conn):
    for sql in ("INSERT INTO t VALUES (1); COMMIT; SELECT 1/0",
                "INSERT INTO t VALUES (1); ROLLBACK; SELECT 1/0",
                "BEGIN; INSERT INTO t VALUES (1); SELECT 1/0"):
        e = await fails(conn, sql)
        no_claim(e, f"no claim for {sql.split(';')[1].strip().split()[0]} in the text")
        await conn.execute("ROLLBACK")


async def t_tx_control_words(conn):
    # The fake server does not know END and ABORT: test the text check itself.
    for kw in ("COMMIT", "COMMIT WORK", "END", "ROLLBACK", "ABORT", "BEGIN", "start transaction"):
        check(sa._has_tx_control(f"INSERT INTO t VALUES (1); {kw}; SELECT 1/0"), f"{kw} in the text is found")
    check(not sa._has_tx_control("INSERT INTO t VALUES ('commit; end'); SELECT 1/0"),
          "COMMIT and END inside a literal are not statements")
    check(sa._has_tx_control("SELECT 'x"), "text that cannot be split counts as tx control")


async def t_unsplittable(conn):
    e = await fails(conn, "INSERT INTO t VALUES (1); SELECT 1/0; SELECT 'x")
    no_claim(e, "text that cannot be split: no claim")


async def t_aborted_state(conn):
    await conn.execute("BEGIN")
    await fails(conn, "ABORTED")   # the server answers *ABORT STATE*: the driver raises 25P02
    try:
        await conn.execute("INSERT INTO t VALUES (1); INSERT INTO t VALUES (2)")
        raise AssertionError("FAILED: no error")
    except base.SmartWireError as e:
        check(e.sqlstate == "25P02" and "committed" not in str(e).lower() and "[statement" not in str(e),
              "25P02 guard error keeps the plain error")
    await conn.execute("ROLLBACK")


async def main():
    for t in (t_autocommit, t_second_failed, t_first_fails, t_transaction,
              t_tx_words, t_tx_control_words, t_unsplittable, t_aborted_state):
        await run(t)


if __name__ == "__main__":
    asyncio.run(main())
