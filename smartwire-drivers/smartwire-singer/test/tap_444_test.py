"""Offline regression test for #444 (tap). A fake connection gives the row
text that NPS sends. No appliance.
Run (from smartwire-drivers): python3 smartwire-singer/test/tap_444_test.py
"""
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

SQL = []


class _Res:
    def __init__(self, cols, rows):
        self.columns, self.rows = cols, rows


class _Conn:
    async def query(self, sql):
        return await self.query_params(sql, [])

    async def query_params(self, sql, params):
        return self._result(sql, params)

    def _result(self, sql, params):
        SQL.append((sql, params))
        return _Res([("ID", 23), ("TS", 1184), ("D", 1082), ("F", 701)],
                    [["1", "2020-02-29 12:00:00.5", "0044-03-15 BC", "NaN"],
                     ["2", "2026-12-08 23:17", "-043-03-15", "Infinity"],
                     ["4", None, "2020-01-01", "1.5"]])

    def stream(self, sql, params=None, fetch_size=1000, timeout=None):
        if params is not None:   # as smartwire_async 0.3.27 stream(sql, params)
            sql = smartwire_async._render_params(sql, params)
        res = self._result(sql, [])
        return FakeRowStream(res.columns, res.rows)

    async def close(self):
        pass


async def _connect(**kw):
    return _Conn()


smartwire_async.connect = _connect
from smartwire_singer import tap  # noqa: E402

TMP = tempfile.mkdtemp()


def put(name, obj):
    path = os.path.join(TMP, name)
    with open(path, "w") as fh:
        json.dump(obj, fh)
    return path


def run(*argv):
    SQL.clear()
    buf = io.StringIO()
    with redirect_stdout(buf):
        tap.main(list(argv))
    text = buf.getvalue()
    for line in text.splitlines():      # strict JSON: no bare NaN
        json.loads(line, parse_constant=lambda c: (_ for _ in ()).throw(ValueError(c)))
    return [json.loads(l) for l in text.splitlines()]


CFG = put("cfg.json", {"host": "h", "database": "d", "user": "u", "streams": [
    {"stream": "x1", "table": "t", "key_properties": ["ID"], "replication_key": "ID"},
    {"stream": "x2", "table": "t2"}]})

# 1, 2, 4: TIMESTAMP format, NaN as null, ISO dates (BC as ISO 8601).
msgs = run("--config", CFG)
sch = [m for m in msgs if m["type"] == "SCHEMA"][0]
assert sch["schema"]["properties"]["TS"].get("format") == "date-time", sch
assert sch["key_properties"] == ["ID"], sch
recs = [m["record"] for m in msgs if m["type"] == "RECORD" and m["stream"] == "x1"]
assert recs[0]["F"] is None and recs[1]["F"] is None and recs[2]["F"] == 1.5, recs
assert recs[0]["TS"] == "2020-02-29T12:00:00.5" and recs[1]["TS"] == "2026-12-08T23:17:00", recs
assert recs[0]["D"] == "-0043-03-15" and recs[1]["D"] == "-0043-03-15", recs
assert recs[2]["D"] == "2020-01-01"

# 3: --state and --catalog; the bookmark is a cursor value.
st = [m for m in msgs if m["type"] == "STATE"][-1]["value"]
assert st["bookmarks"]["x1"] == {"replication_key": "ID", "replication_key_value": "4"}, st
STATE = put("state.json", st)
CAT = put("cat.json", {"streams": [
    {"tap_stream_id": "x1", "metadata": [{"breadcrumb": [], "metadata": {"selected": True}}]},
    {"tap_stream_id": "x2", "metadata": [{"breadcrumb": [], "metadata": {"selected": False}}]}]})
msgs = run("--config", CFG, "--catalog", CAT, "--state", STATE)
assert {m["stream"] for m in msgs if m["type"] == "SCHEMA"} == {"x1"}, msgs
# #991: the tap streams the rows; the bookmark is rendered as a literal.
assert SQL == [("SELECT * FROM (SELECT * FROM t\n) _sw_probe LIMIT 0", []),
               ("SELECT * FROM (SELECT * FROM t\n) _sw_inc WHERE ID >= '4' ORDER BY ID", [])], SQL
BAD = put("bad.json", {"streams": [{"tap_stream_id": "nope", "selected": True}]})
try:
    run("--config", CFG, "--catalog", BAD)
except ValueError as e:
    assert "nope" in str(e)
else:
    raise AssertionError("unknown catalog stream was skipped in silence")
disc = run("--config", CFG, "--discover")[-1]
assert disc["streams"][0]["key_properties"] == ["ID"], disc
print("ok tap_444")
