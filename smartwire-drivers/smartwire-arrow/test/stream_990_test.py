"""Offline test for #990: stream_arrow and stream_arrow_async give the
result as Arrow record batches over smartwire_async conn.stream(), with
bounded memory.

A fake connection stands in for smartwire_async. Its stream() counts the
rows that the reader pulls, so the test sees that a batch is made before
the next rows are read.

No appliance. Run (from smartwire-drivers):
    python smartwire-arrow/test/stream_990_test.py
"""
import asyncio
import decimal
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python-async"))
import pyarrow as pa  # noqa: E402
import smartwire_async  # noqa: E402
from smartwire_async import Column  # noqa: E402
import smartwire_arrow  # noqa: E402

failures = 0


def check(label, cond, detail=""):
    global failures
    print(("ok   " if cond else "FAIL ") + label + ("" if cond else ": " + str(detail)))
    if not cond:
        failures += 1


COLS = [Column("ID", 23), Column("N", 1700, 10, 2), Column("D", 1082), Column("V", 1043, length=10)]


def rows(n):
    return [[str(i), "%d.25" % i, "2024-01-%02d" % (i % 28 + 1), None if i % 3 else "v%d" % i]
            for i in range(n)]


class FakeStream:
    def __init__(self, conn, data, cols, fail_at=None):
        self.conn, self.data, self.cols, self.fail_at = conn, data, cols, fail_at
        self.pulled = 0
        self.columns, self.column_info = [], []
        self.closed = False

    async def __aenter__(self):
        return self

    async def __aexit__(self, *exc):
        await self.aclose()

    def __aiter__(self):
        return self

    async def __anext__(self):
        if self.fail_at is not None and self.pulled == self.fail_at:
            raise smartwire_async.SmartWireError("ERROR:  boom", sqlstate="22021")
        # The driver sets columns when the first row (or the end) arrives.
        self.columns = [(c.name, c.type_oid) for c in self.cols]
        self.column_info = list(self.cols)
        if self.pulled >= len(self.data):
            raise StopAsyncIteration
        self.pulled += 1
        return list(self.data[self.pulled - 1])

    async def aclose(self):
        self.closed = True
        self.conn.events.append(("aclose", self.pulled))


class FakeConn:
    def __init__(self, data, cols=COLS, fail_at=None):
        self.data, self.cols, self.fail_at = data, cols, fail_at
        self.events = []
        self.sql = None
        self.stream_obj = None
        self.opts = None

    def stream(self, sql, params=None, fetch_size=1000, timeout=None):
        if params is not None:   # as smartwire_async 0.3.27 stream(sql, params)
            sql = smartwire_async._render_params(sql, params)
        self.sql, self.fetch_size, self.timeout = sql, fetch_size, timeout
        self.stream_obj = FakeStream(self, self.data, self.cols, self.fail_at)
        return self.stream_obj

    async def close(self):
        self.events.append(("close", self.stream_obj.pulled if self.stream_obj else None))


CFG = dict(host="h", database="d", user="u", password="p")
REAL_CONNECT = smartwire_async.connect


def use(conn):
    async def fake_connect(**kw):
        conn.opts = kw
        return conn
    smartwire_async.connect = fake_connect


def restore():
    smartwire_async.connect = REAL_CONNECT


try:
    # 1. The reader gives typed batches of batch_rows rows; the schema is
    #    the to_arrow schema; all rows arrive.
    conn = FakeConn(rows(25))
    use(conn)
    reader = smartwire_arrow.stream_arrow(sql="SELECT * FROM t", batch_rows=10, fetch_size=7,
                                          timeout=30, **CFG)
    check("stream_arrow returns a RecordBatchReader", isinstance(reader, pa.RecordBatchReader),
          type(reader))
    check("schema as to_arrow", reader.schema == pa.schema(
        [("ID", pa.int32()), ("N", pa.decimal128(10, 2)), ("D", pa.date32()), ("V", pa.string())]),
        reader.schema)
    check("at most one batch read before the first batch is used", conn.stream_obj.pulled <= 10,
          conn.stream_obj.pulled)
    sizes = []
    first = reader.read_next_batch()
    sizes.append(first.num_rows)
    check("the second batch is not read before it is asked for", conn.stream_obj.pulled <= 11,
          conn.stream_obj.pulled)
    for b in reader:
        sizes.append(b.num_rows)
    check("batches of batch_rows rows", sizes == [10, 10, 5], sizes)
    check("fetch_size and timeout reach conn.stream", conn.fetch_size == 7 and conn.timeout == 30,
          (conn.fetch_size, conn.timeout))
    check("text_values=True asked from the driver", conn.opts.get("text_values") is True, conn.opts)
    check("stream and connection closed at the end",
          conn.events[-2:] == [("aclose", 25), ("close", 25)], conn.events)

    # 2. The values equal to_arrow's conversion of the same rows.
    conn = FakeConn(rows(25))
    use(conn)
    tbl = smartwire_arrow.stream_arrow(sql="SELECT 1", **CFG).read_all()
    ref = smartwire_arrow._to_table([(c.name, c.type_oid, c.precision, c.scale) for c in COLS],
                                    rows(25))
    check("read_all equals to_arrow's table", tbl.equals(ref), tbl)

    # 3. An early close drains the stream (aclose, no cancel) and closes the
    #    connection after it, never before.
    conn = FakeConn(rows(100))
    use(conn)
    reader = smartwire_arrow.stream_arrow(sql="SELECT 1", batch_rows=10, **CFG)
    reader.read_next_batch()
    reader.close()
    # pyarrow keeps the Python iterator until the reader object goes; the
    # drop runs the cleanup.
    del reader
    check("early close: stream aclose, then connection close",
          [e[0] for e in conn.events] == ["aclose", "close"], conn.events)

    # 3b. A reader dropped before its first batch still drains and closes.
    conn = FakeConn(rows(100))
    use(conn)
    reader = smartwire_arrow.stream_arrow(sql="SELECT 1", batch_rows=10, **CFG)
    del reader
    check("reader dropped before the first batch: drained and closed",
          [e[0] for e in conn.events] == ["aclose", "close"], conn.events)

    # 4. Zero rows: the reader has the schema and no batch.
    conn = FakeConn([])
    use(conn)
    tbl = smartwire_arrow.stream_arrow(sql="SELECT 1", **CFG).read_all()
    check("zero rows: typed empty table", tbl.num_rows == 0 and tbl.schema.field("N").type
          == pa.decimal128(10, 2), tbl.schema)

    # 5. A driver error in the middle raises from the reader (never a short
    #    result) and closes the connection.
    conn = FakeConn(rows(50), fail_at=23)
    use(conn)
    reader = smartwire_arrow.stream_arrow(sql="SELECT 1", batch_rows=10, **CFG)
    got, err = 0, None
    try:
        for b in reader:
            got += b.num_rows
    except smartwire_async.SmartWireError as e:
        err = e
    check("error in the middle raises", err is not None and err.sqlstate == "22021", repr(err))
    check("error: rows before the error are not a full result", got == 20, got)
    check("error: connection closed", conn.events and conn.events[-1][0] == "close", conn.events)

    # 6. A NUMERIC value that does not fit the declared type raises and
    #    names the column: a batch never changes the schema.
    conn = FakeConn([["1", "123456789012.5", None, None]])
    use(conn)
    try:
        smartwire_arrow.stream_arrow(sql="SELECT 1", **CFG).read_all()
        err = None
    except ValueError as e:
        err = e
    check("value that does not fit raises with the column", err is not None and "N" in str(err),
          repr(err))

    # 7. NUMERIC with no declared size: decimal128(38,10); a value that does
    #    not fit raises (no string column in the middle of a stream).
    nocols = [Column("X", 1700)]
    conn = FakeConn([["1.5"], ["1" * 30]], cols=nocols)
    use(conn)
    try:
        smartwire_arrow.stream_arrow(sql="SELECT 1", batch_rows=1, **CFG).read_all()
        err = None
    except ValueError as e:
        err = e
    check("undeclared NUMERIC that does not fit raises", err is not None and "X" in str(err),
          repr(err))

    # 8. Bound parameters: the driver's own rendering, quotes doubled.
    conn = FakeConn(rows(1))
    use(conn)
    smartwire_arrow.stream_arrow(sql="SELECT * FROM t WHERE v = ?", params=["o'k"], **CFG).read_all()
    check("parameter rendered by smartwire_async", conn.sql == "SELECT * FROM t WHERE v = 'o''k'",
          conn.sql)

    # 9. The async form: async with / async for, the same batches.
    async def run_async():
        conn = FakeConn(rows(25))
        use(conn)
        out = []
        async with smartwire_arrow.stream_arrow_async(sql="SELECT 1", batch_rows=10, **CFG) as s:
            schema = s.schema
            async for b in s:
                out.append(b.num_rows)
        return conn, schema, out
    conn, schema, out = asyncio.run(run_async())
    check("async: schema and batches", schema.field("ID").type == pa.int32() and out == [10, 10, 5],
          (schema, out))
    check("async: closed at the end", [e[0] for e in conn.events] == ["aclose", "close"], conn.events)

    # 9b. The async form with a plain async for (no async with): an error
    #     in the middle closes the stream and the connection.
    async def run_async_error():
        conn = FakeConn(rows(50), fail_at=23)
        use(conn)
        s = await smartwire_arrow.stream_arrow_async(sql="SELECT 1", batch_rows=10, **CFG).open()
        try:
            async for _ in s:
                pass
        except smartwire_async.SmartWireError:
            pass
        return conn
    conn = asyncio.run(run_async_error())
    check("async error without async with: closed",
          [e[0] for e in conn.events] == ["aclose", "close"], conn.events)

    # 10. batch_rows below 1 raises before any connection.
    conn = FakeConn(rows(1))
    use(conn)
    try:
        smartwire_arrow.stream_arrow(sql="SELECT 1", batch_rows=0, **CFG)
        err = None
    except ValueError as e:
        err = e
    check("batch_rows=0 raises before connect", err is not None and conn.opts is None, repr(err))

    # 11. A decimal value keeps every digit.
    conn = FakeConn([["1", "12345678.99", None, None]])
    use(conn)
    tbl = smartwire_arrow.stream_arrow(sql="SELECT 1", **CFG).read_all()
    check("NUMERIC exact", tbl.column("N").to_pylist() == [decimal.Decimal("12345678.99")], tbl)

    # 12. A reader dropped inside a running event loop (a notebook cell, an
    #     async web handler) cannot run its private loop in that thread.
    #     The drain must still run (the socket never closes in the middle
    #     of an answer, #188), and a WARNING says why it runs elsewhere.
    import logging
    import time

    class LogCatch(logging.Handler):
        def __init__(self):
            super().__init__(logging.WARNING)
            self.texts = []

        def emit(self, record):
            self.texts.append(record.getMessage())

    unraisable = []
    old_hook = sys.unraisablehook
    sys.unraisablehook = lambda u: unraisable.append(repr(u.exc_value))
    catch = LogCatch()
    logging.getLogger("smartwire_arrow").addHandler(catch)
    try:
        conn = FakeConn(rows(100))
        use(conn)
        holder = [smartwire_arrow.stream_arrow(sql="SELECT 1", batch_rows=10, **CFG)]
        holder[0].read_next_batch()

        async def drop_inside_loop():
            holder.clear()

        asyncio.run(drop_inside_loop())
        end = time.monotonic() + 5
        while len(conn.events) < 2 and time.monotonic() < end:
            time.sleep(0.02)
    finally:
        sys.unraisablehook = old_hook
        logging.getLogger("smartwire_arrow").removeHandler(catch)
    check("dropped inside a running loop: drained, then closed",
          [e[0] for e in conn.events] == ["aclose", "close"], conn.events)
    check("dropped inside a running loop: no ignored exception", unraisable == [], unraisable)
    check("dropped inside a running loop: WARNING logged",
          any("running event loop" in t for t in catch.texts), catch.texts)
finally:
    restore()

print("%d failure(s)" % failures)
sys.exit(1 if failures else 0)
