"""Offline test: the Airbyte destination loads the records with the bulk load
of smartwire_async (contract 7.1, 7.5). The load itself (file format, escape
rules, reject report) has its own tests in smartwire-python-async. These tests
check the boundary: what the destination hands to load_rows, and what it does
with the answer. No appliance.
Run (from smartwire-drivers): python3 smartwire-airbyte/test/destination_bulk_992_test.py
"""
import io
import json
import os
import sys
import tempfile
from contextlib import redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, ".."))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python-async"))
import _fake_bulk  # noqa: E402
import smartwire_async  # noqa: E402
from smartwire_airbyte import connector  # noqa: E402

_fake_bulk.install()
LOG, CFGS = [], []
EXISTING = {}
MODE = {"stmt_fail": None}
SECRET = "SECRET-4711"


class _Res:
    def __init__(self, count=-1):
        self.columns, self.rows, self.update_count = [], [], count


class _Conn:
    _failed = False

    @property
    def transaction_failed(self):
        return self._failed

    async def execute(self, sql):
        LOG.append(sql)

    async def query(self, sql):
        LOG.append(sql)
        if MODE["stmt_fail"]:
            self._failed = True
            raise smartwire_async.SmartWireError(MODE["stmt_fail"])
        if sql.startswith("INSERT"):
            n = len(_fake_bulk.LOADS[-1][1]) if _fake_bulk.LOADS else 0
            return _Res(n - _fake_bulk.MODE["insert_off"])
        return _Res()

    async def query_params(self, sql, params):
        LOG.append((sql, params))
        res = _Res()
        if "_v_relation_column" in sql:
            res.rows = [[c] for c in EXISTING[params[0].upper()]]
        elif "_v_table" in sql and params[0].upper() in EXISTING:
            res.rows = [["1"]]
        return res

    async def close(self):
        pass


_fake_bulk.MODE.setdefault("insert_off", 0)


async def _fake_connect(cfg):
    CFGS.append(cfg)
    return _Conn()


connector._connect = _fake_connect
failures = 0


def check(label, cond, detail=""):
    global failures
    print(("ok   " if cond else "FAIL ") + label + ("" if cond else ": " + str(detail)))
    if not cond:
        failures += 1


def write(props, records, cfg=None, mode="append"):
    LOG.clear()
    CFGS.clear()
    _fake_bulk.reset()
    cat = {"streams": [{"stream": {"name": "s1", "json_schema": {"properties": props}},
                        "destination_sync_mode": mode}]}
    lines = io.StringIO("\n".join(json.dumps(r) if isinstance(r, dict) else r for r in records))
    buf = io.StringIO()
    with redirect_stdout(buf):
        rc = connector.cmd_write(cfg or {}, cat, lines)
    return rc, [json.loads(l) for l in buf.getvalue().splitlines()]


def rec(data):
    return {"type": "RECORD", "record": {"stream": "s1", "data": data}}


def rows():
    return [r for _, batch in _fake_bulk.LOADS for r in batch]


def trace(msgs):
    return msgs[-1]["trace"]["error"]["message"] if msgs and msgs[-1]["type"] == "TRACE" else ""


S = {"type": ["null", "string"]}
I = {"type": ["null", "integer"]}
N = {"type": ["null", "number"]}
D = {"type": ["null", "string"], "format": "date"}
T = {"type": ["null", "string"], "format": "date-time"}

# 1. Plain columns: the rows go to load_rows with quoted upper-case names,
#    into the existing table (create never), inside the open transaction.
rc, msgs = write({"id": I, "s": S}, [rec({"id": 1, "s": "a"}), rec({"id": 2}),
                                     {"type": "STATE", "state": {"data": {"x": 1}}}])
call = _fake_bulk.CALLS[0] if _fake_bulk.CALLS else {}
check("rows to load_rows: names, create never, max_errors 0", rc == 0
      and call.get("table") == "s1" and call.get("columns") == ['"id"', '"s"']
      and call.get("create") == "never" and call.get("max_errors") == 0, (call, trace(msgs)))
check("load_rows runs inside the transaction", call.get("in_tx") is True and LOG[0] == "BEGIN", call)
check("rows as text; a missing key is NULL", rows() == [["1", "a"], ["2", None]], rows())
check("STATE echoed after COMMIT", LOG[-1] == "COMMIT" and msgs[-1]["type"] == "STATE", (LOG, msgs))
check("CREATE TABLE keeps the source case of the columns",
      any(isinstance(x, str) and x.startswith("CREATE TABLE s1") and '"id" bigint' in x
          and '"s" nvarchar' in x for x in LOG), LOG)
check("no INSERT ... VALUES and no EXTERNAL statement of its own",
      not any("VALUES" in str(x) or "EXTERNAL" in str(x) for x in LOG), LOG)

# 2. One load for each batch_size records.
rc, msgs = write({"id": I}, [rec({"id": i}) for i in range(7)], {"batch_size": 3})
check("batch_size 3, 7 records: 3 loads, in order", rc == 0 and len(_fake_bulk.CALLS) == 3
      and [r[0] for r in rows()] == [str(i) for i in range(7)], (_fake_bulk.CALLS, rows()))
check("default batch_size: one load", write({"id": I}, [rec({"id": i}) for i in range(7)])[0] == 0
      and len(_fake_bulk.CALLS) == 1, _fake_bulk.CALLS)
for bad in (0, "10", True):
    rc, msgs = write({"id": I}, [rec({"id": 1})], {"batch_size": bad})
    check("batch_size %r refused" % (bad,), rc == 1 and "batch_size" in trace(msgs)
          and not CFGS, msgs)

# 3. A row count of load_rows that differs fails the write; no COMMIT, no STATE.
_fake_bulk.MODE["count_off"] = 1
rc, msgs = write({"id": I}, [rec({"id": 1}), rec({"id": 2}),
                             {"type": "STATE", "state": {"data": {}}}])
_fake_bulk.MODE["count_off"] = 0
check("row count mismatch fails", rc == 1 and "1 rows, not 2" in trace(msgs), msgs)
check("row count mismatch: ROLLBACK, no COMMIT, no STATE", "ROLLBACK" in LOG
      and "COMMIT" not in LOG and not [m for m in msgs if m["type"] == "STATE"], (LOG, msgs))

# 4. An error of load_rows fails the write; no value in the text; ROLLBACK.
for text, label in (('ERROR:  Bad int8 external representation "%s"' % SECRET, "double quote"),
                    ("ERROR:  Bad value '%s'" % SECRET, "single quote"),
                    ('ERROR:  Bad "a"b%s"' % SECRET, "value with a quote in it")):
    _fake_bulk.MODE["fail"] = text
    rc, msgs = write({"id": I}, [rec({"id": SECRET})])
    _fake_bulk.MODE["fail"] = None
    check("load error (%s): value removed, ROLLBACK" % label, rc == 1 and "ERROR:  Bad" in trace(msgs)
          and SECRET not in json.dumps(msgs) and "ROLLBACK" in LOG and "COMMIT" not in LOG,
          trace(msgs))
_fake_bulk.MODE["fail"] = "ERROR:  Bad numeric input format"
rc, msgs = write({"id": I}, [rec({"id": "abc"})])
_fake_bulk.MODE["fail"] = None
check("load error keeps the server reason", rc == 1 and "Bad numeric" in trace(msgs), msgs)

# 5. Values that the destination refuses before the load: column, no value.
for props, value, what in (({"d": D}, "-" + SECRET, "date"),
                           ({"n": N}, SECRET, "number"),
                           ({"n": N}, "1." + "7" * 20, "scale")):
    key = list(props)[0]
    rc, msgs = write(props, [rec({key: value})])
    check("bad %s value: refused with no value in the error" % what, rc == 1
          and value not in json.dumps(msgs) and "column " + key in trace(msgs)
          and not _fake_bulk.CALLS, trace(msgs))

# 6. Dates and timestamps go through a text stage and a CAST (BC dates).
rc, msgs = write({"id": I, "d": D, "t": T},
                 [rec({"id": 1, "d": "-0043-03-15", "t": "2024-01-01T10:00:00.5Z"}),
                  rec({"id": 2, "d": "2020-02-29"})])
call = _fake_bulk.CALLS[0] if _fake_bulk.CALLS else {}
stage = call.get("table", "")
check("dated stream: stage table, text columns, create if_missing", rc == 0
      and stage.startswith('"SW_AIRBYTE_STAGE_') and call["create"] == "if_missing"
      and call["columns"] == [('"id"', "bigint"), ('"d"', "nvarchar(40)"),
                              ('"t"', "nvarchar(40)")], call)
check("BC date text reaches the stage as '0044-03-15 BC'", rows()[0][1] == "0044-03-15 BC"
      and rows()[0][2] == "2024-01-01 10:00:00.5", rows())
ins = [x for x in LOG if isinstance(x, str) and x.startswith("INSERT INTO s1")]
check("INSERT SELECT casts the dated columns only", len(ins) == 1
      and 'CAST("d" AS date)' in ins[0] and 'CAST("t" AS timestamp)' in ins[0]
      and 'CAST("id"' not in ins[0] and ins[0].endswith("FROM " + stage), ins)
check("stage dropped after the load", "DROP TABLE " + stage in LOG, LOG)
check("dated stream committed", LOG[-1] == "COMMIT", LOG)

# 6b. The CAST fails on the server: value cut from the text, ROLLBACK, no DROP.
MODE["stmt_fail"] = 'ERROR:  Bad date external representation "%s"' % SECRET
rc, msgs = write({"d": D}, [rec({"d": "2020-02-30"})])
MODE["stmt_fail"] = None
check("stage CAST error: value removed, ROLLBACK, no DROP in a failed tx", rc == 1
      and "Bad date" in trace(msgs) and SECRET not in json.dumps(msgs) and "ROLLBACK" in LOG
      and not any(isinstance(x, str) and x.startswith("DROP TABLE") for x in LOG), (trace(msgs), LOG))
_fake_bulk.MODE["fail"] = 'ERROR:  Bad "%s"' % SECRET
rc, msgs = write({"d": D}, [rec({"d": "2020-02-29"})])
_fake_bulk.MODE["fail"] = None
check("stage load error: value removed, ROLLBACK", rc == 1 and SECRET not in json.dumps(msgs)
      and "ROLLBACK" in LOG, trace(msgs))
_fake_bulk.MODE["insert_off"] = 1
rc, msgs = write({"d": D}, [rec({"d": "2020-02-29"})])
_fake_bulk.MODE["insert_off"] = 0
check("stage INSERT count mismatch fails", rc == 1 and "0 rows, not 1" in trace(msgs)
      and "COMMIT" not in LOG, (trace(msgs), LOG))

# 6c. An existing table (an older version made it with lower-case or
#     mixed-case quoted columns, or the user with upper case): append maps
#     each field to the real column; no CREATE, no DROP.
for existing, want in ((["id", "Name"], ['"id"', '"Name"']), (["ID", "NAME"], ['"ID"', '"NAME"']),
                       (["Id", "Other", "name"], ['"Id"', '"name"'])):
    EXISTING["S1"] = existing
    rc, msgs = write({"id": I, "Name": S}, [rec({"id": 1, "Name": "a"})])
    call = _fake_bulk.CALLS[0] if _fake_bulk.CALLS else {}
    check("append to existing %s: real column names to load_rows" % existing, rc == 0
          and call.get("columns") == want and call.get("create") == "never"
          and not any(isinstance(x, str) and x.startswith(("CREATE", "DROP")) for x in LOG),
          (call, trace(msgs), LOG))
EXISTING["S1"] = ["id", "d", "Name"]
rc, msgs = write({"id": I, "d": D}, [rec({"id": 1, "d": "-0043-03-15"})])
ins = [x for x in LOG if isinstance(x, str) and x.startswith("INSERT INTO s1")]
check("append to existing, dated: stage INSERT uses the real names", rc == 0 and len(ins) == 1
      and ins[0].startswith('INSERT INTO s1 ("id", "d") SELECT "id", CAST("d" AS date)'), (ins, trace(msgs)))
# exact name first: "id" and "ID" both exist, the field "id" takes "id".
EXISTING["S1"] = ["ID", "id"]
rc, msgs = write({"id": I}, [rec({"id": 1})])
check("exact name wins over a case-insensitive match", rc == 0
      and _fake_bulk.CALLS[0]["columns"] == ['"id"'], (trace(msgs), _fake_bulk.CALLS))
EXISTING["S1"] = ["ID", "Id"]
rc, msgs = write({"id": I}, [rec({"id": SECRET})])
check("ambiguous field: refused, no value, no load, ROLLBACK", rc == 1 and "field id matches 2"
      in trace(msgs) and SECRET not in json.dumps(msgs) and not _fake_bulk.CALLS
      and "ROLLBACK" in LOG and "COMMIT" not in LOG, (trace(msgs), LOG))
EXISTING["S1"] = ["x"]
rc, msgs = write({"id": I}, [rec({"id": 1})])
check("field with no column: refused, no load", rc == 1 and "field id matches no column"
      in trace(msgs) and not _fake_bulk.CALLS and "COMMIT" not in LOG, trace(msgs))
# overwrite: the table is made new, in the source case, whatever existed.
EXISTING["S1"] = ["ID"]
rc, msgs = write({"id": I, "Name": S}, [rec({"id": 1, "Name": "a"})], mode="overwrite")
call = _fake_bulk.CALLS[0] if _fake_bulk.CALLS else {}
check("overwrite: DROP, CREATE in the source case, load with the source names", rc == 0
      and "DROP TABLE s1" in LOG and any(isinstance(x, str) and x.startswith("CREATE TABLE s1")
      and '"id" bigint' in x and '"Name" nvarchar' in x for x in LOG)
      and call.get("columns") == ['"id"', '"Name"'], (call, LOG))
EXISTING.clear()

# 7. JSON for dict and list.
rc, msgs = write({"o": {"type": ["null", "object"]}, "a": {"type": ["null", "array"]}},
                 [rec({"o": {"k": "vé"}, "a": [1, "x"]})])
check("dict and list go in as JSON text", rc == 0
      and rows() == [['{"k": "vé"}', '[1, "x"]']], (rows(), trace(msgs)))

# 8. Numbers keep their exact digits; the scale of numeric(p,s) applies.
P52 = {"type": ["null", "number"], "x-precision": 5, "x-scale": 2}
rc, msgs = write({"p": P52, "n": N},
                 ['{"type":"RECORD","record":{"stream":"s1","data":{"p":1.50000000000000,"n":1E+5}}}',
                  '{"type":"RECORD","record":{"stream":"s1","data":{"p":-999.99,"n":-0.0000000001}}}'])
check("numeric text at the column scale, no exponent", rc == 0 and rows()
      == [["1.50", "100000.0000000000"], ["-999.99", "-0.0000000001"]], (trace(msgs), rows()))

# 9. The confinement directory: private, removed after a good and a failed write.
rc, msgs = write({"id": I}, [rec({"id": 1})])
work = CFGS[0]["local_data_dir"]
check("local_data_dir is the private work directory", work and os.path.basename(work)
      .startswith("smartwire_airbyte_"), work)
check("work directory removed after the write", not os.path.exists(work), work)
_fake_bulk.MODE["count_off"] = 1
write({"id": I}, [rec({"id": 1})])
_fake_bulk.MODE["count_off"] = 0
check("work directory removed after a failed write", not os.path.exists(CFGS[0]["local_data_dir"]))
with tempfile.TemporaryDirectory() as root:
    rc, msgs = write({"id": I}, [rec({"id": 1})], {"local_data_dir": root})
    check("config local_data_dir kept", CFGS[0]["local_data_dir"] == root, CFGS)
    check("nothing left below local_data_dir", os.listdir(root) == [], os.listdir(root))

# 10. _bind_value: a value that does not fit gives the column, never the value.
import traceback  # noqa: E402
for typ, value in (("numeric(5,2)", SECRET), ("numeric(5,2)", "1.4711999"), ("date", "-" + SECRET),
                   ("timestamp", "2024-13-01T10:00:00+" + "47:11"), ("nvarchar(3)", SECRET)):
    try:
        connector._bind_value("C", typ, value)
        e = None
    except Exception as x:
        e = x
    text = "" if e is None else "".join(traceback.format_exception(type(e), e, e.__traceback__))
    check("bind %s: refused with no value" % typ, e is not None and "4711" not in text
          and "column C" in str(e), text[-200:])

print("%d failure(s)" % failures)
sys.exit(1 if failures else 0)
