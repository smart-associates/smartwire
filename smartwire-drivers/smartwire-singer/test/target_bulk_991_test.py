"""Offline test for #991: target-smartwire loads each batch with one
transient external table statement. A fake connection reads the load
file as NPS reads it (rules measured on NPS 7.2 and 11.2). No appliance.
Run (from smartwire-drivers): python3 smartwire-singer/test/target_bulk_991_test.py
"""
import asyncio
import io
import json
import os
import sys
import tempfile
import traceback
from contextlib import redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, ".."))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python-async"))
import smartwire_async  # noqa: E402
from _fake_load import load_path, read_rows  # noqa: E402

LOG, LOADS, OPTS, PATHS, STALE = [], [], [], [], []
MODE = {"count_off": 0, "fail": None, "rejects": False}
SECRET = "SECRET-4711"
# The .nzlog text of a reject, in the form measured on NPS 7.2 and 11.2.
# The consumed text and the .nzbad file hold the row: SECRET must not leak.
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
    # The driver keeps its flag private; the target must read the public
    # property transaction_failed (a private name can change).
    _failed = False

    @property
    def transaction_failed(self):
        return self._failed

    async def execute(self, sql):
        LOG.append(sql)
        if self._failed and not sql.startswith("ROLLBACK"):
            raise smartwire_async.SmartWireError("aborted", sqlstate="25P02")
        if sql.startswith("ROLLBACK"):
            self._failed = False
        return 0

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
                self._failed = True
                raise smartwire_async.SmartWireError(MODE["fail"])
            rows = read_rows(sql)
            LOADS.append((sql.split()[2], rows))
            return _Res(len(rows) - MODE["count_off"])
        if sql.startswith("INSERT INTO") and "SW_SINGER_STAGE" in sql:
            rows = LOADS[-1][1]
            LOADS.append((sql.split()[2], rows))
            return _Res(len(rows))
        return _Res()

    async def query_params(self, sql, params):
        LOG.append((sql, params))
        return _Res()

    async def close(self):
        pass


async def _connect(**kw):
    OPTS.append(kw)
    return _Conn()


smartwire_async.connect = _connect
from smartwire_singer import target  # noqa: E402

failures = 0


def check(label, cond, detail=""):
    global failures
    print(("ok   " if cond else "FAIL ") + label + ("" if cond else ": " + str(detail)))
    if not cond:
        failures += 1


def run(lines, **cfg):
    LOG.clear()
    LOADS.clear()
    OPTS.clear()
    PATHS.clear()
    STALE.clear()
    err = None
    with redirect_stdout(io.StringIO()):
        try:
            asyncio.run(target._run({"host": "h", "database": "d", "user": "u", **cfg},
                                    io.StringIO("\n".join(lines))))
        except Exception as e:
            err = e
    return err


def schema(props, keys=(), stream="s1"):
    return json.dumps({"type": "SCHEMA", "stream": stream, "key_properties": list(keys),
                       "schema": {"properties": props}})


def rec(r, stream="s1"):
    return json.dumps({"type": "RECORD", "stream": stream, "record": r})


def table_rows():
    return [r for t, rows in LOADS if t != "SW_SINGER_STAGE" for r in rows]


S = {"type": ["string", "null"]}
I = {"type": ["integer", "null"]}
B = {"type": ["boolean", "null"]}
D = {"type": ["string", "null"], "format": "date"}
TRICKY = ["NULL", "null", "Null", "\\NULL", "", "a|b", "a\\b", "x\ny", "x\rz", "tab\tx",
          "€ uro", "|", "\\", "\\\\|", " NULL ",
          # Control characters: NPS rejects them without CTRLCHARS 'TRUE'.
          "bell\x07", "\x01\x1f", "esc\x1b[0m", "ff\x0cvt\x0b"]

# 1. Every tricky string arrives as itself; None arrives as NULL.
err = run([schema({"id": I, "s": S})] + [rec({"id": i, "s": v}) for i, v in enumerate(TRICKY)]
          + [rec({"id": 99, "s": None}), rec({"id": 100})])
got = table_rows()
check("tricky strings: no error", err is None, repr(err))
check("tricky strings arrive unchanged",
      [r[1] for r in got] == TRICKY + [None, None], [r[1] for r in got])
check("ints as text", [r[0] for r in got][:3] == ["0", "1", "2"], got[:3])

# 2. One load statement for each batch, no row INSERT.
err = run([schema({"id": I})] + [rec({"id": i}) for i in range(7)], batch_size=3)
loads = [x for x in LOG if isinstance(x, str) and " FROM EXTERNAL " in x]
check("batch_size 3, 7 records: 3 loads", err is None and len(loads) == 3, loads)
check("each batch directory removed before the next load", not STALE, STALE)
check("no INSERT ... VALUES", not any("VALUES" in str(x) for x in LOG), LOG)
check("boolean and JSON values as text",
      run([schema({"b": B, "j": {"type": ["object", "null"]}}),
           rec({"b": True, "j": {"k": "v|w"}}), rec({"b": False, "j": [1, 2]})]) is None
      and table_rows() == [["true", '{"k": "v|w"}'], ["false", "[1, 2]"]], table_rows())

# 3. A server row count that differs raises; the run rolls back.
MODE["count_off"] = 1
err = run([schema({"id": I}), rec({"id": 1}), rec({"id": 2})])
MODE["count_off"] = 0
check("row count mismatch raises", isinstance(err, RuntimeError) and "1 rows, not 2" in str(err),
      repr(err))
check("row count mismatch: ROLLBACK, no COMMIT", "ROLLBACK" in LOG and "COMMIT" not in LOG, LOG)

# 4. A server error of the load raises unchanged; the stage DROP is not
#    sent into the aborted transaction (it would hide the error).
MODE["fail"] = "ERROR:  Bad numeric input format 'abc'"
err = run([schema({"id": I, "a": S}, keys=["id"]), rec({"id": 1, "a": "x"})])
MODE["fail"] = None
check("load error raises with the server text", isinstance(err, RuntimeError)
      and "Bad numeric" in str(err), repr(err))
check("load error: no DROP into the aborted transaction",
      not any(str(x).startswith("DROP") for x in LOG) and "ROLLBACK" in LOG, LOG)

# 4b. No row value in an error text or its traceback: the pipeline logs
#     keep them. The counts, the input row, the field and the reason of the
#     .nzlog file are given; the .nzbad file and the consumed text are not.


def leaks(err):
    return SECRET in "".join(traceback.format_exception(type(err), err, err.__traceback__))


MODE["rejects"] = True
MODE["count_off"] = 1
err = run([schema({"id": I, "s": S}), rec({"id": 1, "s": "x"}), rec({"id": 2, "s": SECRET})])
MODE["count_off"] = 0
check("count mismatch: no row value in the error", err is not None and not leaks(err), repr(err))
check("count mismatch: counts, input row, field and reason", "1 rows, not 2" in str(err)
      and "rejected 1 row" in str(err) and "input row 2" in str(err)
      and "field 2 (VARCHAR(20))" in str(err) and "text field too long for column" in str(err),
      str(err))
MODE["fail"] = "ERROR:  External Table : count of bad input rows reached maxerrors limit"
err = run([schema({"id": I, "s": S}, keys=["id"]), rec({"id": 2, "s": SECRET})])
check("maxerrors abort: reason of the .nzlog, no row value", err is not None
      and "maxerrors" in str(err) and "text field too long for column" in str(err)
      and not leaks(err), str(err))
MODE["rejects"] = False
MODE["fail"] = 'ERROR:  Bad int8 external representation "%s"' % SECRET
err = run([schema({"id": I}), rec({"id": SECRET})])
check("server error that quotes the value: value removed", err is not None
      and "Bad int8 external representation" in str(err) and not leaks(err), str(err))
MODE["fail"] = 'ERROR:  Bad int8 external representation "a"b%s"' % SECRET
err = run([schema({"id": I}), rec({"id": 1})])
MODE["fail"] = None
check("value with a quote in it: nothing after the first quote", err is not None
      and not leaks(err), str(err))
for props, value, what in (({"d": D}, "-" + SECRET, "date"),
                           ({"n": {"type": ["number", "null"]}}, SECRET, "number"),
                           ({"n": {"type": ["number", "null"]}}, "1." + "7" * 20, "scale")):
    key = list(props)[0]
    err = run([schema(props), rec({key: value})])
    check("bad %s value: refused with no value in the error" % what, err is not None
          and value not in "".join(traceback.format_exception(type(err), err, err.__traceback__))
          and "column " + key in str(err), str(err))

# 5. The temp directory: the driver is confined to it, and it is removed
#    after a good run and after a failed one.
err = run([schema({"id": I}), rec({"id": 1})])
work = OPTS[0]["local_data_dir"]
check("local_data_dir is the private work directory", work and os.path.basename(work)
      .startswith("smartwire_singer_") and PATHS[0].startswith(work + os.sep), (work, PATHS))
check("work directory removed after the run", not os.path.exists(work), work)
MODE["count_off"] = 1
run([schema({"id": I}), rec({"id": 1})])
MODE["count_off"] = 0
check("work directory removed after a failed run", not os.path.exists(OPTS[0]["local_data_dir"]))
with tempfile.TemporaryDirectory() as root:
    run([schema({"id": I}), rec({"id": 1})], local_data_dir=root)
    check("config local_data_dir kept; files below it",
          OPTS[0]["local_data_dir"] == root and PATHS[0].startswith(root + os.sep), (OPTS, PATHS))
    check("nothing left below local_data_dir", os.listdir(root) == [], os.listdir(root))

# 6. Values that the load cannot carry raise before the load.
err = run([schema({"s": S}), rec({"s": "a\u0000b"})])
check("NUL character raises", isinstance(err, ValueError) and "NUL" in str(err), repr(err))
err = run([schema({"d": D}), rec({"d": "9" * 100})])
check("value too long for its field raises", isinstance(err, ValueError) and "100" in str(err),
      repr(err))
check("too long: no load ran", not any(" FROM EXTERNAL " in str(x) for x in LOG), LOG)
err = run([schema({"n": {"type": ["number", "null"]}}),
           '{"type":"RECORD","stream":"s1","record":{"n":NaN}}'])
check("NaN raises", isinstance(err, ValueError) and "finite" in str(err) and not any(" FROM EXTERNAL " in str(x) for x in LOG),
      repr(err))

# 7. Keyed stream: the last record of a key wins, in one load.
err = run([schema({"id": I, "a": S}, keys=["id"]), rec({"id": 1, "a": "first"}),
           rec({"id": 2, "a": "two"}), rec({"id": 1, "a": "last"})])
check("keyed: last record of a key wins", err is None
      and sorted(table_rows()) == [["1", "last"], ["2", "two"]], table_rows())
check("keyed: stage, DELETE EXISTS, INSERT, DROP",
      [str(x).split()[0] + " " + str(x).split()[1] for x in LOG
       if str(x).split()[0] in ("CREATE", "DELETE", "DROP")]
      == ["CREATE TABLE", "CREATE TEMP", "DELETE FROM", "DROP TABLE"], LOG)
err = run([schema({"id": I, "a": S}, keys=["id"]), rec({"a": "no key"})])
check("keyed: a record with no key raises", isinstance(err, ValueError), repr(err))

# 8. Tight field widths (#991 review): a wide stream (4 free strings that
#    share the 15000-character budget, 50 numbers, and one column of each
#    other type) keeps its external table below 65535 bytes. NPS counts 4
#    bytes for an NVARCHAR character and 1 for a VARCHAR byte.
import re  # noqa: E402

N = {"type": ["number", "null"]}
wide = {"s%d" % i: S for i in range(4)}
wide.update({"n%d" % i: N for i in range(50)})
wide.update({"i": I, "b": B, "d": D, "t": {"type": ["string", "null"], "format": "date-time"},
             "p": {"type": ["string", "number", "null"], "x-precision": 12, "x-scale": 3}})
err = run([schema(wide), rec({"s0": "x" * 3750, "n0": 1, "i": -9223372036854775808,
                              "b": False, "d": "-0043-03-15",
                              "t": "-0043-03-15T10:00:00.123456789", "p": "-123456789.125"})])
load = [x for x in LOG if isinstance(x, str) and " FROM EXTERNAL " in x]
decl = re.findall(r"X\d+ (n?varchar)\((\d+)\)", load[0]) if load else []
size = sum(int(n) * (4 if t == "nvarchar" else 1) for t, n in decl)
check("wide stream: loads", err is None and len(decl) == len(wide), repr(err))
check("wide stream: external row below 65535 bytes", 0 < size + 2 * len(decl) <= 65535, size)
fields = dict(re.findall(r"(X\d+) (n?varchar\(\d+\))", load[0])) if load else {}
cols = list(wide)
want = {"n0": "varchar(41)", "i": "varchar(20)", "b": "varchar(5)", "d": "varchar(16)",
        "t": "varchar(32)", "p": "varchar(15)"}
got = {c: fields.get("X%d" % (cols.index(c) + 1)) for c in want}
check("tight widths: numeric(p,s) p+3, bigint 20, boolean 5, date 16, timestamp 32",
      got == want, got)
# The value at the column scale, never the exponent form: trailing zeros
# and 1E+5 fit their field.
P52 = {"type": ["string", "number", "null"], "x-precision": 5, "x-scale": 2}
err = run([schema({"p": P52, "n": N}),
           '{"type":"RECORD","stream":"s1","record":{"p":1.50000000000000,"n":1E+5}}',
           '{"type":"RECORD","stream":"s1","record":{"p":-999.99,"n":-0.0000000001}}'])
check("numeric text at the column scale, no exponent", err is None and table_rows()
      == [["1.50", "100000.0000000000"], ["-999.99", "-0.0000000001"]], (repr(err), table_rows()))
err = run([schema({"p": P52}), rec({"p": 123456})])
check("numeric too large for its field: refused before the load, no value",
      isinstance(err, ValueError) and "123456" not in str(err)
      and not any(" FROM EXTERNAL " in str(x) for x in LOG), repr(err))

print("%d failure(s)" % failures)
sys.exit(1 if failures else 0)
