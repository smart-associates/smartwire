"""Live: a VARBINARY column syncs as base64 and BYTEINT as integer (#809).

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (default SWTEST). Makes the table
T809_X and drops it. Exit: 0 = pass, 1 = failed, 2 = no host set.
Run (from smartwire-drivers): python3 smartwire-airbyte/test/binary_809_live.py
"""
import base64
import io
import json
import os
import sys
from contextlib import redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, ".."),
                os.path.join(HERE, "..", "..", "smartwire-python-async"),
                os.path.join(HERE, "..", "..", "smartwire-python", "driver-src")]
import smartwire  # noqa: E402
from smartwire_airbyte import connector  # noqa: E402


def run_cmd(fn, *a):
    buf = io.StringIO()
    with redirect_stdout(buf):
        rc = fn(*a)
    return rc, [json.loads(l) for l in buf.getvalue().splitlines()]


def run(host):
    db = os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")
    user, pw = os.environ["SMARTWIRE_TEST_USER"], os.environ["SMARTWIRE_TEST_PASSWORD"]
    c = smartwire.connect(host=host, port=5480, database=db, user=user, password=pw,
                          logLevel=40)
    c.autocommit = True
    cur = c.cursor()
    cur.execute("drop table t809_x if exists")
    try:
        cur.execute("create table t809_x (id int, b byteint, v varbinary(10))")
        cur.execute("insert into t809_x values (1, 127, null)")
        cur.execute("insert into t809_x values (2, 5, null)")
        cur.execute("update t809_x set v = ? where id = 1", (b"\x00\xff\x10abc",))
        cfg = {"host": host, "database": db, "user": user, "password": pw,
               "streams": [{"name": "t809_x", "sql": "SELECT * FROM t809_x ORDER BY id"}]}
        rc, msgs = run_cmd(connector.cmd_discover, cfg)
        assert rc == 0, msgs
        props = msgs[0]["catalog"]["streams"][0]["json_schema"]["properties"]
        assert props["V"]["contentEncoding"] == "base64", props
        assert props["B"]["type"] == ["null", "integer"], props
        rc, msgs = run_cmd(connector.cmd_read, cfg, {"streams": [{"stream": {"name": "t809_x"}}]}, 1)
        assert rc == 0, msgs
        recs = [m["record"]["data"] for m in msgs if m["type"] == "RECORD"]
        assert base64.b64decode(recs[0]["V"]) == b"\x00\xff\x10abc" and recs[1]["V"] is None, recs
        assert recs[0]["B"] == 127, recs
    finally:
        cur.execute("drop table t809_x if exists")
        c.close()


hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
if not hosts:
    print("no SMARTWIRE_TEST_HOSTS")
    sys.exit(2)
for i, h in enumerate(hosts, 1):
    run(h)
    print("ok   live #809 on host %d of %d" % (i, len(hosts)))
