#!/usr/bin/env python3
"""Live proof of issue #156 on real appliances: empty SQL, notices,
transactions (a second session checks what was committed) and
multi-statement SQL.

  SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_USER=u SMARTWIRE_TEST_PASSWORD=p \\
  [SMARTWIRE_TEST_DB=SWTEST] [SMARTWIRE_TEST_KERBEROS=1] \\
      python3 test/query_protocol_156_e2e.py

It creates the table SWY_156_T and drops it at the end.
"""
import asyncio
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))
import smartwire_async as sw  # noqa: E402

TABLE = "SWY_156_T"
passed = failed = 0


def check(cond, msg):
    global passed, failed
    if cond:
        passed += 1
    else:
        failed += 1
        print(f"  FAIL {msg}")


async def raises(coro, sqlstate=None, text=None):
    try:
        await coro
    except sw.SmartWireError as e:
        return (sqlstate is None or e.sqlstate == sqlstate) and (text is None or text in str(e))
    return False


async def rows(c):
    return [r[0] for r in (await c.query(f"SELECT a FROM {TABLE} ORDER BY a")).rows]


async def run(host, user, pwd, db, krb):
    def conn():
        if krb:
            return sw.connect(host=host, database=db, user=user, kerberos=True)
        return sw.connect(host=host, database=db, user=user, password=pwd)
    a, b = await conn(), await conn()
    try:
        # 1. empty, blank and comment-only SQL
        for s in ("", "   "):
            check(await raises(a.query(s), text="empty"), f"query({s!r}) raises")
            check((await a.query("SELECT 42")).rows == [["42"]], f"SELECT 42 after {s!r}")
        check((await a.query("-- c")).rows == [], "comment-only SQL gives an empty Result")
        check((await a.query("SELECT 43")).rows == [["43"]], "SELECT 43 after a comment")
        check(await a.query_all(";") == [], "';' gives no result")
        check((await a.query("SELECT 44")).rows == [["44"]], "SELECT 44 after ';'")

        # 2. notices
        r = await a.query("EXPLAIN SELECT 1")
        check(r.notices and "QUERY PLAN" in r.notices[0], f"EXPLAIN plan: {r.notices}")
        r = await a.query("SHOW DATESTYLE")
        check(r.notices and "Output style" in r.notices[0], f"SHOW answer: {r.notices}")
        check(a.notices == r.notices, "conn.notices")

        # 3. transactions
        try:
            await a.execute(f"DROP TABLE {TABLE}")
        except sw.SmartWireError:
            pass
        await a.execute(f"CREATE TABLE {TABLE} (a INTEGER) DISTRIBUTE ON (a)")
        await a.query("BEGIN")
        await a.query(f"INSERT INTO {TABLE} VALUES (10)")
        check(await raises(a.query("SELECT 1/0")), "SELECT 1/0 raises")
        check(await raises(a.query(f"INSERT INTO {TABLE} VALUES (11)"), "25P02"), "INSERT after error: 25P02")
        check(await raises(a.query("COMMIT"), "40000"), "SQL COMMIT of failed tx: 40000")
        check(not a.in_transaction, "the failed transaction is ended")
        check(await rows(b) == [], "second session sees no rows of the failed transaction")
        for i in (1, 2, 3):           # three real transactions on one connection
            await a.begin()
            await a.query(f"INSERT INTO {TABLE} VALUES ({i})")
            check(await rows(b) == list(map(str, range(1, i))), f"tx {i}: not visible before commit")
            await a.commit()
            check(await rows(b) == list(map(str, range(1, i + 1))), f"tx {i}: visible after commit")
        await a.begin()
        await a.query(f"INSERT INTO {TABLE} VALUES (20)")
        await a.rollback()
        check(await rows(b) == ["1", "2", "3"], "rollback() discards the row")
        async with a.transaction():
            await a.query(f"INSERT INTO {TABLE} VALUES (4)")
        check(await rows(b) == ["1", "2", "3", "4"], "transaction() commits on success")
        try:
            async with a.transaction():
                await a.query(f"INSERT INTO {TABLE} VALUES (30)")
                raise ValueError("app error")
        except ValueError:
            pass
        check(await rows(b) == ["1", "2", "3", "4"], "transaction() rolls back on an exception")
        try:
            async with a.transaction():
                await a.query(f"INSERT INTO {TABLE} VALUES (31)")
                try:
                    await a.query("SELECT 1/0")
                except sw.SmartWireError:
                    pass
            check(False, "a swallowed error must make the block raise")
        except sw.SmartWireError as e:
            check(e.sqlstate == "40000", f"block end: 40000 ({e.sqlstate})")
        check(await rows(b) == ["1", "2", "3", "4"], "a failed transaction() block commits nothing")
        await a.begin()
        check(await raises(a.query("SELECT 1/0")), "error in tx")
        check(await raises(a.commit(), "40000"), "commit() of failed tx: 40000")
        check(not a.in_transaction, "commit() of a failed tx ends it")

        # The server's own "COMMIT ignored" answer: force the path that the
        # driver normally blocks, by hiding the failure from the driver.
        await a.query("BEGIN")
        check(await raises(a.query("SELECT 1/0")), "error in tx (forced path)")
        a._tx_failed = False
        check(await raises(a.query("COMMIT"), "40000"), "a COMMIT that the server ignored raises 40000")
        check(not a.in_transaction, "the ignored COMMIT ended the transaction")

        # class F: a second call while one runs fails fast; the first gets its answer
        await a.execute(f"INSERT INTO {TABLE} SELECT a + 100 FROM {TABLE}")
        for _ in range(5):
            await a.execute(f"INSERT INTO {TABLE} SELECT a + (SELECT MAX(a) FROM {TABLE}) FROM {TABLE}")
        n = int((await a.query(f"SELECT COUNT(*) FROM {TABLE}")).rows[0][0])
        big = f"SELECT x.a, y.a FROM {TABLE} x CROSS JOIN {TABLE} y"
        t = asyncio.create_task(a.query(big))
        await asyncio.sleep(0)
        check(await raises(a.query("SELECT 1"), text="busy"), "a concurrent call says busy")
        check(len((await t).rows) == n * n, "the running call gets all its rows")
        check((await a.query("SELECT 46")).rows == [["46"]], "in step after the busy refusal")

        # class F: a timeout mid-answer closes the connection; it never reads stale data
        c = await conn()
        try:
            await asyncio.wait_for(c.query(big), 0.05)
            check(False, f"the timeout did not fire ({n * n} rows came first)")
        except asyncio.TimeoutError:
            check(c._closed, "a timeout mid-answer closes the connection")
            check(await raises(c.query("SELECT 47"), text="closed"), "the next query says closed")
        await c.close()

        # 4. multi-statement SQL
        rs = await a.query_all("SELECT 1 AS x; SELECT 2 AS y")
        check(len(rs) == 2 and rs[0].rows == [["1"]] and rs[1].rows == [["2"]]
              and rs[0].columns[0][0].lower() == "x" and rs[1].columns[0][0].lower() == "y", f"two results: {rs}")
        check(await raises(a.query("SELECT 1 AS x; SELECT 2 AS y"), text="query_all"), "query() refuses multi")
        try:
            await a.query_all("SELECT 1; SELECT 1/0; SELECT 3")
            check(False, "error in statement 2 raises")
        except sw.SmartWireError as e:
            check(len(e.results) == 1 and e.results[0].rows == [["1"]], f"earlier result readable: {e.results}")
        rs = await a.query_all(f"INSERT INTO {TABLE} VALUES (5); SELECT COUNT(*) FROM {TABLE}")
        check(rs[0].update_count == 1 and rs[1].rows == [[str(n + 1)]], f"DML + SELECT: {rs}")
        check((await a.query("SELECT 45")).rows == [["45"]], "in step at the end")
    finally:
        try:
            await a.execute(f"DROP TABLE {TABLE}")
        except sw.SmartWireError as e:
            print(f"  cleanup: {e}")
        left = (await b.query(f"SELECT objname FROM _v_object_data WHERE objname LIKE 'SWY_%'")).rows
        check(left == [], f"no SWY_ objects remain: {left}")
        await a.close()
        await b.close()


async def main():
    hosts = os.environ.get("SMARTWIRE_TEST_HOSTS", "")
    user = os.environ.get("SMARTWIRE_TEST_USER", "")
    if not hosts or not user:
        print("set SMARTWIRE_TEST_HOSTS and SMARTWIRE_TEST_USER (and SMARTWIRE_TEST_PASSWORD)")
        return 2
    pwd = os.environ.get("SMARTWIRE_TEST_PASSWORD")
    db = os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")
    krb = os.environ.get("SMARTWIRE_TEST_KERBEROS") == "1"
    global passed, failed
    rc = 0
    for host in hosts.split(","):
        passed = failed = 0
        await run(host, user, pwd, db, krb)
        print(f"{host}: {passed} passed, {failed} failed")
        rc |= failed > 0
    return rc


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
