"""Offline: load_arrow, load_dataframe, Cursor.fetch_arrow and
Cursor.fetch_dataframe (smartwire/_arrow.py).

The type map, the refusals and the typed fetch run against the real module.
load_rows is replaced by a recorder, so the test sees the exact column types
and Python values that the bulk load would get. The real bulk load is proved
by test/arrow_load_fetch_live.py on both appliances.
Run: python3 test/arrow_load_fetch_test.py
"""
import datetime
import decimal
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import pandas as pd  # noqa: E402
import pyarrow as pa  # noqa: E402
import smartwire  # noqa: E402
from smartwire import core, load, _arrow  # noqa: E402

FAILS = []


def check(what, ok, detail=""):
    print("%s %s %s" % ("PASS" if ok else "FAIL", what, detail if not ok else ""))
    if not ok:
        FAILS.append(what)


CALLS = []


def fake_load_rows(conn, table, rows, columns=None, schema=None,
                   create="if_missing", max_errors=0):
    CALLS.append(dict(conn=conn, table=table, rows=rows, columns=columns,
                      schema=schema, create=create, max_errors=max_errors))
    return "result"


load.load_rows = fake_load_rows


def _la(data, target, conn, **kw):
    """Call load_arrow with the real order: conn first."""
    return _arrow.load_arrow(conn, data, target, **kw)


def _ld(df, target, conn, **kw):
    return _arrow.load_dataframe(conn, df, target, **kw)


def loaded(tbl, **kw):
    del CALLS[:]
    _la(tbl, "T", "conn", **kw)
    return CALLS[0]


def refused(what, fn, *words):
    del CALLS[:]
    try:
        fn()
    except core.ProgrammingError as exc:
        text = str(exc)
        check(what, all(w in text for w in words) and not CALLS,
              "message %r, load_rows calls %d" % (text, len(CALLS)))
        return
    except Exception as exc:  # wrong class
        check(what, False, "raised %r" % (exc,))
        return
    check(what, False, "no error; the load went on: %r" % (CALLS,))


# ---- type map: every mapped type -------------------------------------
D = decimal.Decimal
UTC = datetime.timezone.utc
tbl = pa.table({
    "a8": pa.array([1, None, -128], pa.int8()),
    "a16": pa.array([1, None, -32768], pa.int16()),
    "a32": pa.array([1, None, -2**31], pa.int32()),
    "a64": pa.array([1, None, -2**63], pa.int64()),
    "f32": pa.array([1.5, None, 0.25], pa.float32()),
    "f64": pa.array([1.5, None, float("inf")], pa.float64()),
    "dec": pa.array([D("1.25"), None, D("-9.50")], pa.decimal128(5, 2)),
    "s": pa.array(["x", None, ""], pa.string()),
    "ls": pa.array(["x", None, "y"], pa.large_string()),
    "b": pa.array([True, None, False], pa.bool_()),
    "d": pa.array([datetime.date(2026, 1, 2), None,
                   datetime.date(1999, 12, 31)], pa.date32()),
    "t": pa.array([datetime.time(1, 2, 3, 4), None, datetime.time(0, 0)],
                  pa.time64("us")),
    "ts": pa.array([datetime.datetime(2026, 1, 2, 3, 4, 5, 6), None,
                    datetime.datetime(1970, 1, 1)], pa.timestamp("us")),
    "tz": pa.array([datetime.datetime(2026, 1, 2, 3, 4, 5, 6, tzinfo=UTC),
                    None, datetime.datetime(1970, 1, 1, tzinfo=UTC)],
                   pa.timestamp("us", tz="UTC")),
    "tzp": pa.array([datetime.datetime(2026, 1, 2, 3, 4, 5, 6, tzinfo=UTC),
                     None, None], pa.timestamp("us", tz="Europe/Paris")),
    "ms": pa.array([1500, None, 0], pa.timestamp("ms")),
    "bin": pa.array([b"\x00\xff", None, b""], pa.binary()),
    "lbin": pa.array([b"a", None, b"b"], pa.large_binary()),
})
c = loaded(tbl, schema="S", create="never", max_errors=3)
types = dict(c["columns"])
expect = {"a8": "BYTEINT", "a16": "SMALLINT", "a32": "INTEGER",
          "a64": "BIGINT", "f32": "REAL", "f64": "DOUBLE PRECISION",
          "dec": "NUMERIC(5,2)", "s": None, "ls": None, "b": "BOOLEAN",
          "d": "DATE", "t": "TIME", "ts": "TIMESTAMP", "tz": "TIMESTAMP",
          "tzp": "TIMESTAMP", "ms": "TIMESTAMP", "bin": None, "lbin": None}
check("every mapped type gets its NPS type", types == expect, str(types))
check("load_rows gets the target, schema, create and max_errors",
      (c["table"], c["conn"], c["schema"], c["create"], c["max_errors"])
      == ("T", "conn", "S", "never", 3))
row0, row1, row2 = c["rows"]
check("values keep their Python form",
      row0[0] == 1 and row0[6] == D("1.25") and row0[7] == "x"
      and row0[10] == datetime.date(2026, 1, 2)
      and row0[11] == datetime.time(1, 2, 3, 4)
      and row0[12] == datetime.datetime(2026, 1, 2, 3, 4, 5, 6)
      and row0[[n for n, _ in c["columns"]].index("lbin")] == b"a")
names = [n for n, _ in c["columns"]]
check("tz-aware column loads as naive UTC",
      row0[names.index("tz")] == datetime.datetime(2026, 1, 2, 3, 4, 5, 6)
      and row0[names.index("tz")].tzinfo is None)
check("a zone other than UTC stores the UTC instant",
      row0[names.index("tzp")] == datetime.datetime(2026, 1, 2, 3, 4, 5, 6))
check("timestamp[ms] widens to microseconds",
      row0[names.index("ms")] == datetime.datetime(1970, 1, 1, 0, 0, 1,
                                                   500000))
check("NULL stays None in every column", all(v is None for v in row1))
check("inf loads", row2[names.index("f64")] == float("inf"))
check("empty string stays empty", row2[names.index("s")] == "")

check("signature: conn first, like load_rows", list(__import__("inspect")
      .signature(smartwire.load_arrow).parameters)[:3] == ["conn", "table",
      "target"] and list(__import__("inspect").signature(
          smartwire.load_dataframe).parameters)[:3] == ["conn", "df", "target"])

# ---- batch and reader input ------------------------------------------
batch = pa.record_batch([pa.array([1, 2], pa.int32())], names=["x"])
check("RecordBatch loads", loaded(batch)["rows"] == [(1,), (2,)])
rdr = pa.RecordBatchReader.from_batches(batch.schema, [batch, batch])
check("RecordBatchReader loads every batch",
      loaded(rdr)["rows"] == [(1,), (2,), (1,), (2,)])
refused("a list is not an Arrow table", lambda: _la(
    [[1]], "T", "conn"), "pyarrow Table")

# ---- empty and all-null ----------------------------------------------
empty = pa.table({"i": pa.array([], pa.int64()), "s": pa.array([], pa.string()),
                  "b": pa.array([], pa.binary())})
c = loaded(empty)
check("empty table: no rows, types given, text and binary get a length",
      c["rows"] == [] and c["columns"] == [
          ("i", "BIGINT"), ("s", "NVARCHAR(255)"), ("b", "VARBINARY(255)")],
      str(c["columns"]))
c = loaded(pa.table({"s": pa.array([None, None], pa.string())}))
check("all-null string column gets a length", c["columns"] == [
    ("s", "NVARCHAR(255)")] and c["rows"] == [(None,), (None,)])
c = loaded(pa.table({"n": pa.nulls(2), "i": pa.array([1, 2], pa.int32())}))
check("null-type column (all None) loads as NULLs with the empty-text type",
      c["columns"] == [("n", "NVARCHAR(255)"), ("i", "INTEGER")]
      and c["rows"] == [(None, 1), (None, 2)], str(c))
del CALLS[:]
_ld(pd.DataFrame({"n": [None, None], "i": [1, 2]}), "T", "conn")
check("DataFrame: an all-None object column loads as NULLs",
      CALLS[0]["columns"][0] == ("n", "NVARCHAR(255)")
      and CALLS[0]["rows"] == [(None, 1), (None, 2)], str(CALLS))
check("text with a value is sized by the bulk load (no type given)",
      loaded(pa.table({"s": ["abc"]}))["columns"] == [("s", None)])

# ---- refusals ---------------------------------------------------------
for t, why in [(pa.uint8(), "unsigned"), (pa.uint64(), "unsigned"),
               (pa.float16(), "half"), (pa.date64(), "no NPS type"),
               (pa.time32("s"), "no NPS type"),
               (pa.duration("us"), "no NPS type"),
               (pa.binary(4), "no NPS type"),
               (pa.list_(pa.int32()), "no NPS type"),
               (pa.struct([("a", pa.int32())]), "no NPS type")]:
    arr = pa.nulls(1, t) if not pa.types.is_null(t) else pa.nulls(1)
    refused("refuses %s" % t,
            lambda arr=arr: _la(
                pa.table({"c": arr}), "T", "conn"), "'c'", str(t), why)
refused("refuses decimal256", lambda: _la(
    pa.table({"c": pa.array([D("1")], pa.decimal256(40, 2))}), "T", "conn"),
    "38")
refused("refuses a negative decimal scale", lambda: _la(
    pa.table({"c": pa.array([D("1E+2")], pa.decimal128(5, -2))}),
    "T", "conn"), "scale")
refused("refuses a dictionary column", lambda: _la(
    pa.table({"c": pa.array(["a", "b"]).dictionary_encode()}), "T", "conn"),
    "cast it to its value type")
refused("refuses nanoseconds that do not fit microseconds",
        lambda: _la(pa.table({"c": pa.array(
            [1500], pa.timestamp("ns"))}), "T", "conn"), "nanoseconds")
check("accepts nanoseconds that are whole microseconds",
      loaded(pa.table({"c": pa.array([1000, None], pa.timestamp("ns"))}))
      ["rows"] == [(datetime.datetime(1970, 1, 1, 0, 0, 0, 1),), (None,)])
refused("refuses NaN with the column name", lambda: _la(
    pa.table({"c": pa.array([1.0, float("nan")])}), "T", "conn"), "'c'",
    "NaN")
refused("refuses NaN in float32", lambda: _la(
    pa.table({"c": pa.array([float("nan")], pa.float32())}), "T", "conn"),
    "NaN")
check("a null is not NaN", loaded(pa.table({"c": pa.array(
    [None, 1.0])}))["rows"] == [(None,), (1.0,)])
refused("refuses a year that Python cannot hold", lambda: _la(
    pa.table({"c": pa.array([10**12], pa.timestamp("s"))}), "T", "conn"),
    "'c'")
refused("refuses a duplicate column name", lambda: _la(
    pa.Table.from_arrays([pa.array([1]), pa.array([2])], names=["a", "a"]),
    "T", "conn"), "unique")

# ---- pandas -----------------------------------------------------------
df = pd.DataFrame({
    "i": pd.array([1, None, 3], dtype="Int64"),
    "i2": [1, 2, 3],
    "f": [1.5, float("nan"), 2.5],
    "s": ["a", None, "c"],
    "b": [True, False, True],
    "d": pd.to_datetime(["2026-01-02 03:04:05.000006", None,
                         "1970-01-01 00:00:00.000000"]),
})
del CALLS[:]
_ld(df, "T", "conn", schema="S")
c = CALLS[0]
check("DataFrame: types", dict(c["columns"]) == {
    "i": "BIGINT", "i2": "BIGINT", "f": "DOUBLE PRECISION", "s": None,
    "b": "BOOLEAN", "d": "TIMESTAMP"}, str(c["columns"]))
check("DataFrame: NaN in a float column is NULL (pandas missing value)",
      c["rows"][1][2] is None)
check("DataFrame: the index is not loaded", len(c["columns"]) == 6)
check("DataFrame: datetime64[ns] with whole microseconds loads",
      c["rows"][0][5] == datetime.datetime(2026, 1, 2, 3, 4, 5, 6))
refused("DataFrame: sub-microsecond value is refused", lambda:
        _ld(pd.DataFrame({"d": pd.to_datetime(
            ["2026-01-02 03:04:05.000000006"])}), "T", "conn"), "nanoseconds")
refused("DataFrame: uint64 is refused", lambda: _ld(
    pd.DataFrame({"u": pd.array([1], dtype="uint64")}), "T", "conn"),
    "unsigned")
refused("DataFrame: categorical is refused", lambda: _ld(
    pd.DataFrame({"u": pd.Categorical(["a"])}), "T", "conn"), "value type")
refused("DataFrame: non-string column name is refused",
        lambda: _ld(pd.DataFrame({1: [1]}), "T", "conn"),
        "not a string")
refused("DataFrame: mixed object column is refused",
        lambda: _ld(pd.DataFrame({"m": [1, "a"]}),
                                      "T", "conn"), "no single type")
refused("not a DataFrame is refused", lambda: _ld(
    {"a": [1]}, "T", "conn"), "DataFrame")


# ---- fetch ------------------------------------------------------------
class FakeCursor(object):
    fetch_arrow = core.Cursor.fetch_arrow
    fetch_dataframe = core.Cursor.fetch_dataframe

    def __init__(self, desc, rows):
        self.description, self._rows = desc, rows

    def fetchall(self):
        return tuple(self._rows)


def col(name, oid):
    return (name, oid, None, None, None, None, None)


desc = [col("i1", 2500), col("i2", 21), col("i4", 23), col("i8", 20),
        col("f4", 700), col("f8", 701), col("n", 1700), col("b", 16),
        col("d", 1082), col("t", 1083), col("ts", 1184), col("v", 2568),
        col("s", 1043), col("c", 1042), col("x", 1186)]
rows = [(1, 2, 3, 4, 1.5, 2.5, D("1.25"), True, datetime.date(2026, 1, 2),
         datetime.time(1, 2, 3), datetime.datetime(2026, 1, 2, 3, 4, 5, 6),
         b"\x00\xff", "x", "y  ", "1 day"),
        (None,) * 15]
t = FakeCursor(desc, rows).fetch_arrow()
check("fetch_arrow: the Arrow type of each column",
      [str(f.type) for f in t.schema] == [
          "int8", "int16", "int32", "int64", "float", "double",
          "decimal128(38, 2)", "bool", "date32[day]", "time64[us]",
          "timestamp[us]", "binary", "string", "string", "string"],
      str(t.schema))
check("fetch_arrow: values and NULLs", t.to_pylist()[0]["n"] == D("1.25")
      and all(v is None for v in t.to_pylist()[1].values())
      and t.column("v")[0].as_py() == b"\x00\xff"
      and t.column("x")[0].as_py() == "1 day")
check("fetch_arrow: column names", t.schema.names == [d[0] for d in desc])
e = FakeCursor([col("i", 23), col("n", 1700), col("s", 25)], []).fetch_arrow()
check("fetch_arrow: empty result keeps the columns and types",
      e.num_rows == 0 and [str(f.type) for f in e.schema] == [
          "int32", "decimal128(38, 0)", "string"])
check("fetch_arrow: scale is the widest scale of the values",
      str(FakeCursor([col("n", 1700)], [(D("1"),), (D("1.250"),), (None,)])
          .fetch_arrow().schema.types[0]) == "decimal128(38, 3)")
try:
    FakeCursor(None, []).fetch_arrow()
    check("fetch_arrow without a result set is an error", False)
except core.ProgrammingError as exc:
    check("fetch_arrow without a result set is an error",
          "no result set" in str(exc))
try:
    FakeCursor([col("i", 21)], [(70000,)]).fetch_arrow()
    check("fetch_arrow: an unfit value is a DataError", False, "no error")
except core.DataError as exc:
    check("fetch_arrow: an unfit value is a DataError, naming the column",
          "'i'" in str(exc))
df = FakeCursor([col("i", 20), col("n", 1700)],
                [(2**62 + 1, D("1.5")), (None, None)]).fetch_dataframe()
check("fetch_dataframe: a big int64 with NULL stays exact",
      df["i"][0] == 2**62 + 1 and pd.isna(df["i"][1])
      and df["n"][0] == D("1.5")
      and isinstance(df["i"].dtype, pd.ArrowDtype))

# ---- the extras are optional -----------------------------------------
code = r"""
import sys
class Block(object):
    # An absent package: the import raises ImportError, as pip-less installs do.
    def find_spec(self, name, path=None, target=None):
        if name.split('.')[0] in BLOCKED:
            raise ImportError('No module named ' + name)
BLOCKED = ('pyarrow', 'pandas')
sys.meta_path.insert(0, Block())
sys.path.insert(0, %r)
import smartwire
from smartwire import core
assert 'load_arrow' in smartwire.__all__
class C(object):
    description = (('a', 23, None, None, None, None, None),)
    fetchall = lambda self: ()
    fetch_arrow = core.Cursor.fetch_arrow
    fetch_dataframe = core.Cursor.fetch_dataframe
for name, call in (
        ('load_arrow', lambda: smartwire.load_arrow(None, None, 'T')),
        ('load_dataframe', lambda: smartwire.load_dataframe(None, None, 'T')),
        ('fetch_arrow', lambda: C().fetch_arrow()),
        ('fetch_dataframe', lambda: C().fetch_dataframe())):
    try:
        call()
    except ImportError as exc:
        print(name, 'OK', str(exc))
    except Exception as exc:
        print(name, 'OTHER', repr(exc))
    else:
        print(name, 'NO ERROR')
""" % os.path.join(HERE, "..", "driver-src")
out = subprocess.run([sys.executable, "-c", code], capture_output=True,
                     text=True)
lines = dict((l.split(" ", 2)[0], l) for l in out.stdout.splitlines())
check("import smartwire works without pyarrow and pandas",
      out.returncode == 0 and len(lines) == 4, out.stderr)
for name in ("load_arrow", "load_dataframe", "fetch_arrow",
             "fetch_dataframe"):
    line = lines.get(name, "")
    check("%s without the extra: ImportError names the extra" % name,
          " OK " in line and "pyarrow" in line
          and "pip install 'smartwire[arrow]'" in line, line)
code2 = code.replace("BLOCKED = ('pyarrow', 'pandas')", "BLOCKED = ('pandas',)")
out = subprocess.run([sys.executable, "-c", code2], capture_output=True,
                     text=True)
lines = dict((l.split(" ", 2)[0], l) for l in out.stdout.splitlines())
for name in ("load_dataframe", "fetch_dataframe"):
    line = lines.get(name, "")
    check("%s without pandas (pyarrow present): names the pandas extra" % name,
          " OK " in line and "pip install 'smartwire[pandas]'" in line, line)

print("FAILED: %s" % FAILS if FAILS else "all passed")
sys.exit(1 if FAILS else 0)
