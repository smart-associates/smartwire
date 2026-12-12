"""Offline regression test for #809: a VARBINARY column is emitted as a
base64 string with the schema {type: string, contentEncoding: base64}, and
BYTEINT is an integer. The rows are what NPS 11.2 gives: bytes on the table
path, the text X'00FF' on the no-FROM path. No appliance.
Run (from smartwire-drivers): python3 smartwire-airbyte/test/binary_809_test.py
"""
import base64
import io
import json
import os
import sys
from contextlib import redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python-async"))
sys.path.insert(0, HERE)
import smartwire_async as sa  # noqa: E402
from smartwire_airbyte import connector  # noqa: E402

RAW = b"\x00\xff\x10abc"


class _Res:
    def __init__(self):
        self.columns = [("ID", 23), ("B", 2500), ("V", 2568), ("T", 2568)]
        self.column_info = [sa.Column("ID", 23), sa.Column("B", 2500),
                            sa.Column("V", 2568, length=10), sa.Column("T", 2568, length=3)]
        self.rows = [["1", "127", RAW, "X'00FF10'"], ["2", "-128", None, None]]


class _Conn:
    def stream(self, sql, params=None, fetch_size=1000, timeout=None):
        if params is not None:   # as smartwire_async 0.3.27 stream(sql, params)
            sql = smartwire_async._render_params(sql, params)
        # #992: the read streams its rows.
        from _fake_stream import FakeRowStream
        r = _Res()
        return FakeRowStream(r.columns, r.rows, column_info=r.column_info)

    async def query(self, sql):
        return _Res()

    async def close(self):
        pass


async def _fake_connect(cfg):
    return _Conn()


connector._connect = _fake_connect
CFG = {"streams": [{"name": "s1", "sql": "select * from t order by id"}]}


def run(fn, *a):
    buf = io.StringIO()
    with redirect_stdout(buf):
        rc = fn(*a)
    return rc, [json.loads(l) for l in buf.getvalue().splitlines()]


rc, msgs = run(connector.cmd_discover, CFG)
assert rc == 0, msgs
props = msgs[0]["catalog"]["streams"][0]["json_schema"]["properties"]
assert props["V"] == {"type": ["null", "string"], "contentEncoding": "base64"}, props["V"]
assert props["B"]["type"] == ["null", "integer"], props["B"]

rc, msgs = run(connector.cmd_read, CFG, {"streams": [{"stream": {"name": "s1"}}]}, 1)
assert rc == 0, msgs
recs = [m["record"]["data"] for m in msgs if m["type"] == "RECORD"]
assert recs[0]["V"] == base64.b64encode(RAW).decode(), recs[0]
assert base64.b64decode(recs[0]["T"]) == b"\x00\xff\x10", recs[0]
assert recs[0]["B"] == 127 and recs[1]["B"] == -128 and recs[1]["V"] is None, recs
assert [m for m in msgs if m["type"] == "STATE"], "no STATE: the sync did not finish"
print("ok   VARBINARY base64, BYTEINT integer")
