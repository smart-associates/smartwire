"""Offline regression test for #445 (destination side). A fake connection
records the SQL. No appliance.
Run (from smartwire-drivers): python3 smartwire-airbyte/test/destination_445_test.py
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
import _fake_bulk  # noqa: E402  (the bulk load of smartwire_async, faked)
from smartwire_airbyte import connector  # noqa: E402

LOG = []
_fake_bulk.install()
EXISTING = set()
COLUMNS = {}


class _Res:
    def __init__(self, rows, count=-1):
        self.columns, self.rows, self.update_count = [], rows, count


class _Conn:
    transaction_failed = False

    async def execute(self, sql):
        LOG.append(sql)

    async def query(self, sql):
        LOG.append(sql)
        # INSERT ... SELECT from a stage: the row count of the last load.
        return _Res([], len(_fake_bulk.LOADS[-1][1]) if _fake_bulk.LOADS else 0)

    async def query_params(self, sql, params):
        LOG.append((sql, params))
        if "_v_relation_column" in sql:
            return _Res([[c] for c in COLUMNS.get(params[0].upper(), ["a"])])
        if "_v_table" in sql:
            return _Res([["1"]] if params[0].upper() in EXISTING else [])
        return _Res([])

    async def close(self):
        pass


async def _fake_connect(cfg):
    return _Conn()


connector._connect = _fake_connect


def write(props, records, mode="overwrite"):
    LOG.clear()
    _fake_bulk.reset()
    cat = {"streams": [{"stream": {"name": "s1", "json_schema": {"properties": props}},
                        "destination_sync_mode": mode}]}
    lines = io.StringIO("\n".join(json.dumps(r) if isinstance(r, dict) else r
                                  for r in records))
    buf = io.StringIO()
    with redirect_stdout(buf):
        rc = connector.cmd_write({}, cat, lines)
    return rc, [json.loads(l) for l in buf.getvalue().splitlines()]


def rec(data, stream="s1"):
    return {"type": "RECORD", "record": {"stream": stream, "data": data}}


def inserts():
    # The rows that reached load_rows, as text.
    return [r for _, rows in _fake_bulk.LOADS for r in rows]


S = {"type": ["null", "string"]}
# 7. Five string columns fit in one NPS row.
props = {f"c{i}": S for i in range(5)}
rc, _ = write(props, [])
create = [x for x in LOG if isinstance(x, str) and x.startswith("CREATE")][0]
assert "nvarchar(4000)" not in create and "nvarchar(3000)" in create, create

# 8. ISO 8601 date-time with Z and with an offset.
TSP = {"ts": {"type": ["null", "string"], "format": "date-time"}}
rc, _ = write(TSP, [rec({"ts": "2020-02-29T12:00:00.5Z"}),
                    rec({"ts": "2020-02-29T12:00:00+02:00"})])
assert rc == 0
assert inserts() == [["2020-02-29 12:00:00.5"], ["2020-02-29 10:00:00"]], inserts()

# 9. A number that NUMERIC(38,10) cannot hold fails loudly; exact digits kept.
NP = {"n": {"type": ["null", "number"]}}
rc, msgs = write(NP, ['{"type":"RECORD","record":{"stream":"s1","data":{"n":1234567890123456789012345678.1234567890}}}'])
assert rc == 0 and inserts()[0][0] == "1234567890123456789012345678.1234567890", (inserts(), msgs)
rc, msgs = write(NP, [rec({"n": 1.23456789012345678e-12})])
assert rc == 1 and msgs[-1]["type"] == "TRACE" and "decimal places" in msgs[-1]["trace"]["error"]["message"]
assert "ROLLBACK" in LOG and "COMMIT" not in LOG

# 10. RECORD for a stream not in the catalog fails.
rc, msgs = write(S and {"a": S}, [rec({"a": "x"}, stream="other")])
assert rc == 1 and "other" in msgs[-1]["trace"]["error"]["message"], msgs

# 11. One transaction; a long value fails without its text; STATE after COMMIT.
rc, msgs = write({"a": {"type": "string", "maxLength": 5}},
                 [rec({"a": "abc"}), rec({"a": "SECRET" * 100})])
assert rc == 1 and "SECRET" not in json.dumps(msgs), msgs
assert LOG[0] == "BEGIN" and "ROLLBACK" in LOG and "COMMIT" not in LOG
rc, msgs = write({"a": S}, [rec({"a": "abc"}), {"type": "STATE", "state": {"data": {}}}])
assert rc == 0 and LOG[-1] == "COMMIT" and msgs[-1]["type"] == "STATE", (LOG, msgs)

# Sync modes: append to an existing table checks its columns, no DROP;
# an unknown mode fails before any change.
EXISTING.add("S1")
rc, _ = write({"a": S}, [rec({"a": "x"})], mode="append")
assert rc == 0 and not any(isinstance(x, str) and x.startswith(("DROP", "CREATE")) for x in LOG), LOG
assert any(isinstance(x, tuple) and "_v_relation_column" in x[0] for x in LOG), LOG
rc, _ = write({"a": S}, [rec({"a": "x"})], mode="overwrite")
assert any(isinstance(x, str) and x == "DROP TABLE s1" for x in LOG)
rc, msgs = write({"a": S}, [rec({"a": "x"})], mode="append_dedup")
assert rc == 1 and not inserts()
print("ok destination_445")
