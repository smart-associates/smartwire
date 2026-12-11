"""Offline test for #991: tap-smartwire reads the rows through
smartwire_async conn.stream() and emits each RECORD before it reads the
next row, so memory does not grow with the table. No appliance.
Run (from smartwire-drivers): python3 smartwire-singer/test/stream_991_test.py
"""
import io
import json
import os
import re
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, ".."))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python-async"))
import smartwire_async  # noqa: E402
from _fake_stream import FakeRowStream  # noqa: E402

LOG = []
COLS = [("ID", 23), ("TS", 1184)]
TABLE = [["1", "2024-05-01 10:00:00"], ["2", "2024-05-01 10:00:00"], ["3", "2024-05-02 11:00:00.5"]]
FAIL_AT = [None]


class _Conn:
    async def query(self, sql):
        LOG.append(("query", sql))
        if " LIMIT 0" not in sql:
            raise AssertionError("query() keeps every row in memory: %s" % sql)
        return type("R", (), {"columns": COLS, "rows": [], "column_info": []})()

    async def query_params(self, sql, params):
        raise AssertionError("query_params() keeps every row in memory")

    def stream(self, sql, fetch_size=1000, timeout=None):
        LOG.append(("stream", sql))
        rows = list(TABLE)
        m = re.search(r"WHERE TS >= '([^']*)' ORDER BY TS$", sql)
        if m:
            rows = [r for r in rows if r[1] is not None and r[1] >= m.group(1)]
        return FakeRowStream(COLS, rows, fail_at=FAIL_AT[0], log=LOG)

    async def close(self):
        LOG.append(("close",))


async def _connect(**kw):
    return _Conn()


smartwire_async.connect = _connect
from smartwire_singer import tap  # noqa: E402


class _Out(io.StringIO):
    def write(self, s):
        for line in s.splitlines():
            if line.strip():
                LOG.append(("emit", json.loads(line).get("type")))
        return super().write(s)


TMP = tempfile.mkdtemp()


def put(name, obj):
    path = os.path.join(TMP, name)
    with open(path, "w") as fh:
        json.dump(obj, fh)
    return path


def run(*argv):
    LOG.clear()
    out = _Out()
    real = sys.stdout
    sys.stdout = out
    err = None
    try:
        tap.main(list(argv))
    except Exception as e:
        err = e
    finally:
        sys.stdout = real
    return [json.loads(l) for l in out.getvalue().splitlines()], err


failures = 0


def check(label, cond, detail=""):
    global failures
    print(("ok   " if cond else "FAIL ") + label + ("" if cond else ": " + str(detail)))
    if not cond:
        failures += 1


CFG = put("cfg.json", {"host": "h", "database": "d", "user": "u", "streams": [
    {"stream": "inc", "table": "t", "key_properties": ["ID"], "replication_key": "TS"}]})

# 1. Each RECORD goes out before the next row is read.
msgs, err = run("--config", CFG)
check("full run: no error", err is None, repr(err))
seq = [e for e in LOG if e[0] in ("row", "emit")]
want = [("row", 1), ("emit", "SCHEMA"), ("emit", "RECORD"), ("row", 2), ("emit", "RECORD"),
        ("row", 3), ("emit", "RECORD"), ("emit", "STATE")]
check("SCHEMA after the first row; each RECORD before the next row", seq == want, seq)
check("rows read with conn.stream()", [e[0] for e in LOG if e[0] in ("stream", "query")]
      == ["stream"], LOG)
state = [m for m in msgs if m["type"] == "STATE"][-1]["value"]
check("bookmark is the last key", state["bookmarks"]["inc"]["replication_key_value"]
      == "2024-05-02 11:00:00.5", state)
check("stream closed before the connection",
      [e[0] for e in LOG if e[0] in ("aclose", "close")] == ["aclose", "close"], LOG)

# 2. Incremental: the bound bookmark is rendered by smartwire_async (quotes
#    doubled), with >= and ORDER BY.
st = put("st.json", {"bookmarks": {"inc": {"replication_key": "TS",
                                           "replication_key_value": "2024-05-02 11:00:00.5"}}})
msgs, err = run("--config", CFG, "--state", st)
sql = [e[1] for e in LOG if e[0] == "stream"][0]
check("incremental SQL", sql == "SELECT * FROM (SELECT * FROM t) _sw_inc WHERE TS >= "
      "'2024-05-02 11:00:00.5' ORDER BY TS", sql)
check("incremental reads from the bookmark on",
      [m["record"]["ID"] for m in msgs if m["type"] == "RECORD"] == [3], msgs)
st2 = put("st2.json", {"bookmarks": {"inc": {"replication_key": "TS",
                                            "replication_key_value": "x' OR '1'='1"}}})
run("--config", CFG, "--state", st2)
sql = [e[1] for e in LOG if e[0] == "stream"][0]
check("a quote in the bookmark is doubled", sql.endswith("WHERE TS >= 'x'' OR ''1''=''1' ORDER BY TS"),
      sql)

# 3. Zero rows: SCHEMA still goes out (columns arrive at the end), and the
#    old bookmark stays.
st3 = put("st3.json", {"bookmarks": {"inc": {"replication_key": "TS",
                                            "replication_key_value": "2030-01-01 00:00:00"}}})
msgs, err = run("--config", CFG, "--state", st3)
types = [m["type"] for m in msgs]
check("zero rows: SCHEMA and STATE, no RECORD", types == ["SCHEMA", "STATE"], types)
check("zero rows: bookmark kept", msgs[-1]["value"]["bookmarks"]["inc"]["replication_key_value"]
      == "2030-01-01 00:00:00", msgs[-1])

# 4. An error in the middle of the stream raises, and no STATE goes out
#    after it (a bookmark must never pass rows that were not sent).
FAIL_AT[0] = 2
msgs, err = run("--config", CFG)
FAIL_AT[0] = None
check("error in the middle raises", isinstance(err, smartwire_async.SmartWireError), repr(err))
check("error: no STATE", "STATE" not in [m["type"] for m in msgs], msgs)
check("error: stream closed, then connection",
      [e[0] for e in LOG if e[0] in ("aclose", "close")] == ["aclose", "close"], LOG)

# 5. A replication_key that is not a column raises.
BAD = put("bad.json", {"host": "h", "database": "d", "user": "u", "streams": [
    {"stream": "inc", "table": "t", "replication_key": "NOPE"}]})
msgs, err = run("--config", BAD)
check("unknown replication_key raises", isinstance(err, ValueError) and "NOPE" in str(err)
      and "is not a column of stream" in str(err), repr(err))
check("unknown replication_key: no RECORD", "RECORD" not in [m["type"] for m in msgs], msgs)

# 6. Discover reads the columns with LIMIT 0, never the rows.
msgs, err = run("--config", CFG, "--discover")
q = [e for e in LOG if e[0] in ("query", "stream")]
check("discover: one LIMIT 0 query, no stream", len(q) == 1 and q[0][0] == "query"
      and q[0][1].endswith(" LIMIT 0"), q)
check("discover: catalog has the stream", msgs and msgs[-1]["streams"][0]["stream"] == "inc", msgs)

print("%d failure(s)" % failures)
sys.exit(1 if failures else 0)
