"""Live: rules 8, 15 and 18 of CATALOG-AND-LOAD.md 7.5 for smartwire_async.

A bad row with max_errors 0 gives a message with no field value (also with
local_data_dir); '1,5' for a REAL column is refused and loads nothing; a
load that fails in the caller's transaction leaves only ROLLBACK; the
connection works after each failure; no object and no work directory stays.
Objects are named FU_PYA_*. Tiny loads only (a client close mid-statement can
restart NPS 7.2; this test never closes a socket under a running statement).
Variables as bulk_load_b2_live.py. Exit 0 = pass, 1 = fail, 2 = no host.
"""
import asyncio
import glob
import os
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402
from smartwire_async import load  # noqa: E402

FAILS = []


def check(host, what, ok, detail=""):
    print("%s %s %-58s %s" % ("ok  " if ok else "FAIL", host, what,
                              "" if ok else repr(detail)[:200]))
    if not ok:
        FAILS.append(what)


async def conn(host, **kw):
    return await sa.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ["SMARTWIRE_TEST_DB"],
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], **kw)


def leftovers():
    return set(glob.glob(os.path.join(tempfile.gettempdir(), "smartwire-load-*")))


async def count(c, table):
    return (await c.query("SELECT count(*) FROM " + table)).rows[0][0]


async def run(host):
    before = leftovers()
    c = await conn(host)
    try:
        await c.query("DROP TABLE FU_PYA_T IF EXISTS")
        await c.query("DROP TABLE FU_PYA_R IF EXISTS")
        await load.load_rows(c, "FU_PYA_T", [(1, "a"), (2, "b")],
                             columns=[("I", "INTEGER"), ("T", "VARCHAR(5)")])
        # Rule 8: no field value in the message, no part of the server reason.
        try:
            await load.load_rows(c, "FU_PYA_T", [(3, "c"), (4, "SecretWord")])
            check(host, "bad row with max_errors 0 fails", False)
        except load.BadRowsError as exc:
            check(host, "bad row: no field value, no reason in the message",
                  "SecretWord" not in str(exc) and "row 2" in str(exc)
                  and "refused by the server" in str(exc) and exc.bad_rows,
                  str(exc)[:160])
        check(host, "nothing loaded by the failed load", await count(c, "FU_PYA_T") == 2)
        # Rule 15: '1,5' for a REAL is a data error.
        await c.query("CREATE TABLE FU_PYA_R (R REAL)")
        try:
            await load.load_rows(c, "FU_PYA_R", [("1,5",)])
            check(host, "'1,5' for REAL is refused", False)
        except load.BadRowsError:
            check(host, "'1,5' for REAL is refused", True)
        check(host, "no row from '1,5'", await count(c, "FU_PYA_R") == 0)
        # Rule 18: failed load in the caller's transaction.
        await c.begin()
        try:
            await load.load_rows(c, "FU_PYA_T", [(5, "e"), (6, "TooLongText")])
        except load.BadRowsError:
            pass
        try:
            await c.commit()
            check(host, "COMMIT after a failed load throws", False)
        except sa.SmartWireError:
            check(host, "COMMIT after a failed load throws", True)
        await c.rollback()
        check(host, "ROLLBACK works; the table has 2 rows", await count(c, "FU_PYA_T") == 2)
        # local_data_dir: the bad row is read back and named.
        root = tempfile.mkdtemp()
        c2 = await conn(host, local_data_dir=root)
        try:
            await load.load_rows(c2, "FU_PYA_T", [(7, "g"), (8, "SecretWord")])
            check(host, "local_data_dir: bad row fails the load", False)
        except load.BadRowsError as exc:
            check(host, "local_data_dir: bad row named, no value",
                  "SecretWord" not in str(exc) and exc.bad_rows
                  and exc.bad_rows[0]["row"] == 2, str(exc)[:160])
        finally:
            await c2.close()
        check(host, "local_data_dir is empty afterwards", os.listdir(root) == [])
        os.rmdir(root)
    finally:
        try:
            await c.rollback()
            await c.query("DROP TABLE FU_PYA_T IF EXISTS")
            await c.query("DROP TABLE FU_PYA_R IF EXISTS")
        finally:
            await c.close()
    check(host, "no work directory is left", leftovers() == before)


async def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for h in hosts:
        await run(h)
    print("FAILED: %s" % FAILS if FAILS else "all checks passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
