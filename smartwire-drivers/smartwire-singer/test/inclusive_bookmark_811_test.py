"""Offline regression test for #811: an incremental run reads rows with a key
equal to the bookmark (WHERE key >= ?), so a row that arrives later with the
same key value is not lost. The target upserts on key_properties, so the
repeat is harmless. No appliance.
Run (from smartwire-drivers): python3 smartwire-singer/test/inclusive_bookmark_811_test.py
"""
import io
import json
import os
import re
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
TABLE = [("1", "2024-05-01 10:00:00"), ("2", "2024-05-01 10:00:00"),
         ("3", "2024-05-02 11:00:00.5"), ("4", None)]


class _Res:
    def __init__(self, cols, rows):
        self.columns, self.rows = cols, rows


class _Conn:
    """Runs the one WHERE the tap builds, on TABLE, as NPS would."""

    async def query(self, sql):
        return await self.query_params(sql, [])

    async def query_params(self, sql, params):
        return self._result(sql, params)

    def _result(self, sql, params):
        SQL.append((sql, params))
        rows = list(TABLE)
        if params:
            assert " WHERE TS >= ?" in sql, sql
            rows = [r for r in rows if r[1] is not None and r[1] >= params[0]]
        rows.sort(key=lambda r: (r[1] is not None, r[1] or ""))
        return _Res([("ID", 23), ("TS", 1184)], [list(r) for r in rows])

    def stream(self, sql, params=None, fetch_size=1000, timeout=None):
        if params is not None:   # as smartwire_async 0.3.27 stream(sql, params)
            sql = smartwire_async._render_params(sql, params)
        # #991: the tap streams; the bookmark arrives as a rendered literal.
        m = re.search(r" WHERE TS >= '([^']*)'", sql)
        res = self._result(sql.replace(m.group(0), " WHERE TS >= ?") if m else sql,
                           [m.group(1)] if m else [])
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
    buf = io.StringIO()
    with redirect_stdout(buf):
        tap.main(list(argv))
    return [json.loads(l) for l in buf.getvalue().splitlines()]


CFG = put("cfg.json", {"host": "h", "database": "d", "user": "u", "streams": [
    {"stream": "inc", "table": "t", "key_properties": ["ID"],
     "replication_key": "TS"}]})

msgs = run("--config", CFG)
ids = [m["record"]["ID"] for m in msgs if m["type"] == "RECORD"]
assert ids == [4, 1, 2, 3], ids   # run 1: every row, NULL key included
state = [m for m in msgs if m["type"] == "STATE"][-1]["value"]
assert state["bookmarks"]["inc"]["replication_key_value"] == "2024-05-02 11:00:00.5", state

# A row with the bookmark's key value arrives after run 1.
TABLE.append(("10", "2024-05-02 11:00:00.5"))
TABLE.append(("11", "2024-05-03 00:00:00"))
msgs = run("--config", CFG, "--state", put("st.json", state))
ids = [m["record"]["ID"] for m in msgs if m["type"] == "RECORD"]
assert 10 in ids and 11 in ids, ids   # id 10 was lost with ">"
assert SQL[-1][0].endswith("WHERE TS >= ? ORDER BY TS"), SQL[-1]
print("ok   incremental bookmark is inclusive: the same-key row is read")
