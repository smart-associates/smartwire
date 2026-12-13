"""Offline test for #991: target-smartwire loads each batch with the bulk
load of smartwire_async (load_rows, contract 7.1 and 7.5), in the open
transaction of the run. A fake load_rows records the calls. No appliance.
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
import _fake_bulk  # noqa: E402
from _fake_bulk import CALLS, LOADS, MODE  # noqa: E402

LOG, OPTS = [], []
SECRET = "SECRET-4711"


class _Res:
    def __init__(self, count=-1, rows=()):
        self.columns, self.rows, self.update_count = [], list(rows), count


class _Conn:
    # The driver keeps its flags private; the target must read the public
    # properties (a private name can change).
    _failed = False
    _tx = False

    @property
    def transaction_failed(self):
        return self._failed

    @property
    def in_transaction(self):
        return self._tx

    async def execute(self, sql):
        LOG.append(sql)
        if self._failed and not sql.startswith("ROLLBACK"):
            raise smartwire_async.SmartWireError("aborted", sqlstate="25P02")
        if sql.startswith("BEGIN"):
            self._tx = True
        if sql.startswith(("ROLLBACK", "COMMIT")):
            self._failed, self._tx = False, False
        return 0

    async def query(self, sql):
        LOG.append(sql)
        if sql.startswith("INSERT INTO") and "SW_SINGER_STAGE" in sql:
            rows = LOADS[-1][1]
            LOADS.append((sql.split()[2], rows))
            if MODE.get("fail_cast"):
                self._failed = True
                raise smartwire_async.SmartWireError(
                    'ERROR:  Bad date external representation "%s"' % SECRET)
            if MODE.get("fail_insert"):
                self._failed = True
                raise smartwire_async.SmartWireError("ERROR:  insert failed")
            return _Res(len(rows) - MODE["count_off"])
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
_fake_bulk.install()
from smartwire_singer import target  # noqa: E402

failures = 0


def check(label, cond, detail=""):
    global failures
    print(("ok   " if cond else "FAIL ") + label + ("" if cond else ": " + str(detail)))
    if not cond:
        failures += 1


def run(lines, **cfg):
    LOG.clear()
    _fake_bulk.reset()
    OPTS.clear()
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
    return [r for t, rows in LOADS if "SW_SINGER_STAGE" not in t for r in rows]


S = {"type": ["string", "null"]}
I = {"type": ["integer", "null"]}
B = {"type": ["boolean", "null"]}
D = {"type": ["string", "null"], "format": "date"}
TRICKY = ["NULL", "null", "Null", "\\NULL", "", "a|b", "a\\b", "x\ny", "x\rz", "tab\tx",
          "€ uro", "|", "\\", "\\\\|", " NULL ",
          # Control characters: NPS rejects them without CTRLCHARS 'TRUE'.
          "bell\x07", "\x01\x1f", "esc\x1b[0m", "ff\x0cvt\x0b"]

# 1. Plain stream: rows go to load_rows in column order, JSON as text,
#    None as None; the table exists, so load_rows never creates it, and
#    max_errors=0 keeps the first-bad-row failure.
err = run([schema({"id": I, "s": S, "b": B, "j": {"type": ["object", "null"]}}),
           rec({"id": 1, "s": "a|b\nNULL", "b": True, "j": {"k": "v|w"}}),
           rec({"id": 2, "b": False, "j": [1, 2]})])
check("plain stream: no error", err is None, repr(err))
check("rows in column order; JSON as text; missing as NULL",
      table_rows() == [["1", "a|b\nNULL", "true", '{"k": "v|w"}'],
                       ["2", None, "false", "[1, 2]"]], table_rows())
c = CALLS[0] if CALLS else {}
check("load_rows call: table, column names, never create, max_errors 0, in the tx",
      c.get("table") == "s1" and c.get("columns") == ['"ID"', '"S"', '"B"', '"J"']
      and c.get("create") == "never" and c.get("max_errors") == 0 and c.get("in_tx") is True
      and c.get("schema") is None, c)
check("the run commits once, after the load", LOG.count("COMMIT") == 1
      and LOG.index("BEGIN") < LOG.index("COMMIT"), LOG)
err = run([schema({"id": I})] + [rec({"id": i}) for i in range(7)], batch_size=3)
check("batch_size 3, 7 records: 3 load_rows calls", err is None and len(CALLS) == 3, CALLS)
run([schema({"id": I}), rec({"id": 1})], schema="myschema.")
check("schema prefix goes to load_rows as schema", CALLS and CALLS[0]["schema"] == "myschema"
      and CALLS[0]["table"] == "s1", CALLS)

# 2. A server row count that differs raises; the run rolls back.
MODE["count_off"] = 1
err = run([schema({"id": I}), rec({"id": 1}), rec({"id": 2})])
MODE["count_off"] = 0
check("row count mismatch raises", isinstance(err, RuntimeError) and "1 rows, not 2" in str(err),
      repr(err))
check("row count mismatch: ROLLBACK, no COMMIT", "ROLLBACK" in LOG and "COMMIT" not in LOG, LOG)

# 3. A load error raises with the server text; the failed load marks the tx
#    failed, the DROP of the stage is not sent, the rollback runs.
MODE["fail"] = "ERROR:  Bad numeric input format 'abc'"
err = run([schema({"id": I, "a": S}, keys=["id"]), rec({"id": 1, "a": "x"})])
MODE["fail"] = None
check("load error raises with the server text", isinstance(err, RuntimeError)
      and "Bad numeric" in str(err), repr(err))
check("load error: no DROP into the aborted transaction",
      not any(str(x).startswith("DROP") for x in LOG) and "ROLLBACK" in LOG
      and "COMMIT" not in LOG, LOG)
MODE["fail_insert"] = True
err = run([schema({"id": I, "a": S}, keys=["id"]), rec({"id": 1, "a": "x"})])
MODE["fail_insert"] = False
check("keyed: INSERT from stage fails: error kept, no DROP into the failed tx",
      err is not None and "insert failed" in str(err)
      and not any(str(x).startswith("DROP") for x in LOG) and "ROLLBACK" in LOG, (repr(err), LOG))
MODE["fail"] = "ERROR:  External Table : count of bad input rows reached maxerrors limit"
err = run([schema({"id": I}), rec({"id": 1})])
MODE["fail"] = None
check("plain stream: failed load rolls back, no COMMIT", err is not None
      and "ROLLBACK" in LOG and "COMMIT" not in LOG, LOG)

# 4. No row value in an error text or its traceback: the pipeline logs keep
#    them. A server text is cut at its first quote.


def leaks(err):
    return SECRET in "".join(traceback.format_exception(type(err), err, err.__traceback__))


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
          and not leaks(err) and "column " + key in str(err) and not CALLS, str(err))

# 5. The work directory: the driver is confined to it, and it is removed
#    after a good run and after a failed one.
err = run([schema({"id": I}), rec({"id": 1})])
work = OPTS[0]["local_data_dir"]
check("local_data_dir is the private work directory", work and os.path.basename(work)
      .startswith("smartwire_singer_"), work)
check("work directory removed after the run", not os.path.exists(work), work)
MODE["count_off"] = 1
run([schema({"id": I}), rec({"id": 1})])
MODE["count_off"] = 0
check("work directory removed after a failed run", not os.path.exists(OPTS[0]["local_data_dir"]))
with tempfile.TemporaryDirectory() as root:
    run([schema({"id": I}), rec({"id": 1})], local_data_dir=root)
    check("config local_data_dir kept", OPTS[0]["local_data_dir"] == root, OPTS)
    check("nothing left below local_data_dir", os.listdir(root) == [], os.listdir(root))

# 6. Values that the load cannot carry raise before the load.
err = run([schema({"a": {"type": "string", "maxLength": 5}}), rec({"a": SECRET * 5})])
check("value longer than nvarchar(n): raises before the load, no value", err is not None
      and not CALLS and not leaks(err), repr(err))

# 7. Keyed stream: the last record of a key wins; the stage is a real table
#    made by load_rows in the open transaction, and it is dropped.
err = run([schema({"id": I, "a": S}, keys=["id"]), rec({"id": 1, "a": "first"}),
           rec({"id": 2, "a": "two"}), rec({"id": 1, "a": "last"})])
check("keyed: last record of a key wins", err is None
      and sorted(table_rows()) == [["1", "last"], ["2", "two"]], (repr(err), table_rows()))
c = CALLS[0] if CALLS else {}
check("keyed: stage made by load_rows with the column types, in the tx",
      c.get("table", "").startswith('"SW_SINGER_STAGE_') and c.get("create") == "if_missing"
      and c.get("columns") == [('"ID"', "bigint"), ('"A"', "nvarchar(4000)")]
      and c.get("in_tx") is True and c.get("max_errors") == 0, c)
check("keyed: DELETE EXISTS, INSERT SELECT, DROP stage, COMMIT",
      [str(x).split()[0] for x in LOG if str(x).split()[0] in ("DELETE", "INSERT", "DROP", "COMMIT")]
      == ["DELETE", "INSERT", "DROP", "COMMIT"], LOG)
err = run([schema({"id": I, "a": S}, keys=["id"]), rec({"a": "no key"})])
check("keyed: a record with no key raises", isinstance(err, ValueError), repr(err))
MODE["count_off"] = 1
err = run([schema({"id": I, "a": S}, keys=["id"]), rec({"id": 1, "a": "x"})])
MODE["count_off"] = 0
check("keyed: stage load count mismatch raises, rollback", isinstance(err, RuntimeError)
      and "ROLLBACK" in LOG and "COMMIT" not in LOG, (repr(err), LOG))

# 8. DATE and TIMESTAMP columns go through a stage that holds them as text:
#    the external DATE type of NPS refuses a BC date (measured), and the
#    INSERT casts the text.
TS = {"type": ["string", "null"], "format": "date-time"}
err = run([schema({"id": I, "d": D, "t": TS}), rec({"id": 1, "d": "-0043-03-15", "t": None})])
ins = [x for x in LOG if isinstance(x, str) and x.startswith("INSERT INTO s1")]
check("date columns: stage with text columns, INSERT casts", err is None
      and CALLS[0]["table"].startswith('"SW_SINGER_STAGE_')
      and CALLS[0]["columns"] == [('"ID"', "bigint"), ('"D"', "nvarchar(40)"), ('"T"', "nvarchar(40)")]
      and len(ins) == 1 and 'CAST("D" AS date)' in ins[0] and 'CAST("T" AS timestamp)' in ins[0]
      and table_rows() == [["1", "0044-03-15 BC", None]], (repr(err), CALLS, ins))

# 9. The CAST of a bad date text fails on the server and the server quotes
#    the value: the error text must not carry it.
MODE["fail_cast"] = True
err = run([schema({"id": I, "d": D}), rec({"id": 1, "d": "garbage"})])
MODE["fail_cast"] = False
check("CAST error quoting the value: cut, no value in text or traceback", err is not None
      and "Bad date external representation" in str(err) and not leaks(err), repr(err))
MODE["fail_cast"] = True
err = run([schema({"id": I, "a": S}, keys=["id"]), rec({"id": 1, "a": "x"})])
MODE["fail_cast"] = False
check("keyed INSERT error quoting the value: no value", err is not None and not leaks(err),
      repr(err))

# 10. Names reach load_rows quoted and in upper case, so a server that folds
#     to lower case still finds the columns that the CREATE TABLE made.
run([schema({"mixedCase": I}), rec({"mixedCase": 1})])
check("column names quoted upper", CALLS and CALLS[0]["columns"] == ['"MIXEDCASE"'], CALLS)

# 11. The schema prefix: one schema, quoted or not; a database part fails at start.
for prefix, want in (("myschema.", ("myschema", "s1")), ('"My Schema".', ('"My Schema"', "s1")),
                     ('"a.b".', ('"a.b"', "s1")), ("pre_", (None, "pre_s1")), ("", (None, "s1"))):
    run([schema({"id": I}), rec({"id": 1})], schema=prefix)
    got = (CALLS[0]["schema"], CALLS[0]["table"]) if CALLS else None
    check("prefix %r -> schema/table" % prefix, got == want, got)
err = run([schema({"id": I}), rec({"id": 1})], schema="DB.SCH.")
check("DB.SCHEMA. prefix: clear error before any load", isinstance(err, ValueError)
      and "database part" in str(err) and not CALLS, repr(err))

print("%d failure(s)" % failures)
sys.exit(1 if failures else 0)
