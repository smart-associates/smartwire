"""Live: the catalog extension (CATALOG-AND-LOAD.md sections 3 to 5).

On each host of SMARTWIRE_TEST_HOSTS: call each new function once, render
the DDL of one test external table (ICX_PYASYNC_E1), run export_ddl on its
schema with a filter, and drop the test objects. The objects live in the
default schema of the test user, in the database SMARTWIRE_TEST_DB.

Environment: SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB. Run: python3 test/catalog_ext_live.py
"""
import asyncio
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, os.pardir))
import smartwire_async as sa  # noqa: E402
from smartwire_async import catalog  # noqa: E402

NAME = "ICX_PYASYNC_E1"


async def one(host):
    conn = await sa.connect(host=host, database=os.environ["SMARTWIRE_TEST_DB"],
                            user=os.environ["SMARTWIRE_TEST_USER"],
                            password=os.environ["SMARTWIRE_TEST_PASSWORD"])
    try:
        schema = (await conn.query("SELECT CURRENT_SCHEMA")).rows[0][0]
        print("version", await catalog.server_version(conn), "schema", schema)
        await conn.query("DROP TABLE %s IF EXISTS" % NAME)
        await conn.query("CREATE EXTERNAL TABLE %s (ID INTEGER, TXT VARCHAR(20)) USING "
                         "(DATAOBJECT ('/tmp/icx_pyasync_e1.dat') DELIMITER '|' NULLVALUE '' "
                         "MAXERRORS 3 FILLRECORD TRUE)" % NAME)
        calls = [("table_sizes", catalog.table_sizes(conn, NAME)),
                 ("sessions", catalog.sessions(conn)),
                 ("running_queries", catalog.running_queries(conn)),
                 ("query_history", catalog.query_history(conn)),
                 ("users", catalog.users(conn)),
                 ("groups", catalog.groups(conn)),
                 ("group_members", catalog.group_members(conn)),
                 ("functions", catalog.functions(conn, "ICX%")),
                 ("aggregates", catalog.aggregates(conn, "ICX%")),
                 ("objects", catalog.objects(conn, NAME)),
                 ("external_table", catalog.external_table(conn, NAME, schema))]
        for key, coro in calls:
            rows = await coro
            print("ok %-16s %d row(s)" % (key, len(rows)))
        assert len(await catalog.objects(conn, NAME)) == 1
        assert (await catalog.external_table(conn, NAME, schema))[0]["maxerrors"] is not None
        stmts = await catalog.ddl_statements(conn, "external_table", NAME, schema)
        print("DDL:", *stmts, sep="\n")
        exp = await catalog.export_ddl(conn, schema, objects=["External_Table"])
        assert any(NAME in s for s in exp), exp
        print("ok export_ddl: %d statement(s)" % len(exp))
        for bad, exc in (("NO_SUCH_SCHEMA_ICX", catalog.ObjectNotFoundError),):
            try:
                await catalog.export_ddl(conn, bad)
            except exc as e:
                print("ok not found:", e)
            else:
                raise AssertionError("no error for a missing schema")
        # Round trip: drop, run the DDL, compare the options.
        before = await catalog.external_table(conn, NAME, schema)
        await conn.query("DROP TABLE %s" % NAME)
        for s in stmts:
            await conn.query(s)
        after = await catalog.external_table(conn, NAME, schema)
        assert before == after, (before, after)
        print("ok round trip: the options are equal")
    finally:
        try:
            await conn.query("DROP TABLE %s IF EXISTS" % NAME)
        finally:
            await conn.close()


async def main():
    for host in os.environ["SMARTWIRE_TEST_HOSTS"].split(","):
        await one(host.strip())
    print("catalog_ext_live: pass")

asyncio.run(main())
