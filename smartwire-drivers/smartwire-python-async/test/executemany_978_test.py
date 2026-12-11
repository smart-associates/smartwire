"""Offline: Connection.executemany (issue #978).

executemany(sql, param_sets) runs one '?' statement once for each set of
values. Each set goes through the same literal boundary as query_params()
(_render_params: quotes doubled, NUL refused, placeholders in literals and
comments untouched). The rules, as smartwire-python executemany (#835):
  - no set: nothing is sent, the count is 0;
  - two or more INSERT, UPDATE or DELETE sets in autocommit run in ONE
    transaction with one COMMIT; a failure at set k rolls back every set,
    and the error says that none is committed (executemany_rowcount 0);
  - one set, other statements, SQL text with its own transaction control,
    and an open transaction keep the plain path; the error says which sets
    ran and whether they are committed;
  - a bad set (wrong count, a str in place of a list) fails before its
    statement is sent;
  - an error of the caller's iterator rolls the batch back and propagates;
  - the notices of every set reach conn.notices.

A fake server answers. No appliance needed.
Run: python3 test/executemany_978_test.py
"""
import asyncio
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402
from smartwire_async import Connection, SmartWireError  # noqa: E402

checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


def frame(ch, body):
    return ch.encode() + b"\xff\xff\xff\xff" + struct.pack(">i", len(body)) + body


def z():
    return frame("Z", b"")


def tag(t):
    return frame("C", t.encode() + b"\0")


class FakeNps:
    """INSERT gives 'INSERT 0 1', UPDATE 'UPDATE 2'; text with 'bad' fails
    (and aborts an open transaction, as NPS does); NOTE gives a notice."""

    def __init__(self):
        self.sql = []
        self.in_tx = False
        self.aborted = False
        self.fail = set()       # "COMMIT" or "ROLLBACK": answer it with an error

    async def serve(self, reader, writer):
        try:
            await reader.readexactly(5)
            while True:
                sql = (await reader.readuntil(b"\0"))[:-1].decode()
                self.sql.append(sql)
                head = sql.split()[0].upper()
                if head in self.fail:
                    # The transaction stays open (a ROLLBACK that failed) or
                    # is aborted (a COMMIT that failed).
                    out = frame("E", f"ERROR:  {head} refused (test)\n".encode() + b"\0")
                    self.aborted = self.in_tx
                elif head == "BEGIN":
                    self.in_tx, self.aborted = True, False
                    out = tag("BEGIN")
                elif head in ("COMMIT", "ROLLBACK"):
                    out = tag("ROLLBACK" if self.aborted else head)
                    self.in_tx = self.aborted = False
                elif self.aborted:
                    out = tag("*ABORT STATE*")
                elif "bad" in sql:
                    out = frame("E", b"ERROR:  bad row\n\0")
                    self.aborted = self.in_tx
                elif head == "INSERT":
                    out = (frame("N", b"NOTICE:  note " + sql.encode() + b"\0")
                           if "NOTE" in sql else b"") + tag("INSERT 0 1")
                elif head == "UPDATE":
                    out = tag("UPDATE 2")
                else:
                    out = tag(head)
                writer.write(out + z())
                await writer.drain()
                await reader.readexactly(5)
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            writer.close()


async def with_conn(fn):
    nps = FakeNps()
    server = await asyncio.start_server(nps.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, "127.0.0.1", "d", "u")
    conn.port = port
    try:
        await asyncio.wait_for(fn(conn, nps), 30)
    finally:
        await conn.close()
        server.close()
    print(f"  ok {fn.__name__}")


INS = "INSERT INTO t VALUES (?, ?)"


async def t_no_sets(conn, nps):
    check(await conn.executemany(INS, []) == 0, "no set gives 0")
    check(await conn.executemany(INS, iter(())) == 0, "an empty iterator gives 0")
    check(nps.sql == [], f"nothing was sent: {nps.sql}")


async def t_one_set_autocommit(conn, nps):
    n = await conn.executemany(INS, [(1, "a")])
    check(n == 1, f"one row: {n}")
    check(nps.sql == ["INSERT INTO t VALUES ( 1, 'a')"], f"one statement, no BEGIN: {nps.sql}")


async def t_batch_one_transaction(conn, nps):
    n = await conn.executemany(INS, [(1, "O'Brien"), (2, "x'); DROP TABLE t; --"), (3, None)])
    check(n == 3, f"three rows: {n}")
    check(nps.sql == ["BEGIN",
                      "INSERT INTO t VALUES ( 1, 'O''Brien')",
                      "INSERT INTO t VALUES ( 2, 'x''); DROP TABLE t; --')",
                      "INSERT INTO t VALUES ( 3, NULL)",
                      "COMMIT"], f"one transaction, one COMMIT, safe literals: {nps.sql}")
    check(not conn.in_transaction, "the transaction is closed")
    n = await conn.executemany("UPDATE t SET v = ? WHERE k = ?", ((v, k) for k, v in enumerate("ab")))
    check(n == 4, f"a generator of sets; the UPDATE counts add up: {n}")


async def t_batch_failure_rolls_back(conn, nps):
    try:
        await conn.executemany(INS, [(1, "a"), (2, "bad"), (3, "c")])
        check(False, "set 2 must fail")
    except SmartWireError as e:
        text = str(e)
        check("bad row" in text and "set 2" in text and "none is committed" in text,
              f"the error says which set and that nothing is committed: {text}")
        check(e.executemany_failed_set == 2 and e.executemany_rowcount == 0,
              f"failed set 2, row count 0: {e.executemany_failed_set} {e.executemany_rowcount}")
    check(nps.sql[-1] == "ROLLBACK" and not any("'c'" in s for s in nps.sql),
          f"ROLLBACK sent, set 3 never sent: {nps.sql}")
    check(not conn.in_transaction and not conn.transaction_failed, "no transaction is open")


async def t_open_transaction(conn, nps):
    await conn.begin()
    n = await conn.executemany(INS, [(1, "a"), (2, "b")])
    check(n == 2 and nps.sql.count("BEGIN") == 1 and "COMMIT" not in nps.sql,
          f"the caller's transaction is used, no own BEGIN or COMMIT: {nps.sql}")
    try:
        await conn.executemany(INS, [(3, "c"), (4, "bad")])
        check(False, "set 2 must fail")
    except SmartWireError as e:
        check("set 2" in str(e) and "NOT committed" in str(e) and "rollback()" in str(e),
              f"the error says the sets are not committed: {e}")
        check(e.executemany_rowcount == 1, f"one row ran in the transaction: {e.executemany_rowcount}")
    check(conn.in_transaction and conn.transaction_failed, "the caller's transaction is aborted")
    await conn.rollback()


async def t_plain_path_failure(conn, nps):
    # DDL is not batched: each set commits on its own.
    try:
        await conn.executemany("COMMENT ON TABLE t IS ?", [("t1",), ("bad",), ("t3",)])
        check(False, "set 2 must fail")
    except SmartWireError as e:
        check("set 2" in str(e) and "set 1 ran" in str(e) and "are committed" in str(e),
              f"set 1 is committed: {e}")
        check(e.executemany_failed_set == 2, f"failed set: {e.executemany_failed_set}")
    check("BEGIN" not in nps.sql and len(nps.sql) == 2, f"no batch transaction: {nps.sql}")
    # SQL text with its own COMMIT keeps the plain path too.
    nps.sql.clear()
    await conn.executemany("INSERT INTO t VALUES (?); COMMIT", [(1,), (2,)])
    check("BEGIN" not in nps.sql, f"text with COMMIT: no batch transaction: {nps.sql}")


async def t_bad_sets(conn, nps):
    for sets, text in [([(1, "a"), (2,)], "parameter 2 not supplied"),
                       ([(1, "a"), "ab"], "must be a sequence"),
                       ([(1, "a"), {"k": 1}], "must be a sequence")]:
        nps.sql.clear()
        try:
            await conn.executemany(INS, sets)
            check(False, f"{sets!r} must fail")
        except SmartWireError as e:
            check(text in str(e) and "set 2" in str(e), f"{text!r} names set 2: {e}")
            check(e.executemany_rowcount == 0, "the batch is rolled back")
        check(nps.sql == ["BEGIN", "INSERT INTO t VALUES ( 1, 'a')", "ROLLBACK"],
              f"set 2 never sent; ROLLBACK: {nps.sql}")
    for bad in ("x", b"x"):
        try:
            await conn.executemany(INS, bad)
            check(False, f"{bad!r} as the sets must fail")
        except SmartWireError as e:
            check("param_sets" in str(e), str(e))
    try:
        await conn.executemany("SELECT '?", [(1,)])
        check(False, "a bad template must fail")
    except SmartWireError as e:
        check("unterminated" in str(e), str(e))


async def t_iterator_error(conn, nps):
    def sets():
        yield (1, "a")
        yield (2, "b")
        raise ValueError("source failed")
    try:
        await conn.executemany(INS, sets())
        check(False, "the iterator error must propagate")
    except ValueError as e:
        check("source failed" in str(e), str(e))
    check(nps.sql[-1] == "ROLLBACK" and not conn.in_transaction,
          f"the batch is rolled back: {nps.sql}")


async def t_notices(conn, nps):
    await conn.executemany("INSERT INTO t VALUES (?) NOTE", [("n1",), ("n2",), ("n3",)])
    got = [n for n in conn.notices if n.startswith("note")]
    check(len(got) == 3 and all(f"'n{i}'" in got[i - 1] for i in (1, 2, 3)),
          f"the notices of every set reach conn.notices, in order: {conn.notices}")


async def t_begin_failure_named(conn, nps):
    """Review S3: a BEGIN that fails is reported as BEGIN, never as COMMIT."""
    slow = asyncio.ensure_future(conn.query("COMMENT ON TABLE t IS 'x'"))
    await asyncio.sleep(0)            # the connection is busy: BEGIN is refused
    try:
        await conn.executemany(INS, [(1, "a"), (2, "b")])
        check(False, "a busy connection must refuse")
    except SmartWireError as e:
        text = str(e)
        check("BEGIN failed" in text and "COMMIT" not in text and "no set ran" in text,
              f"the error names BEGIN: {text}")
        check(e.executemany_failed_set is None and e.executemany_rowcount == 0,
              f"no set, no row: {e.executemany_failed_set} {e.executemany_rowcount}")
    await slow
    check(not any(s.startswith("INSERT") for s in nps.sql), f"no set was sent: {nps.sql}")


async def t_commit_failure_named(conn, nps):
    """Review S5: a COMMIT that fails is named, and nothing is committed."""
    nps.fail.add("COMMIT")
    try:
        await conn.executemany(INS, [(1, "a"), (2, "b")])
        check(False, "COMMIT must fail")
    except SmartWireError as e:
        text = str(e)
        check("COMMIT failed" in text and "none is committed" in text
              and "all 2 sets ran" in text, f"the error names COMMIT: {text}")
        check(e.executemany_failed_set is None and e.executemany_rowcount == 0,
              f"no failed set, row count 0: {e.executemany_failed_set} {e.executemany_rowcount}")
    nps.fail.clear()
    check(not conn.in_transaction, "no transaction is open")


async def t_rollback_not_confirmed(conn, nps):
    """Review S5: a batch whose ROLLBACK fails never says "rolled back"."""
    nps.fail.add("ROLLBACK")
    try:
        await conn.executemany(INS, [(1, "a"), (2, "bad")])
        check(False, "set 2 must fail")
    except SmartWireError as e:
        text = str(e)
        check("ROLLBACK of the batch transaction was not confirmed" in text
              and "none is committed" not in text, f"no rollback claim: {text}")
        check(e.executemany_rowcount == -1, f"the outcome is unknown: {e.executemany_rowcount}")
    check(conn.in_transaction, "the driver still sees the open transaction")
    nps.fail.clear()
    await conn.rollback()


async def t_tx_control_no_commit_claim(conn, nps):
    """Review S4 (#716 rule): SQL text with its own transaction control
    never gets the claim "committed", nor "NOT committed"."""
    for before in (False, True):
        nps.sql.clear()
        if before:
            await conn.begin()
        try:
            await conn.executemany("INSERT INTO t VALUES (?); COMMIT", [(1,), (2,), ("bad",)])
            check(False, "set 3 must fail")
        except SmartWireError as e:
            text = str(e)
            check("set 3 failed" in text and "sets 1-2 ran" in text
                  and "and are committed" not in text and "NOT committed" not in text
                  and "cannot tell" in text,
                  f"no commit claim ({before}): {text}")
            check(e.executemany_rowcount == -1, f"the outcome is unknown: {e.executemany_rowcount}")
        if conn.in_transaction:
            await conn.rollback()
    nps.sql.clear()
    try:
        await conn.executemany("BEGIN; INSERT INTO t VALUES (?)", [(1,), (2,), ("bad",)])
        check(False, "set 3 must fail")
    except SmartWireError as e:
        check("and are committed" not in str(e), f"no commit claim for BEGIN text: {e}")
    if conn.in_transaction:
        await conn.rollback()


async def amain():
    for fn in (t_no_sets, t_one_set_autocommit, t_batch_one_transaction, t_batch_failure_rolls_back,
               t_open_transaction, t_plain_path_failure, t_bad_sets, t_iterator_error, t_notices,
               t_begin_failure_named, t_commit_failure_named, t_rollback_not_confirmed,
               t_tx_control_no_commit_claim):
        await with_conn(fn)


def main():
    asyncio.run(amain())
    print(f"all ok ({checks} checks)")


main()
