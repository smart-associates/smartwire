#!/usr/bin/env python3
"""Live proof of issue #188: a timeout sends the NPS cancel request and
drains the answer; the connection stays usable and no socket closes while
a query runs.

Light on purpose (rule F2): the slow statement is a CPU-only stored
procedure loop (about 5 s on the lab appliances), with no table data and
no intermediate results. Never a cross join.

  SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_USER=u SMARTWIRE_TEST_PASSWORD=p \\
  [SMARTWIRE_TEST_DB=SWTEST] [SMARTWIRE_TEST_KERBEROS=1] \\
      python3 test/cancel_drain_188_e2e.py

It creates SWY_188_SPIN and SWY_188_T and drops them at the end.
"""
import asyncio
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))
import smartwire_async as sw  # noqa: E402

PROC = """CREATE OR REPLACE PROCEDURE SWY_188_SPIN(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS
BEGIN_PROC
DECLARE
  n ALIAS FOR $1;
  i INTEGER;
BEGIN
  i := 0;
  WHILE i < n LOOP
    i := i + 1;
  END LOOP;
  RETURN i;
END;
END_PROC"""
SPIN = "CALL SWY_188_SPIN(200000)"
TABLE = "SWY_188_T"
passed = failed = 0


def check(cond, msg):
    global passed, failed
    if cond:
        passed += 1
    else:
        failed += 1
        print(f"  FAIL {msg}")


async def run(host, user, pwd, db, krb):
    def conn():
        if krb:
            return sw.connect(host=host, database=db, user=user, kerberos=True)
        return sw.connect(host=host, database=db, user=user, password=pwd)
    a, b = await conn(), await conn()
    try:
        check(a._backend_key is not None, "the login gave BackendKeyData")
        await a.query(PROC)
        try:
            await a.execute(f"DROP TABLE {TABLE}")
        except sw.SmartWireError:
            pass
        await a.execute(f"CREATE TABLE {TABLE} (a INTEGER) DISTRIBUTE ON (a)")

        # 1. a timeout: prompt for the caller, then cancel and drain
        t = time.monotonic()
        try:
            await asyncio.wait_for(a.query(SPIN), 1.0)
            check(False, "the timeout must fire")
        except asyncio.TimeoutError:
            pass
        check(time.monotonic() - t < 1.5, f"the caller gets the timeout at once ({time.monotonic() - t:.2f} s)")
        t = time.monotonic()
        r = await a.query("SELECT 42")
        dt = time.monotonic() - t
        check(r.rows == [["42"]], f"the next query gets its own answer: {r.rows}")
        check(dt < 2.0, f"the cancel stopped the statement (next query after {dt:.2f} s)")
        check(not a._closed, "the connection stays open")

        # 2. a cancelled transaction() block is rolled back after the drain
        async def body():
            async with a.transaction():
                await a.query(f"INSERT INTO {TABLE} VALUES (1)")
                await a.query(SPIN)
        try:
            await asyncio.wait_for(body(), 1.0)
        except asyncio.TimeoutError:
            pass
        check((await a.query("SELECT 43")).rows == [["43"]], "in step after the cancelled block")
        check(not a.in_transaction, "the cancelled block's transaction is ended")
        check((await b.query(f"SELECT COUNT(*) FROM {TABLE}")).rows == [["0"]],
              "the cancelled block committed nothing")

        # 3. close() during a running statement: cancel, drain, then close
        c = await conn()
        task = asyncio.ensure_future(c.query(SPIN))
        await asyncio.sleep(1.0)
        t = time.monotonic()
        await c.close()
        try:
            await task
            check(False, "the running statement must end with an error")
        except sw.SmartWireError as e:
            # NPS 11.2 says "Query was cancelled."; NPS 7.2 said that, and
            # once "Current transaction block is aborted" for a cancelled CALL.
            print(f"  close() during CALL: {e}")
            check(True, "the running statement ends with an error")
        check(time.monotonic() - t < 2.0, "close() waited only for the cancel")
    finally:
        for stmt in (f"DROP TABLE {TABLE}", "DROP PROCEDURE SWY_188_SPIN(INTEGER)"):
            try:
                await a.execute(stmt)
            except sw.SmartWireError as e:
                print(f"  cleanup {stmt}: {e}")
        left = (await b.query("SELECT objname FROM _v_object_data WHERE objname LIKE 'SWY_%'")).rows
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
