"""Offline test for #992: the Airbyte source reads incremental streams
from the saved cursor (per-stream STATE) and streams every read through
smartwire_async conn.stream(). No appliance.
Run (from smartwire-drivers): python3 smartwire-airbyte/test/incremental_992_test.py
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
from smartwire_airbyte import connector  # noqa: E402

LOG = []
COLS = [("ID", 23), ("TS", 1184)]
TABLE = [["4", None], ["1", "2024-05-01 10:00:00"], ["2", "2024-05-01 10:00:00"],
         ["3", "2024-05-02 11:00:00.5"]]
FAIL_AT = [None]
NULLS_LAST = [False]


class _Conn:
    async def query(self, sql):
        LOG.append(("query", sql))
        if not sql.endswith(" LIMIT 0") and not sql.endswith(" LIMIT 1"):
            raise AssertionError("query() keeps every row in memory: %s" % sql)
        return type("R", (), {"columns": COLS, "rows": [], "column_info": []})()

    def stream(self, sql, params=None, fetch_size=1000, timeout=None):
        if params is not None:   # as smartwire_async 0.3.27 stream(sql, params)
            sql = smartwire_async._render_params(sql, params)
        LOG.append(("stream", sql))
        rows = list(TABLE)
        m = re.search(r"""WHERE "TS" >= '([^']*)'""", sql)
        if m:
            rows = [r for r in rows if r[1] is not None and r[1] >= m.group(1)]
        if 'ORDER BY "TS"' in sql:
            rows.sort(key=lambda r: (r[1] is not None, r[1] or ""))   # NPS: NULL first
            if NULLS_LAST[0]:
                rows = [r for r in rows if r[1] is not None] + [r for r in rows if r[1] is None]
        return FakeRowStream(COLS, rows, fail_at=FAIL_AT[0], log=LOG)

    async def close(self):
        LOG.append(("close",))


async def _fake_connect(cfg):
    return _Conn()


connector._connect = _fake_connect


class _Out(io.StringIO):
    def write(self, s):
        for line in s.splitlines():
            if line.strip():
                LOG.append(("emit", json.loads(line).get("type")))
        return super().write(s)


def run(fn, *a):
    LOG.clear()
    out = _Out()
    real = sys.stdout
    sys.stdout = out
    try:
        rc = fn(*a)
    finally:
        sys.stdout = real
    return rc, [json.loads(l) for l in out.getvalue().splitlines()]


failures = 0


def check(label, cond, detail=""):
    global failures
    print(("ok   " if cond else "FAIL ") + label + ("" if cond else ": " + str(detail)))
    if not cond:
        failures += 1


CFG = {"streams": [{"name": "s1", "sql": "select * from t;", "cursor_field": "TS"}]}
INC = {"streams": [{"stream": {"name": "s1"}, "sync_mode": "incremental", "cursor_field": ["TS"]}]}
FULL = {"streams": [{"stream": {"name": "s1"}, "sync_mode": "full_refresh"}]}


def records(msgs):
    return [m["record"]["data"]["ID"] for m in msgs if m["type"] == "RECORD"]


def state(msgs):
    st = [m for m in msgs if m["type"] == "STATE"]
    return st[-1]["state"] if st else None


def stream_sql():
    return [e[1] for e in LOG if e[0] == "stream"]


# 1. First incremental run: all rows in cursor order; STATE per stream with
#    the cursor of the last row.
rc, msgs = run(connector.cmd_read, CFG, INC, 1)
check("first run ok", rc == 0, msgs)
check("first run SQL", stream_sql() == ['SELECT * FROM (select * from t\n) _sw_inc ORDER BY "TS"'],
      stream_sql())
check("first run reads every row, NULL cursor first", records(msgs) == [4, 1, 2, 3], records(msgs))
want = {"type": "STREAM", "stream": {"stream_descriptor": {"name": "s1"},
                                     "stream_state": {"cursor_field": ["TS"],
                                                      "cursor": "2024-05-02 11:00:00.5"}}}
check("STATE is per stream with the cursor", state(msgs) == want, state(msgs))
seq = [e for e in LOG if e[0] in ("row", "emit")]
check("each RECORD before the next row is read",
      seq[:4] == [("row", 1), ("emit", "RECORD"), ("row", 2), ("emit", "RECORD")], seq)
check("stream closed before the connection",
      [e[0] for e in LOG if e[0] in ("aclose", "close")] == ["aclose", "close"], LOG)

# 2. Next run with the saved state (the per-stream list that Airbyte sends):
#    ">=" from the cursor, the value bound by smartwire_async.
saved = [{"type": "STREAM", "stream": {"stream_descriptor": {"name": "s1"},
                                       "stream_state": {"cursor_field": ["TS"],
                                                        "cursor": "2024-05-01 10:00:00"}}}]
rc, msgs = run(connector.cmd_read, CFG, INC, 1, saved)
check("resume SQL", stream_sql() == ['SELECT * FROM (select * from t\n) _sw_inc WHERE "TS" >= '
                                     "'2024-05-01 10:00:00' ORDER BY \"TS\""], stream_sql())
check("resume reads from the cursor on (>=)", records(msgs) == [1, 2, 3], records(msgs))
rc, msgs = run(connector.cmd_read, CFG, INC, 1, [{"type": "STATE", "state": saved[0]}])
check("state inside an AirbyteMessage", records(msgs) == [1, 2, 3], records(msgs))
rc, msgs = run(connector.cmd_read, CFG, INC, 1,
               {"data": {"s1": {"cursor_field": ["TS"], "cursor": "2024-05-02 11:00:00.5"}}})
check("legacy state form", records(msgs) == [3], records(msgs))
quote = [{"type": "STREAM", "stream": {"stream_descriptor": {"name": "s1"},
                                       "stream_state": {"cursor_field": ["TS"],
                                                        "cursor": "x' OR '1'='1"}}}]
run(connector.cmd_read, CFG, INC, 1, quote)
check("a quote in the cursor is doubled", stream_sql()[0].endswith(
    "WHERE \"TS\" >= 'x'' OR ''1''=''1' ORDER BY \"TS\""), stream_sql())

# 3. A state of another cursor_field, or of another stream, is not used.
other = [{"type": "STREAM", "stream": {"stream_descriptor": {"name": "s2"},
                                       "stream_state": {"cursor_field": ["TS"], "cursor": "9"}}},
         {"type": "STREAM", "stream": {"stream_descriptor": {"name": "s1"},
                                       "stream_state": {"cursor_field": ["ID"], "cursor": "3"}}}]
rc, msgs = run(connector.cmd_read, CFG, INC, 1, other)
check("other cursor_field or stream: full read", "WHERE" not in stream_sql()[0]
      and records(msgs) == [4, 1, 2, 3], (stream_sql(), records(msgs)))

# 4. No new row: the saved cursor stays.
late = [{"type": "STREAM", "stream": {"stream_descriptor": {"name": "s1"},
                                      "stream_state": {"cursor_field": ["TS"],
                                                       "cursor": "2030-01-01 00:00:00"}}}]
rc, msgs = run(connector.cmd_read, CFG, INC, 1, late)
check("no new row: cursor kept", records(msgs) == []
      and state(msgs)["stream"]["stream_state"]["cursor"] == "2030-01-01 00:00:00", msgs)

# 4b. A NULL cursor in the last row never replaces the cursor (a database
#     that sorts NULL last).
NULLS_LAST[0] = True
rc, msgs = run(connector.cmd_read, CFG, INC, 1)
NULLS_LAST[0] = False
check("NULL cursor in the last row: cursor of the last non-NULL row",
      state(msgs)["stream"]["stream_state"].get("cursor") == "2024-05-02 11:00:00.5", state(msgs))

# 5. cursor_field matches the column with no regard to case, and the
#    catalog value wins over the config default.
inc_lower = {"streams": [{"stream": {"name": "s1"}, "sync_mode": "incremental",
                          "cursor_field": ["ts"]}]}
rc, msgs = run(connector.cmd_read, {"streams": [{"name": "s1", "sql": "select * from t"}]},
               inc_lower, 1)
check("cursor_field ts finds column TS", rc == 0 and stream_sql()[0].endswith('ORDER BY "TS"'),
      (msgs, stream_sql()))

# 6. A bad cursor_field fails before any row.
for bad in (["NOPE"], ["TS", "ID"], [], None, "TS"):
    cat = {"streams": [{"stream": {"name": "s1"}, "sync_mode": "incremental",
                        "cursor_field": bad}]}
    rc, msgs = run(connector.cmd_read, {"streams": [{"name": "s1", "sql": "select * from t"}]},
                   cat, 1)
    check("cursor_field %r: TRACE error, no RECORD, no STATE" % (bad,), rc == 1
          and msgs[-1]["type"] == "TRACE" and "cursor_field" in msgs[-1]["trace"]["error"]["message"]
          and not [m for m in msgs if m["type"] in ("RECORD", "STATE")], msgs)

# 7. An error in the middle of the stream: rc 1, no STATE after it.
FAIL_AT[0] = 2
rc, msgs = run(connector.cmd_read, CFG, INC, 1)
FAIL_AT[0] = None
check("error in the middle: TRACE, no STATE", rc == 1 and msgs[-1]["type"] == "TRACE"
      and not [m for m in msgs if m["type"] == "STATE"], msgs)
check("error: stream closed, then connection",
      [e[0] for e in LOG if e[0] in ("aclose", "close")] == ["aclose", "close"], LOG)

# 8. full_refresh: plain SQL, streamed; STATE per stream with the row count.
rc, msgs = run(connector.cmd_read, CFG, FULL, 1)
check("full_refresh SQL unchanged", stream_sql() == ["select * from t;"], stream_sql())
check("full_refresh STATE", state(msgs) == {"type": "STREAM", "stream": {
    "stream_descriptor": {"name": "s1"}, "stream_state": {"rows": 4}}}, state(msgs))

# 9. spec and discover offer incremental.
rc, msgs = run(connector.cmd_spec)
check("spec: supportsIncremental", msgs[0]["spec"]["supportsIncremental"] is True, msgs)
rc, msgs = run(connector.cmd_discover, CFG)
st = msgs[-1]["catalog"]["streams"][0]
check("discover: incremental, default_cursor_field", st["supported_sync_modes"]
      == ["full_refresh", "incremental"] and st["default_cursor_field"] == ["TS"]
      and st["source_defined_cursor"] is False, st)

# 10. main read --state passes the state file.
with tempfile.TemporaryDirectory() as d:
    paths = {}
    for k, v in (("config", CFG), ("catalog", INC), ("state", saved)):
        paths[k] = os.path.join(d, k + ".json")
        with open(paths[k], "w") as fh:
            json.dump(v, fh)
    rc, msgs = run(connector.main, ["read", "--config", paths["config"], "--catalog",
                                    paths["catalog"], "--state", paths["state"]])
check("main read --state resumes", rc == 0 and records(msgs) == [1, 2, 3], msgs)

# 11. The cursor column guards (#992 review W-S3). The name of the column
#     goes into the SQL text: a server column name that is not a plain
#     identifier is refused, never quoted as it is. Two columns with the
#     same name (in another case) are refused, never the first one taken.
#     A FLOAT or DOUBLE cursor is refused: its text is rounded, so a
#     ">=" from the saved cursor can skip rows.
NOSQL = {"streams": [{"name": "s1", "sql": "select * from t"}]}


def bad_cursor(cols, cursor):
    global COLS
    old, COLS = COLS, cols
    try:
        cat = {"streams": [{"stream": {"name": "s1"}, "sync_mode": "incremental",
                            "cursor_field": [cursor]}]}
        return run(connector.cmd_read, NOSQL, cat, 1)
    finally:
        COLS = old


rc, msgs = bad_cursor([("ID", 23), ('A"B', 1184)], 'a"b')
check("cursor column with a quote in its name: refused, no stream", rc == 1
      and "unsafe identifier" in msgs[-1]["trace"]["error"]["message"] and not stream_sql(),
      (msgs, stream_sql()))
rc, msgs = bad_cursor([("TS", 1184), ("ts", 1184)], "TS")
check("two columns match the cursor_field: refused, no stream", rc == 1
      and "is not one column" in msgs[-1]["trace"]["error"]["message"] and not stream_sql(),
      (msgs, stream_sql()))
for oid in (700, 701):
    rc, msgs = bad_cursor([("ID", 23), ("F", oid)], "F")
    check("FLOAT cursor (OID %d): refused with a clear error, no stream" % oid, rc == 1
          and "FLOAT" in msgs[-1]["trace"]["error"]["message"] and not stream_sql(),
          (msgs, stream_sql()))

# 12. Stream SQL that ends with a -- comment: the ")" of each wrap is on a
#     new line, so the comment does not hide it.
import re as _re2  # noqa: E402
CMT = {"streams": [{"name": "s1", "sql": "select * from t -- note", "cursor_field": "TS"}]}
rc, msgs = run(connector.cmd_read, CMT, INC, 1)
sent = [e[1] for e in LOG if e[0] in ("query", "stream")]
rc2, _ = run(connector.cmd_discover, CMT)
sent += [e[1] for e in LOG if e[0] in ("query", "stream")]
check("trailing -- comment: every wrap keeps its alias", rc == 0 and rc2 == 0 and len(sent) == 3
      and all(_re2.search(r"\) _sw_(probe|inc)", _re2.sub(r"--[^\n]*", "", q)) for q in sent),
      sent)

# 13. A value that does not convert: the TRACE names the stream and the
#     column, never the value (it goes to the platform logs).
TABLE.append(["SECRET4711", "2024-06-01 00:00:00"])
rc, msgs = run(connector.cmd_read, CFG, FULL, 1)
TABLE.pop()
check("bad INT value: TRACE names the column, no value", rc == 1
      and "column ID" in msgs[-1]["trace"]["error"]["message"]
      and "SECRET4711" not in json.dumps(msgs), msgs[-1:])
for oid, v in ((23, "SECRET4711"), (701, "SECRET4711"), (1700, "SECRET4711"),
               (1082, "-SECRET4711-01-01"), (2568, "X'SECRET4711'")):
    try:
        connector._record_data("s1", ["C"], [oid], [v])
        e = None
    except ValueError as x:
        e = x
    check("bad value of OID %d: refused with no value" % oid, e is not None
          and "4711" not in str(e) and e.__cause__ is None and e.__suppress_context__, repr(e))

# 14. SIGTERM: cancel and drain before the close. The test runs the
#     connector in child processes against a fake server; it lives in its
#     own file and runs from here, in the CI step of this file.
import subprocess  # noqa: E402
r = subprocess.run([sys.executable, os.path.join(HERE, "sigterm_992_test.py")],
                   capture_output=True, text=True, timeout=300)
print(r.stdout, end="")
check("sigterm_992_test passes", r.returncode == 0, r.stderr[-2000:])

print("%d failure(s)" % failures)
sys.exit(1 if failures else 0)
