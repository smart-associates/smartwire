"""Offline regression test for #810: a VARBINARY column is emitted as base64
text with the schema {type: [string, null], contentEncoding: base64}, and
BYTEINT is an integer. The tap does not stop. No appliance.
Run (from smartwire-drivers): python3 smartwire-singer/test/binary_810_test.py
"""
import base64
import io
import json
import os
import sys
import tempfile
from contextlib import redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python-async"))
import smartwire_async  # noqa: E402
sys.path.insert(0, HERE)
from _fake_stream import FakeRowStream  # noqa: E402  (#991: the tap streams)

RAW = b"\x00\xff\x10abc"


class _Res:
    columns = [("ID", 23), ("B", 2500), ("V", 2568), ("T", 2568)]
    column_info = [smartwire_async.Column("ID", 23), smartwire_async.Column("B", 2500),
                   smartwire_async.Column("V", 2568, length=10),
                   smartwire_async.Column("T", 2568, length=3)]
    rows = [["1", "127", RAW, "X'00FF10'"], ["2", "-128", None, None]]


class _Conn:
    async def query(self, sql):
        return _Res()

    async def query_params(self, sql, params):
        return _Res()

    def stream(self, sql, params=None, fetch_size=1000, timeout=None):
        if params is not None:   # as smartwire_async 0.3.27 stream(sql, params)
            sql = smartwire_async._render_params(sql, params)
        return FakeRowStream(_Res.columns, _Res.rows, column_info=_Res.column_info)

    async def close(self):
        pass


async def _connect(**kw):
    return _Conn()


smartwire_async.connect = _connect
from smartwire_singer import tap  # noqa: E402

cfg = os.path.join(tempfile.mkdtemp(), "cfg.json")
with open(cfg, "w") as fh:
    json.dump({"host": "h", "database": "d", "user": "u", "streams": [
        {"stream": "s", "sql": "select * from t", "key_properties": ["ID"]}]}, fh)
buf = io.StringIO()
with redirect_stdout(buf):
    tap.main(["--config", cfg])
msgs = [json.loads(l) for l in buf.getvalue().splitlines()]
props = [m for m in msgs if m["type"] == "SCHEMA"][0]["schema"]["properties"]
assert props["V"] == {"type": ["string", "null"], "contentEncoding": "base64"}, props["V"]
assert props["B"]["type"] == ["integer", "null"], props["B"]
recs = [m["record"] for m in msgs if m["type"] == "RECORD"]
assert recs[0]["V"] == base64.b64encode(RAW).decode(), recs[0]
assert base64.b64decode(recs[0]["T"]) == b"\x00\xff\x10", recs[0]
assert recs[0]["B"] == 127 and recs[1]["B"] == -128 and recs[1]["V"] is None, recs
print("ok   VARBINARY base64, BYTEINT integer")
