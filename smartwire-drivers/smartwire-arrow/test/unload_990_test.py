"""Offline test for #990: unload_arrow and unload_parquet read a query
through a transient external table.

A fake connection stands in for smartwire_async. It answers the describe
query with column_info and writes the bytes that NPS 7.2 and 11.2 wrote
for the same rows in the live probe (2026-12-11) to the file that the
CREATE EXTERNAL TABLE statement names.

No appliance. Run (from smartwire-drivers):
    python smartwire-arrow/test/unload_990_test.py
"""
import asyncio
import datetime as dt
import decimal
import os
import re
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python-async"))
import pyarrow as pa  # noqa: E402
import pyarrow.parquet as pq  # noqa: E402
import smartwire_async  # noqa: E402
from smartwire_async import Column, Result  # noqa: E402
import smartwire_arrow  # noqa: E402

failures = 0


def check(label, cond, detail=""):
    global failures
    print(("ok   " if cond else "FAIL ") + label + ("" if cond else ": " + str(detail)))
    if not cond:
        failures += 1


# The columns of the probe table, as smartwire_async describes them.
COLS = [Column("ID", 23), Column("B", 2500), Column("N", 1700, 12, 3),
        Column("OK", 16), Column("D", 1082), Column("TS", 1184), Column("T", 1083),
        Column("V", 1043, length=40), Column("NV", 2530, length=20),
        Column("CH", 1042, length=4), Column("VB", 2568, length=8),
        Column("IV", 1186)]
# The text columns (T, V, NV, CH, VB, IV) get a NULL indicator at the end.
# Row 2 holds the string 'NULL' in V: NPS writes it as \NULL, and writes
# a NULL of NV, CH and VB as NULL. Row 3 holds empty strings and x''.
FILE = (b"1|-5|123456789.125|1|2024-01-15|2024-01-15 10:20:30.123456|10:20:30|"
        b"a\\|b\\\\c\"q|euro \xe2\x82\xac|\xe9|\\\x00\xff\x10|1 day 02:00|0|0|0|0|0|0\n"
        b"2||||2024-02-29|2024-02-29 00:00||\\NULL|NULL|NULL|NULL||1|0|1|1|1|1\n"
        b"3|0|-.500|0|||||||||1|0|0|0|0|1\n"
        b"4|1|0|1|9999-12-31|2000-01-01 12:00:00.5||line1\\\nline2\\\rx|tab\tx|ab|NULL||1|0|0|0|1|1\n")
EXPECT = {
    "ID": [1, 2, 3, 4],
    "B": [-5, None, 0, 1],
    "N": [decimal.Decimal("123456789.125"), None, decimal.Decimal("-0.500"), decimal.Decimal("0.000")],
    "OK": [True, None, False, True],
    "D": [dt.date(2024, 1, 15), dt.date(2024, 2, 29), None, dt.date(9999, 12, 31)],
    "TS": [dt.datetime(2024, 1, 15, 10, 20, 30, 123456), dt.datetime(2024, 2, 29), None,
           dt.datetime(2000, 1, 1, 12, 0, 0, 500000)],
    "T": ["10:20:30", None, None, None],
    "V": ['a|b\\c"q', "NULL", "", "line1\nline2\rx"],
    "NV": ["euro €", None, "", "tab\tx"],
    "CH": ["é   ", None, "    ", "ab  "],
    "VB": [b"\x00\xff\x10", None, b"", None],
    "IV": ["1 day 02:00:00", None, None, None],
}


class FakeConn:
    """Answers the describe query and writes FILE for the unload."""

    def __init__(self, cols, data, count=None, fail_unload=None, opts=None):
        self.cols, self.data, self.opts = cols, data, opts or {}
        self.count = data.count(b"\n") - data.count(b"\\\n") if count is None else count
        self.fail_unload = fail_unload
        self.sql = []
        self.closed = False
        self.path = None

    async def _answer(self, sql):
        self.sql.append(sql)
        if sql.startswith("SELECT * FROM ("):
            return Result(columns=[(c.name, c.type_oid) for c in self.cols],
                          column_info=list(self.cols), command_tag="SELECT 0")
        m = re.match(r"CREATE EXTERNAL TABLE '((?:[^']|'')*)'", sql)
        assert m, sql
        self.path = m.group(1).replace("''", "'")
        if self.fail_unload:
            raise smartwire_async.SmartWireError(self.fail_unload)
        with open(self.path, "wb") as f:
            f.write(self.data)
        return Result(update_count=self.count, command_tag="INSERT 0 %d" % self.count)

    async def query(self, sql):
        return await self._answer(sql)

    async def query_params(self, sql, params):
        return await self._answer(smartwire_async._render_params(sql, params))

    async def close(self):
        self.closed = True


CFG = dict(host="h", database="d", user="u", password="p")
REAL_CONNECT = smartwire_async.connect


def run_with(conn, call):
    async def fake_connect(**kw):
        conn.opts = kw
        return conn
    smartwire_async.connect = fake_connect
    try:
        return call()
    finally:
        smartwire_async.connect = REAL_CONNECT


def raises(call, exc=Exception):
    try:
        call()
    except exc as e:
        return e
    return None


# 1. The values and types match the to_arrow types; the string 'NULL',
#    the empty string and x'' stay values; CHAR(n) is padded to n.
conn = FakeConn(COLS, FILE)
tbl = run_with(conn, lambda: smartwire_arrow.unload_arrow(sql="SELECT * FROM I990", **CFG))
check("unload_arrow returns 4 rows", tbl.num_rows == 4, tbl.num_rows)
for name, want in EXPECT.items():
    check("column %s values" % name, tbl.column(name).to_pylist() == want,
          tbl.column(name).to_pylist())
want_types = {"ID": pa.int32(), "B": pa.int8(), "N": pa.decimal128(12, 3), "OK": pa.bool_(),
              "D": pa.date32(), "TS": pa.timestamp("us"), "T": pa.string(), "V": pa.string(),
              "NV": pa.string(), "CH": pa.string(), "VB": pa.binary(), "IV": pa.string()}
check("column types match to_arrow", all(tbl.schema.field(n).type == t for n, t in want_types.items()),
      tbl.schema)
check("no indicator column in the result", tbl.column_names == [c.name for c in COLS], tbl.column_names)
check("the connection is closed", conn.closed)
unload = conn.sql[-1]
check("unload uses REMOTESOURCE 'odbc' with ESCAPECHAR", "REMOTESOURCE 'odbc'" in unload
      and "ESCAPECHAR '\\'" in unload, unload)
check("unload adds one NULL indicator per text column",
      unload.count(" IS NULL") == 6, unload)
check("the temp directory is removed", conn.path and not os.path.exists(os.path.dirname(conn.path)),
      conn.path)
check("local_data_dir confines the driver to the temp directory",
      conn.opts.get("local_data_dir") == os.path.dirname(conn.path), conn.opts)

# 2. A row count that differs from the server count raises (a lost row
#    must never read as a short result).
conn = FakeConn(COLS, FILE, count=5)
e = raises(lambda: run_with(conn, lambda: smartwire_arrow.unload_arrow(sql="SELECT 1", **CFG)))
check("row count mismatch raises", isinstance(e, smartwire_async.SmartWireError)
      and "5" in str(e) and "4" in str(e), repr(e))
check("row count mismatch: temp directory removed",
      conn.path and not os.path.exists(os.path.dirname(conn.path)))

# 3. A server that sends no row count raises.
conn = FakeConn(COLS, FILE, count=-1)
e = raises(lambda: run_with(conn, lambda: smartwire_arrow.unload_arrow(sql="SELECT 1", **CFG)))
check("no server row count raises", isinstance(e, smartwire_async.SmartWireError)
      and "no row count" in str(e), repr(e))

# 4. A failed unload raises the server error; nothing is left behind.
conn = FakeConn(COLS, FILE, fail_unload="ERROR:  boom")
e = raises(lambda: run_with(conn, lambda: smartwire_arrow.unload_arrow(sql="SELECT 1", **CFG)))
check("failed unload raises the server error", isinstance(e, smartwire_async.SmartWireError)
      and "boom" in str(e), repr(e))
check("failed unload: temp directory removed", not os.path.exists(os.path.dirname(conn.path)))
check("failed unload: the connection is closed", conn.closed)

# 5. A BC date (NPS writes NUL bytes for the year) raises and names the column.
bc = [Column("D", 1082)]
conn = FakeConn(bc, b"\x00\x00\x00\x00-03-15\n")
e = raises(lambda: run_with(conn, lambda: smartwire_arrow.unload_arrow(sql="SELECT 1", **CFG)))
check("BC date raises and names the column", isinstance(e, ValueError) and "'D'" in str(e)
      and "BC" in str(e), repr(e))

# 6. FLOAT columns: refused before the unload unless the caller accepts the
#    rounding of the external-table text (15 and 6 significant digits).
fl = [Column("F8", 701), Column("F4", 700)]
conn = FakeConn(fl, b"3.14159265358979|1.23457\n")
e = raises(lambda: run_with(conn, lambda: smartwire_arrow.unload_arrow(sql="SELECT 1", **CFG)))
check("FLOAT column refused by default", isinstance(e, ValueError) and "F8" in str(e)
      and "allow_float_rounding" in str(e), repr(e))
check("FLOAT refusal: no unload ran", not any(s.startswith("CREATE EXTERNAL") for s in conn.sql),
      conn.sql)
conn = FakeConn(fl, b"3.14159265358979|1.23457\n")
tbl = run_with(conn, lambda: smartwire_arrow.unload_arrow(sql="SELECT 1", allow_float_rounding=True,
                                                          **CFG))
check("allow_float_rounding=True reads the floats",
      tbl.column("F8").to_pylist() == [3.14159265358979] and tbl.schema.field("F4").type == pa.float32(),
      tbl)

# 7. A top-level ORDER BY is refused (the wrap loses the order); an ORDER BY
#    in parentheses, a literal or a comment is not.
# NPS ends a '--' comment at a bare CR too (live on 7.2 and 11.2): the
# ORDER BY after "--c" CR is code. A comment after a subquery keeps the
# parenthesis depth, so the ORDER BY after the subquery is top level.
for sql in ("SELECT a FROM t ORDER BY a", "select a from t order\n  by 1;",
            "SELECT a FROM t /* x */ ORDER /* y */ BY a",
            "SELECT a FROM t --c\rORDER BY a",
            "SELECT * FROM (SELECT a FROM t /* c */) x ORDER BY 1"):
    conn = FakeConn(COLS, FILE)
    e = raises(lambda: run_with(conn, lambda: smartwire_arrow.unload_arrow(sql=sql, **CFG)))
    check("top-level ORDER BY refused: %r" % sql, isinstance(e, ValueError)
          and "sort_by" in str(e) and not conn.sql, repr(e))
# NPS nests block comments: an ORDER BY inside a nested comment is no ORDER BY,
# and one after a whole nested comment is a top-level ORDER BY.
conn = FakeConn(COLS, FILE)
e = raises(lambda: run_with(conn, lambda: smartwire_arrow.unload_arrow(
    sql="SELECT a FROM t /* x /* y */ ORDER BY a */", **CFG)))
check("ORDER BY inside a nested comment accepted", e is None, repr(e))
conn = FakeConn(COLS, FILE)
e = raises(lambda: run_with(conn, lambda: smartwire_arrow.unload_arrow(
    sql="SELECT a FROM t /* /* x */ */ ORDER BY a", **CFG)))
check("ORDER BY after a nested comment refused", isinstance(e, ValueError) and "sort_by" in str(e)
      and not conn.sql, repr(e))
for sql in ("SELECT row_number() OVER (ORDER BY a) FROM t",
            "SELECT 'ORDER BY' FROM t", "SELECT a -- ORDER BY a\nFROM t",
            "SELECT a FROM t --c ORDER BY a",
            "SELECT * FROM (SELECT a FROM t /* ( */ ORDER BY a) x",
            "SELECT * FROM (SELECT a FROM t /* ) */ ORDER BY a) x",
            'SELECT "ORDER" BY_X FROM t'):
    conn = FakeConn(COLS, FILE)
    e = raises(lambda: run_with(conn, lambda: smartwire_arrow.unload_arrow(sql=sql, **CFG)))
    check("ORDER BY not at top level accepted: %r" % sql, e is None, repr(e))

# 8. Bound parameters are rendered by smartwire_async in both statements.
conn = FakeConn(COLS, FILE)
run_with(conn, lambda: smartwire_arrow.unload_arrow(sql="SELECT * FROM t WHERE v = ?",
                                                    params=["o'k"], **CFG))
check("parameters bound in describe and unload",
      all("v = 'o''k'" in s for s in conn.sql) and len(conn.sql) == 2, conn.sql)

# 9. Text decoding: a non-ASCII latin9 byte decodes with the codec; invalid
#    UTF-8 in an NVARCHAR raises 22021 (never NULL, never U+FFFD).
conn = FakeConn([Column("V", 1043)], b"\xa4|0\n")
tbl = run_with(conn, lambda: smartwire_arrow.unload_arrow(sql="SELECT 1", **CFG))
check("latin9 byte A4 is the euro sign", tbl.column("V").to_pylist() == ["€"], tbl)
conn = FakeConn([Column("V", 1043)], b"\xc3\xa9|0\n")
tbl = run_with(conn, lambda: smartwire_arrow.unload_arrow(sql="SELECT 1", **CFG))
check("latin9: valid UTF-8 bytes still decode as latin9", tbl.column("V").to_pylist() == ["Ã©"],
      tbl)
conn = FakeConn([Column("V", 1043)], b"\xc3\xa9|0\n")
tbl = run_with(conn, lambda: smartwire_arrow.unload_arrow(sql="SELECT 1", char_varchar_encoding="utf8",
                                                          **CFG))
check("utf8 setting decodes UTF-8", tbl.column("V").to_pylist() == ["é"], tbl)
conn = FakeConn([Column("NV", 2530)], b"\xe9|0\n")
e = raises(lambda: run_with(conn, lambda: smartwire_arrow.unload_arrow(sql="SELECT 1", **CFG)))
check("invalid UTF-8 in NVARCHAR raises 22021", isinstance(e, smartwire_async.SmartWireError)
      and e.sqlstate == "22021" and "NV" in str(e), repr(e))

# 9b. TIME, TIMETZ and INTERVAL: the unload text (measured) becomes the
#     to_arrow text (measured on the same rows).
tcols = [Column("TZ", 1266), Column("T", 1083), Column("IV", 1186)]
tfile = (b"10:20+01|10:20:30.5|-1 day -02:00|0|0|0\n"
         b"10:20:30-05:30|00:00|3 month 00:00:01|0|0|0\n"
         b"00:00+00||-00:30|0|1|0\n"
         b"|||1|1|1\n"
         b"||1 year 2 month |1|1|0\n"
         b"||-2 day |1|1|0\n"
         b"||1 year -1 month 1 day 00:00:00.5|1|1|0\n")
conn = FakeConn(tcols, tfile)
tbl = run_with(conn, lambda: smartwire_arrow.unload_arrow(sql="SELECT 1", **CFG))
check("TIMETZ text as to_arrow", tbl.column("TZ").to_pylist() ==
      ["10:20:00+01", "10:20:30-05:30", "00:00:00+00", None, None, None, None], tbl.column("TZ"))
check("TIME text as to_arrow", tbl.column("T").to_pylist() ==
      ["10:20:30.5", "00:00:00", None, None, None, None, None], tbl.column("T"))
check("INTERVAL text as to_arrow", tbl.column("IV").to_pylist() ==
      ["-1 day -02:00:00", "3 mons 00:00:01", "-00:30:00", None, "1 year 2 mons", "-2 days",
       "1 year -1 mon 1 day 00:00:00.5"], tbl.column("IV"))
for bad in (b"3 fortnight", b"", b"1 day 2"):
    conn = FakeConn([Column("IV", 1186)], bad + b"|0\n")
    e = raises(lambda: run_with(conn, lambda: smartwire_arrow.unload_arrow(sql="SELECT 1", **CFG)))
    check("INTERVAL text %r raises and names the column" % bad, isinstance(e, ValueError)
          and "'IV'" in str(e), repr(e))

# 10. A bad indicator (a shifted file) raises instead of a wrong NULL.
conn = FakeConn([Column("V", 1043)], b"x|2\n")
e = raises(lambda: run_with(conn, lambda: smartwire_arrow.unload_arrow(sql="SELECT 1", **CFG)))
check("indicator other than 0 or 1 raises", isinstance(e, smartwire_async.SmartWireError), repr(e))

# 11. One INT column: a NULL row is an empty line, and it counts.
conn = FakeConn([Column("I", 23)], b"1\n\n3\n")
tbl = run_with(conn, lambda: smartwire_arrow.unload_arrow(sql="SELECT 1", **CFG))
check("an empty line is a NULL row", tbl.column("I").to_pylist() == [1, None, 3], tbl)

# 12. Zero rows: an empty file gives an empty typed table.
conn = FakeConn(COLS, b"", count=0)
tbl = run_with(conn, lambda: smartwire_arrow.unload_arrow(sql="SELECT 1", **CFG))
check("zero rows give an empty typed table", tbl.num_rows == 0
      and tbl.schema.field("N").type == pa.decimal128(12, 3), tbl.schema)

# 13. The caller's local_data_dir stays: the temp directory goes below it.
with tempfile.TemporaryDirectory() as root:
    conn = FakeConn(COLS, FILE)
    run_with(conn, lambda: smartwire_arrow.unload_arrow(sql="SELECT 1", local_data_dir=root, **CFG))
    check("caller local_data_dir kept", conn.opts.get("local_data_dir") == root
          and os.path.dirname(os.path.dirname(conn.path)) == root, (conn.opts, conn.path))
    check("temp directory below local_data_dir removed", os.listdir(root) == [], os.listdir(root))

# 14. unload_parquet writes the same table, refuses to replace a file,
#     and leaves no partial file on a failure.
with tempfile.TemporaryDirectory() as out:
    dest = os.path.join(out, "i990.parquet")
    conn = FakeConn(COLS, FILE)
    n = run_with(conn, lambda: smartwire_arrow.unload_parquet(dest, sql="SELECT 1", **CFG))
    back = pq.read_table(dest)
    check("unload_parquet returns the row count", n == 4, n)
    check("parquet holds the same values", all(back.column(k).to_pylist() == v for k, v in EXPECT.items()),
          back)
    conn = FakeConn(COLS, FILE)
    e = raises(lambda: run_with(conn, lambda: smartwire_arrow.unload_parquet(dest, sql="SELECT 1", **CFG)))
    check("existing parquet file refused before the unload", isinstance(e, FileExistsError)
          and not conn.sql, repr(e))
    conn = FakeConn(COLS, FILE[:-1] + b"\n", count=9)
    e = raises(lambda: run_with(conn, lambda: smartwire_arrow.unload_parquet(
        os.path.join(out, "bad.parquet"), sql="SELECT 1", **CFG)))
    check("failed parquet unload raises", isinstance(e, smartwire_async.SmartWireError), repr(e))
    check("failed parquet unload leaves no file", sorted(os.listdir(out)) == ["i990.parquet"],
          os.listdir(out))
    conn = FakeConn(COLS, FILE)
    n = run_with(conn, lambda: smartwire_arrow.unload_parquet(dest, sql="SELECT 1", overwrite=True,
                                                              **CFG))
    check("overwrite=True replaces the file", n == 4 and pq.read_table(dest).num_rows == 4)

# 15. The async forms give the same result.
conn = FakeConn(COLS, FILE)
tbl = run_with(conn, lambda: asyncio.run(smartwire_arrow.unload_arrow_async(sql="SELECT 1", **CFG)))
check("unload_arrow_async gives the same rows", tbl.column("V").to_pylist() == EXPECT["V"], tbl)

# 16. No row value in an error text: a value can be personal data, and
#     the error texts go to logs. The error names the column (and the row
#     where it can), never the value. The cause is not chained either.
import traceback  # noqa: E402
SECRET = "SECRET4711"


def leaks(e):
    return e is None or SECRET in "".join(traceback.format_exception(type(e), e, e.__traceback__))


for cols, data, what in (([Column("IV", 1186)], b"3 " + SECRET.encode() + b"|0\n", "INTERVAL unit"),
                         ([Column("IV", 1186)], b"1 day " + SECRET.encode() + b":00|0\n",
                          "INTERVAL time part"),
                         ([Column("I", 23)], SECRET.encode() + b"\n", "INT cast"),
                         ([Column("D", 1082)], SECRET.encode() + b"\n", "DATE cast")):
    conn = FakeConn(cols, data)
    e = raises(lambda: run_with(conn, lambda: smartwire_arrow.unload_arrow(sql="SELECT 1", **CFG)))
    check("unload: bad %s raises with no value in the error" % what,
          isinstance(e, ValueError) and not leaks(e) and repr(cols[0].name) in str(e), repr(e))
for oid, value, what in ((2568, "Z" + SECRET, "VARBINARY"), (23, SECRET, "INT"),
                         (1082, SECRET + "-01-01", "DATE")):
    e = raises(lambda: smartwire_arrow._to_table([("C", oid)], [["1" if oid == 23 else None],
                                                                [value]]))
    check("to_arrow: bad %s raises with the row and no value" % what,
          isinstance(e, ValueError) and not leaks(e) and "'C'" in str(e) and "row 2" in str(e),
          repr(e))
e = raises(lambda: smartwire_arrow._to_table([("N", 1700, 5, 2)], [["1" + SECRET[-4:] + "000.5"]]))
check("to_arrow: NUMERIC that does not fit: no value", isinstance(e, ValueError)
      and "4711" not in "".join(traceback.format_exception(type(e), e, e.__traceback__)), repr(e))


# 17. A cancel during the file read (Ctrl-C, asyncio.wait_for) waits for
#     the reader thread before the cleanup. Before the fix the task ended
#     at once: the thread then read a removed temp directory and wrote to
#     a closed Parquet writer. The reader stops after its current batch.
import errno  # noqa: E402
import logging  # noqa: E402
import threading  # noqa: E402
import time  # noqa: E402
from smartwire_arrow import _unload as U  # noqa: E402


class LogCatch(logging.Handler):
    def __init__(self):
        super().__init__(logging.WARNING)
        self.texts = []

    def emit(self, record):
        self.texts.append(record.getMessage())


def cancel_mid_read(make_call, out_dir):
    events = []
    entered = threading.Event()
    real_convert, real_writer = U._convert, pq.ParquetWriter
    conn = FakeConn(COLS, FILE)

    def slow_convert(batch, specs, codec):
        entered.set()
        time.sleep(0.5)
        events.append(("convert-done", os.path.isdir(os.path.dirname(conn.path))))
        return real_convert(batch, specs, codec)

    class Writer(real_writer):
        def write_batch(self, *a, **k):
            events.append(("write_batch",))
            return super().write_batch(*a, **k)

    async def main():
        task = asyncio.ensure_future(make_call())
        while not entered.is_set():
            await asyncio.sleep(0.01)
        task.cancel()
        try:
            await task
            events.append(("no-cancel",))
        except asyncio.CancelledError:
            events.append(("cancel-seen",))
        # Give a thread that still runs the time to show itself.
        await asyncio.sleep(0.8)

    U._convert, pq.ParquetWriter = slow_convert, Writer
    try:
        run_with(conn, lambda: asyncio.run(main()))
    finally:
        U._convert, pq.ParquetWriter = real_convert, real_writer
    return conn, events


with tempfile.TemporaryDirectory() as out:
    for what, make in (
            ("unload_parquet_async", lambda: smartwire_arrow.unload_parquet_async(
                os.path.join(out, "c.parquet"), sql="SELECT 1", **CFG)),
            ("unload_arrow_async", lambda: smartwire_arrow.unload_arrow_async(
                sql="SELECT 1", **CFG))):
        conn, events = cancel_mid_read(make, out)
        names = [e[0] for e in events]
        check("%s cancel: CancelledError raised" % what, "cancel-seen" in names, events)
        check("%s cancel: the reader thread ended before the cancel returned" % what,
              names[:2] == ["convert-done", "cancel-seen"], events)
        check("%s cancel: the temp directory stayed while the thread read" % what,
              events and events[0] == ("convert-done", True), events)
        check("%s cancel: no batch written after the cancel" % what, "write_batch" not in names,
              events)
        check("%s cancel: temp directory removed" % what,
              not os.path.exists(os.path.dirname(conn.path)), conn.path)
        check("%s cancel: no file left" % what, os.listdir(out) == [], os.listdir(out))

# 18. A file that appears at the target path during the unload is never
#     replaced: FileExistsError, and the file keeps its bytes.


class RacingConn(FakeConn):
    def __init__(self, target, *a, **k):
        super().__init__(*a, **k)
        self.target = target

    async def _answer(self, sql):
        res = await super()._answer(sql)
        if sql.startswith("CREATE EXTERNAL"):
            with open(self.target, "wb") as f:
                f.write(b"theirs")
        return res


with tempfile.TemporaryDirectory() as out:
    dest = os.path.join(out, "race.parquet")
    conn = RacingConn(dest, COLS, FILE)
    e = raises(lambda: run_with(conn, lambda: smartwire_arrow.unload_parquet(dest, sql="SELECT 1",
                                                                             **CFG)))
    check("file that appeared during the unload: FileExistsError", isinstance(e, FileExistsError),
          repr(e))
    check("file that appeared during the unload: bytes unchanged",
          open(dest, "rb").read() == b"theirs")
    check("file that appeared during the unload: no part file left", os.listdir(out) == ["race.parquet"],
          os.listdir(out))

# 19. A part file that cannot be removed (Windows: another process holds
#     it open) logs a WARNING. The primary error stays the error.
with tempfile.TemporaryDirectory() as out:
    real_unlink = os.unlink

    def busy_unlink(p, *a, **k):
        if str(p).endswith(".part"):
            raise PermissionError(errno.EACCES, "The process cannot access the file", p)
        return real_unlink(p, *a, **k)

    catch = LogCatch()
    logging.getLogger("smartwire_arrow").addHandler(catch)
    os.unlink = busy_unlink
    try:
        conn = FakeConn(COLS, FILE, count=9)
        e = raises(lambda: run_with(conn, lambda: smartwire_arrow.unload_parquet(
            os.path.join(out, "busy.parquet"), sql="SELECT 1", **CFG)))
    finally:
        os.unlink = real_unlink
        logging.getLogger("smartwire_arrow").removeHandler(catch)
    check("part file busy: the row count error stays the error",
          isinstance(e, smartwire_async.SmartWireError) and "9" in str(e), repr(e))
    check("part file busy: WARNING logged", any(".part" in t for t in catch.texts), catch.texts)

# 20. The Parquet file gets the mode of a new file (umask), as any other
#     file the application writes; a private temp file is 0600.
if os.name == "posix":
    with tempfile.TemporaryDirectory() as out:
        old = os.umask(0o027)
        try:
            conn = FakeConn(COLS, FILE)
            dest = os.path.join(out, "mode.parquet")
            run_with(conn, lambda: smartwire_arrow.unload_parquet(dest, sql="SELECT 1", **CFG))
            mode = os.stat(dest).st_mode & 0o777
        finally:
            os.umask(old)
        check("parquet file mode follows the umask", mode == 0o640, oct(mode))

# 21. A file system with no hard links (exFAT, some network shares): the
#     file is copied with O_EXCL, so an existing file is still never
#     replaced.
with tempfile.TemporaryDirectory() as out:
    real_link = os.link

    def no_link(src, dst, *a, **k):
        raise OSError(errno.EPERM, "Operation not permitted")

    os.link = no_link
    try:
        dest = os.path.join(out, "nolink.parquet")
        conn = FakeConn(COLS, FILE)
        n = run_with(conn, lambda: smartwire_arrow.unload_parquet(dest, sql="SELECT 1", **CFG))
        check("no hard links: the file is written", n == 4 and pq.read_table(dest).num_rows == 4, n)
        check("no hard links: no part file left", os.listdir(out) == ["nolink.parquet"],
              os.listdir(out))
        dest2 = os.path.join(out, "race2.parquet")
        conn = RacingConn(dest2, COLS, FILE)
        e = raises(lambda: run_with(conn, lambda: smartwire_arrow.unload_parquet(
            dest2, sql="SELECT 1", **CFG)))
        check("no hard links: file that appeared is not replaced", isinstance(e, FileExistsError)
              and open(dest2, "rb").read() == b"theirs", repr(e))
        check("no hard links: no part file left after the refusal",
              sorted(os.listdir(out)) == ["nolink.parquet", "race2.parquet"], os.listdir(out))
    finally:
        os.link = real_link

# 22. SQL that ends with a -- comment: the wrap puts the closing
#     parenthesis on a new line, so the comment does not hide it.


def strip_line_comments(sql):
    return re.sub(r"--[^\n]*", "", sql)


conn = FakeConn(COLS, FILE)
tbl = run_with(conn, lambda: smartwire_arrow.unload_arrow(sql="SELECT * FROM I990 -- the note",
                                                          **CFG))
check("trailing -- comment: both statements keep the wrap",
      len(conn.sql) == 2 and all("SW_UNLOAD_Q" in strip_line_comments(s) for s in conn.sql),
      conn.sql)

print("%d failure(s)" % failures)
sys.exit(1 if failures else 0)
