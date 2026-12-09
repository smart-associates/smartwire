"""Live: a BC DATE leaves the Airbyte source as ISO 8601 and loads back (issue #680).

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (default SWTEST),
SMARTWIRE_TEST_PORT (default 5480). Makes SW680_BC and SW680_DST, drops them.
Run from smartwire-drivers/smartwire-airbyte.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import asyncio
import io
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python-async"))
import smartwire_async  # noqa: E402
from smartwire_airbyte import connector as C  # noqa: E402


def capture(fn, *a):
    buf = io.StringIO()
    old = sys.stdout
    sys.stdout = buf
    try:
        rc = fn(*a)
    finally:
        sys.stdout = old
    return rc, [json.loads(l) for l in buf.getvalue().splitlines() if l.strip()]


async def sql(creds, *stmts, fetch=None):
    c = await smartwire_async.connect(**creds)
    try:
        for s in stmts:
            await c.execute(s)
        if fetch:
            return (await c.query(fetch)).rows
    finally:
        await c.close()


def run(host):
    creds = dict(host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
                 database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
                 user=os.environ["SMARTWIRE_TEST_USER"],
                 password=os.environ["SMARTWIRE_TEST_PASSWORD"])
    cfg = {**creds, "streams": [{"name": "SW680_BC",
                                 "sql": "select * from sw680_bc order by id"}]}
    drop = ("drop table sw680_bc if exists", "drop table sw680_dst if exists")
    try:
        asyncio.run(sql(creds, *drop, "create table sw680_bc (id int, d date)",
                        "insert into sw680_bc values (1, '0044-03-15 BC')",
                        "insert into sw680_bc values (2, '2026-02-03')"))
        _, cat = capture(C.cmd_discover, cfg)
        stream = cat[0]["catalog"]["streams"][0]
        assert stream["json_schema"]["properties"]["D"]["format"] == "date"
        configured = {"streams": [{"stream": {"name": "SW680_BC",
                                              "json_schema": stream["json_schema"]},
                                   "destination_sync_mode": "overwrite"}]}
        _, msgs = capture(C.cmd_read, cfg, configured, 1)
        recs = [m["record"]["data"] for m in msgs if m["type"] == "RECORD"]
        assert [r["D"] for r in recs] == ["-0043-03-15", "2026-02-03"], recs
        # NPS to NPS: the destination loads the ISO form back as the same BC date.
        wcat = {"streams": [{"stream": {"name": "SW680_DST",
                                        "json_schema": stream["json_schema"]},
                             "destination_sync_mode": "overwrite"}]}
        lines = io.StringIO("\n".join(
            json.dumps({"type": "RECORD", "record": {"stream": "SW680_DST",
                                                     "data": r, "emitted_at": 1}})
            for r in recs))
        rc, out = capture(C.cmd_write, cfg, wcat, lines)
        assert rc == 0, out
        rows = asyncio.run(sql(creds, fetch="select id, d::varchar(20) from sw680_dst order by id"))
        assert [tuple(r) for r in rows] == [(1, "0044-03-15 BC"), (2, "2026-02-03")], rows
    finally:
        asyncio.run(sql(creds, *drop))


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    bad = 0
    for n, h in enumerate(hosts, 1):
        try:
            run(h)
            print("host %d: ok" % n)
        except Exception as exc:  # report every host, then fail
            bad += 1
            print("host %d: FAIL %s: %s" % (n, type(exc).__name__, exc))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
