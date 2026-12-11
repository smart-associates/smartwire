"""Offline test for #992: the Airbyte destination loads the records with
one transient external table statement for each batch. A fake connection
reads the load file as NPS reads it (rules measured on NPS 7.2 and 11.2).
No appliance.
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
import smartwire_async  # noqa: E402
from _fake_load import load_path, read_rows  # noqa: E402
from smartwire_airbyte import connector  # noqa: E402

LOG, LOADS, CFGS, PATHS, STALE = [], [], [], [], []
MODE = {"count_off": 0, "fail": None, "rejects": False}
SECRET = "SECRET-4711"
# The .nzlog text of a reject, in the form measured on NPS 11.2. The
# consumed text and the .nzbad file hold the row: SECRET must not leak.
NZLOG = ("Load started at:11-Dec-26 18:19:26 CET\n\nFound bad records\n\n"
         "bad #: input row #(byte offset to last char examined) [field #, declaration]"
         " diagnostic, \"text consumed\"[last char examined]\n" + "-" * 40 + "\n"
         "1: 2(22) [2, VARCHAR(20)] text field too long for column, \"" + SECRET + "\"[O]\n\n"
         "Statistics\n\n  number of records read:      2\n"
         "  number of bad records:       1\n  number of records loaded:    1\n")


class _Res:
    def __init__(self, count=-1, rows=()):
        self.columns, self.rows, self.update_count = [], list(rows), count


class _Conn:
    async def execute(self, sql):
        LOG.append(sql)

    async def query(self, sql):
        LOG.append(sql)
        if " FROM EXTERNAL " in sql:
            # A batch file must be gone before the next load (disk use).
            STALE.extend(q for q in PATHS if os.path.exists(os.path.dirname(q)))
            PATHS.append(load_path(sql))
            if MODE["rejects"]:
                d = os.path.dirname(PATHS[-1])
                with open(os.path.join(d, "TESTDB.nzlog"), "w") as fh:
                    fh.write(NZLOG)
                with open(os.path.join(d, "TESTDB.nzbad"), "w") as fh:
                    fh.write("2|" + SECRET + "\n")
            if MODE["fail"]:
                raise smartwire_async.SmartWireError(MODE["fail"])
            rows = read_rows(sql)
            LOADS.append(rows)
            return _Res(len(rows) - MODE["count_off"])
        return _Res()

    async def query_params(self, sql, params):
        LOG.append((sql, params))
        return _Res()

    async def close(self):
        pass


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


def write(props, records, cfg=None):
    for x in (LOG, LOADS, CFGS, PATHS, STALE):
        x.clear()
    cat = {"streams": [{"stream": {"name": "s1", "json_schema": {"properties": props}},
                        "destination_sync_mode": "append"}]}
    lines = io.StringIO("\n".join(json.dumps(r) if isinstance(r, dict) else r for r in records))
    buf = io.StringIO()
    with redirect_stdout(buf):
        rc = connector.cmd_write(cfg or {}, cat, lines)
    return rc, [json.loads(l) for l in buf.getvalue().splitlines()]


def rec(data):
    return {"type": "RECORD", "record": {"stream": "s1", "data": data}}


def rows():
    return [r for batch in LOADS for r in batch]


def trace(msgs):
    return msgs[-1]["trace"]["error"]["message"] if msgs and msgs[-1]["type"] == "TRACE" else ""


S = {"type": ["null", "string"]}
I = {"type": ["null", "integer"]}
D = {"type": ["null", "string"], "format": "date"}
TRICKY = ["NULL", "null", "Null", "\\NULL", "", "a|b", "a\\b", "x\ny", "x\rz", "tab\tx",
          "€ uro", "|", "\\", "\\\\|", " NULL ",
          # Control characters: NPS rejects them without CTRLCHARS 'TRUE'.
          "bell\x07", "\x01\x1f", "esc\x1b[0m", "ff\x0cvt\x0b"]

# 1. Every tricky string arrives as itself; None and a missing key as NULL.
rc, msgs = write({"id": I, "s": S}, [rec({"id": i, "s": v}) for i, v in enumerate(TRICKY)]
                 + [rec({"id": 99, "s": None}), rec({"id": 100})])
check("tricky strings: rc 0", rc == 0, msgs)
check("tricky strings arrive unchanged", [r[1] for r in rows()] == TRICKY + [None, None],
      [r[1] for r in rows()])

# 2. One load for each batch_size records; no INSERT ... VALUES.
rc, msgs = write({"id": I}, [rec({"id": i}) for i in range(7)], {"batch_size": 3})
loads = [x for x in LOG if isinstance(x, str) and " FROM EXTERNAL " in x]
check("batch_size 3, 7 records: 3 loads", rc == 0 and len(loads) == 3
      and [r[0] for r in rows()] == [str(i) for i in range(7)], (loads, rows()))
check("each batch directory removed before the next load", not STALE, STALE)
check("no INSERT ... VALUES", not any("VALUES" in str(x) for x in LOG), LOG)
check("default batch_size: one load", write({"id": I}, [rec({"id": i}) for i in range(7)])[0] == 0
      and len(LOADS) == 1, LOADS)
for bad in (0, "10", True):
    rc, msgs = write({"id": I}, [rec({"id": 1})], {"batch_size": bad})
    check("batch_size %r refused" % (bad,), rc == 1 and "batch_size" in trace(msgs)
          and not CFGS, msgs)

# 3. A server row count that differs fails the write; no COMMIT, no STATE.
MODE["count_off"] = 1
rc, msgs = write({"id": I}, [rec({"id": 1}), rec({"id": 2}),
                             {"type": "STATE", "state": {"data": {}}}])
MODE["count_off"] = 0
check("row count mismatch fails", rc == 1 and "1 rows, not 2" in trace(msgs), msgs)
check("row count mismatch: ROLLBACK, no COMMIT, no STATE", "ROLLBACK" in LOG
      and "COMMIT" not in LOG and not [m for m in msgs if m["type"] == "STATE"], (LOG, msgs))

# 4. A server error of the load fails the write with its text.
MODE["fail"] = "ERROR:  Bad numeric input format 'abc'"
rc, msgs = write({"id": I}, [rec({"id": "abc"})])
MODE["fail"] = None
check("load error fails with the server text", rc == 1 and "Bad numeric" in trace(msgs)
      and "ROLLBACK" in LOG, msgs)

# 4b. No row value in an error text: the logs of the platform keep it.
#     The counts, the input row, the field and the reason of the .nzlog
#     file are given; the .nzbad file and the consumed text are not.
MODE["rejects"] = True
MODE["count_off"] = 1
rc, msgs = write({"id": I, "s": S}, [rec({"id": 1, "s": "x"}), rec({"id": 2, "s": SECRET})])
MODE["count_off"] = 0
t = trace(msgs)
check("count mismatch: no row value in the error", rc == 1 and SECRET not in json.dumps(msgs), t)
check("count mismatch: counts, input row, field and reason", "1 rows, not 2" in t
      and "rejected 1 row" in t and "input row 2" in t and "field 2 (VARCHAR(20))" in t
      and "text field too long for column" in t, t)
MODE["fail"] = "ERROR:  External Table : count of bad input rows reached maxerrors limit"
rc, msgs = write({"id": I, "s": S}, [rec({"id": 2, "s": SECRET})])
t = trace(msgs)
check("maxerrors abort: reason of the .nzlog, no row value", rc == 1 and "maxerrors" in t
      and "text field too long for column" in t and SECRET not in json.dumps(msgs), t)
MODE["rejects"] = False
MODE["fail"] = 'ERROR:  Bad int8 external representation "%s"' % SECRET
rc, msgs = write({"id": I}, [rec({"id": SECRET})])
t = trace(msgs)
check("server error that quotes the value: value removed", rc == 1
      and "Bad int8 external representation" in t and SECRET not in json.dumps(msgs), t)
MODE["fail"] = 'ERROR:  Bad int8 external representation "a"b%s"' % SECRET
rc, msgs = write({"id": I}, [rec({"id": 1})])
MODE["fail"] = None
check("value with a quote in it: nothing after the first quote", rc == 1
      and SECRET not in json.dumps(msgs), trace(msgs))
for props, value, what in (({"d": D}, "-" + SECRET, "date"),
                           ({"n": {"type": ["null", "number"]}}, SECRET, "number"),
                           ({"n": {"type": ["null", "number"]}}, "1." + "7" * 20, "scale")):
    key = list(props)[0]
    rc, msgs = write(props, [rec({key: value})])
    check("bad %s value: refused with no value in the error" % what, rc == 1
          and value not in json.dumps(msgs) and "column " + key in trace(msgs), trace(msgs))

# 5. The temp directory: the driver is confined to it; it goes after a
#    good write and after a failed one.
rc, msgs = write({"id": I}, [rec({"id": 1})])
work = CFGS[0]["local_data_dir"]
check("local_data_dir is the private work directory", work and os.path.basename(work)
      .startswith("smartwire_airbyte_") and PATHS[0].startswith(work + os.sep), (work, PATHS))
check("work directory removed after the write", not os.path.exists(work), work)
MODE["count_off"] = 1
write({"id": I}, [rec({"id": 1})])
MODE["count_off"] = 0
check("work directory removed after a failed write", not os.path.exists(CFGS[0]["local_data_dir"]))
with tempfile.TemporaryDirectory() as root:
    rc, msgs = write({"id": I}, [rec({"id": 1})], {"local_data_dir": root})
    check("config local_data_dir kept; files below it", CFGS[0]["local_data_dir"] == root
          and PATHS[0].startswith(root + os.sep), (CFGS, PATHS))
    check("nothing left below local_data_dir", os.listdir(root) == [], os.listdir(root))

# 6. Values that the load cannot carry fail before the load.
rc, msgs = write({"s": S}, [rec({"s": "a\u0000b"})])
check("NUL character fails", rc == 1 and "NUL" in trace(msgs) and not PATHS, msgs)
rc, msgs = write({"d": D}, [rec({"d": "9" * 100})])
check("value too long for its field fails", rc == 1 and "100" in trace(msgs) and not PATHS, msgs)
rc, msgs = write({"n": {"type": ["null", "number"]}},
                 ['{"type":"RECORD","record":{"stream":"s1","data":{"n":NaN}}}'])
check("NaN fails", rc == 1 and "finite" in trace(msgs) and not PATHS, msgs)

# 7. STATE goes out only after the COMMIT.
rc, msgs = write({"id": I}, [rec({"id": 1}), {"type": "STATE", "state": {"data": {"x": 1}}}])
check("STATE echoed after COMMIT", rc == 0 and LOG[-1] == "COMMIT"
      and msgs[-1]["type"] == "STATE", (LOG, msgs))

# 9. Tight field widths (#992 review): a wide stream (4 free strings that
#    share the 15000-character budget, 50 numbers, and one column of each
#    other type) keeps its external table below 65535 bytes. NPS counts 4
#    bytes for an NVARCHAR character and 1 for a VARCHAR byte.
import re  # noqa: E402

N = {"type": ["null", "number"]}
B = {"type": ["null", "boolean"]}
wide = {"s%d" % i: S for i in range(4)}
wide.update({"n%d" % i: N for i in range(50)})
wide.update({"i": I, "b": B, "d": D, "t": {"type": ["null", "string"], "format": "date-time"},
             "p": {"type": ["null", "number"], "x-precision": 12, "x-scale": 3}})
rc, msgs = write(wide, [rec({"s0": "x" * 3750, "n0": 1, "i": -9223372036854775808, "b": False,
                             "d": "-0043-03-15", "t": "2024-01-01T10:00:00.123456789Z",
                             "p": "-123456789.125"})])
load = [x for x in LOG if isinstance(x, str) and " FROM EXTERNAL " in x]
decl = re.findall(r"X\d+ (n?varchar)\((\d+)\)", load[0]) if load else []
size = sum(int(n) * (4 if t == "nvarchar" else 1) for t, n in decl)
check("wide stream: loads", rc == 0 and len(decl) == len(wide), (rc, trace(msgs)))
check("wide stream: external row below 65535 bytes", 0 < size + 2 * len(decl) <= 65535, size)
fields = dict(re.findall(r"(X\d+) (n?varchar\(\d+\))", load[0])) if load else {}
cols = list(wide)
want = {"n0": "varchar(41)", "i": "varchar(20)", "b": "varchar(5)", "d": "varchar(16)",
        "t": "varchar(32)", "p": "varchar(15)"}
got = {c: fields.get("X%d" % (cols.index(c) + 1)) for c in want}
check("tight widths: numeric(p,s) p+3, bigint 20, boolean 5, date 16, timestamp 32",
      got == want, got)
P52 = {"type": ["null", "number"], "x-precision": 5, "x-scale": 2}
rc, msgs = write({"p": P52, "n": N},
                 ['{"type":"RECORD","record":{"stream":"s1","data":{"p":1.50000000000000,"n":1E+5}}}',
                  '{"type":"RECORD","record":{"stream":"s1","data":{"p":-999.99,"n":-0.0000000001}}}'])
check("numeric text at the column scale, no exponent", rc == 0 and rows()
      == [["1.50", "100000.0000000000"], ["-999.99", "-0.0000000001"]], (trace(msgs), rows()))
rc, msgs = write({"p": P52}, [rec({"p": 123456})])
check("numeric too large for its field: refused before the load, no value", rc == 1
      and "123456" not in trace(msgs) and not any(" FROM EXTERNAL " in str(x) for x in LOG),
      trace(msgs))

# 10. _bind_value: a value that does not fit gives the column, never the
#     value (the TRACE goes to the platform logs).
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
