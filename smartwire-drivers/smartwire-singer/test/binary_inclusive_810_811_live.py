"""Live: the tap emits VARBINARY as base64 (#810) and reads the rows with the
bookmark's key value again (#811).

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (default SWTEST). Makes the tables
T810_X and T811_X and drops them. Exit: 0 = pass, 1 = failed, 2 = no host set.
Run (from smartwire-drivers): python3 smartwire-singer/test/binary_inclusive_810_811_live.py
"""
import base64
import io
import json
import os
import sys
import tempfile
from contextlib import redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, ".."),
                os.path.join(HERE, "..", "..", "smartwire-python-async"),
                os.path.join(HERE, "..", "..", "smartwire-python", "driver-src")]
import smartwire  # noqa: E402
from smartwire_singer import tap  # noqa: E402

TMP = tempfile.mkdtemp()


def tap_run(cfg, state=None):
    paths = []
    for flag, name, obj in (("config", "cfg.json", cfg), ("state", "state.json", state)):
        if obj is None:
            continue
        paths += ["--" + flag, os.path.join(TMP, name)]
        with open(os.path.join(TMP, name), "w") as fh:
            json.dump(obj, fh)
    buf = io.StringIO()
    with redirect_stdout(buf):
        tap.main(paths)
    return [json.loads(l) for l in buf.getvalue().splitlines()]


def run(host):
    db = os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")
    user, pw = os.environ["SMARTWIRE_TEST_USER"], os.environ["SMARTWIRE_TEST_PASSWORD"]
    c = smartwire.connect(host=host, port=5480, database=db, user=user, password=pw,
                          logLevel=40)
    c.autocommit = True
    cur = c.cursor()
    base = {"host": host, "database": db, "user": user, "password": pw}
    for t in ("t810_x", "t811_x"):
        cur.execute("drop table %s if exists" % t)
    try:
        cur.execute("create table t810_x (id int, b byteint, v varbinary(10))")
        cur.execute("insert into t810_x values (1, 127, null)")
        cur.execute("update t810_x set v = ?", (b"\x00\xff\x10abc",))
        msgs = tap_run({**base, "streams": [{"stream": "t810_x", "key_properties": ["id"],
                                             "sql": "SELECT * FROM t810_x"}]})
        schema = [m for m in msgs if m["type"] == "SCHEMA"][0]["schema"]["properties"]
        assert schema["V"]["contentEncoding"] == "base64", schema
        rec = [m for m in msgs if m["type"] == "RECORD"][0]["record"]
        assert base64.b64decode(rec["V"]) == b"\x00\xff\x10abc" and rec["B"] == 127, rec

        cur.execute("create table t811_x (id int, ts timestamp, d date)")
        cur.execute("insert into t811_x values (1,'2024-05-01 10:00:00','2024-05-01')")
        cur.execute("insert into t811_x values (3,'2024-05-02 11:00:00.5','2024-05-02')")
        cfg = {**base, "streams": [{"stream": "t811_x", "key_properties": ["id"],
                                    "sql": "SELECT * FROM t811_x", "replication_key": "ts"}]}
        msgs = tap_run(cfg)
        state = [m for m in msgs if m["type"] == "STATE"][-1]["value"]
        cur.execute("insert into t811_x values (10,'2024-05-02 11:00:00.5','2024-05-02')")
        cur.execute("insert into t811_x values (11,'2024-05-03 00:00:00','2024-05-03')")
        msgs = tap_run(cfg, state)
        ids = sorted(m["record"]["ID"] for m in msgs if m["type"] == "RECORD")
        assert 10 in ids and 11 in ids, ids
    finally:
        for t in ("t810_x", "t811_x"):
            cur.execute("drop table %s if exists" % t)
        c.close()


hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
if not hosts:
    print("no SMARTWIRE_TEST_HOSTS")
    sys.exit(2)
for i, h in enumerate(hosts, 1):
    run(h)
    print("ok   live #810 #811 on host %d of %d" % (i, len(hosts)))
