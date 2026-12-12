"""Offline regression test for #445 (source side). A fake connection
returns the row text that NPS sends. No appliance.
Run (from smartwire-drivers): python3 smartwire-airbyte/test/source_445_test.py
"""
import io
import json
import os
import sys
from contextlib import redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python-async"))
sys.path.insert(0, HERE)
from smartwire_airbyte import connector  # noqa: E402

N38 = "12345678901234567890123456789012345678"
N3810 = "1234567890123456789012345678.1234567890"
SEEN_SQL = []


class _Res:
    def __init__(self, cols, rows):
        self.columns, self.rows = cols, rows


class _Conn:
    async def query(self, sql):
        return self._result(sql)

    def _result(self, sql):
        SEEN_SQL.append(sql)
        if "missing_t" in sql:
            raise RuntimeError("Relation 'MISSING_T' does not exist")
        return _Res([("TS", 1184), ("N", 1700), ("M", 1700), ("F", 701)],
                    [["2020-02-29 12:00:00.5", N38, N3810, "NaN"],
                     [None, "-.5", "0", "Infinity"]])

    def stream(self, sql, params=None, fetch_size=1000, timeout=None):
        if params is not None:   # as smartwire_async 0.3.27 stream(sql, params)
            import smartwire_async
            sql = smartwire_async._render_params(sql, params)
        # #992: the read streams its rows.
        from _fake_stream import FakeRowStream
        r = self._result(sql)
        return FakeRowStream(r.columns, r.rows)

    async def close(self):
        pass


async def _fake_connect(cfg):
    return _Conn()


connector._connect = _fake_connect


def run(fn, *a):
    buf = io.StringIO()
    with redirect_stdout(buf):
        rc = fn(*a)
    return rc, [json.loads(l) for l in buf.getvalue().splitlines()], buf.getvalue()


CFG = {"streams": [{"name": "s1", "sql": "select * from t order by id limit 2;"}]}

# 1 + 4: TIMESTAMP gets date-time; discover wraps the SQL, no bare LIMIT.
rc, msgs, _ = run(connector.cmd_discover, CFG)
assert rc == 0, msgs
props = msgs[0]["catalog"]["streams"][0]["json_schema"]["properties"]
assert props["TS"].get("format") == "date-time", props["TS"]
assert SEEN_SQL[-1] == "SELECT * FROM (select * from t order by id limit 2\n) _sw_probe LIMIT 1", SEEN_SQL[-1]

# 2 + 5: NUMERIC exact, NaN/Infinity as null, output is strict JSON.
rc, msgs, text = run(connector.cmd_read, CFG, {"streams": [{"stream": {"name": "s1"}}]}, 1)
assert rc == 0
for line in text.splitlines():
    json.loads(line, parse_constant=lambda c: (_ for _ in ()).throw(ValueError(c)))
assert N38 in text and N3810 in text, text
recs = [m["record"]["data"] for m in msgs if m["type"] == "RECORD"]
assert recs[0]["TS"] == "2020-02-29T12:00:00.5", recs[0]
assert recs[0]["F"] is None and recs[1]["F"] is None, recs
assert recs[1]["N"] == -0.5 and recs[1]["M"] == 0, recs
assert json.loads(text.splitlines()[0], parse_int=str)["record"]["data"]["N"] == N38

# 3: an unknown stream fails the read with a TRACE error.
rc, msgs, _ = run(connector.cmd_read, CFG, {"streams": [{"stream": {"name": "typo"}}]}, 1)
assert rc == 1, (rc, msgs)
assert msgs[-1]["type"] == "TRACE" and "typo" in msgs[-1]["trace"]["error"]["message"]
assert not any(m["type"] == "RECORD" for m in msgs)

# 6: check probes each stream; a missing table fails the check.
rc, msgs, _ = run(connector.cmd_check, {"streams": [{"name": "x", "table": "missing_t"}]})
st = msgs[-1]["connectionStatus"]
assert st["status"] == "FAILED" and "missing_t" in st["message"].lower(), st
rc, msgs, _ = run(connector.cmd_discover, {"streams": [{"name": "x", "table": "missing_t"}]})
assert rc == 1 and msgs[-1]["type"] == "TRACE", msgs
print("ok source_445")
