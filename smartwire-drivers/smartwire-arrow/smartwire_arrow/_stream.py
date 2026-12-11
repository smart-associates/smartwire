"""#990: the result of a query as Arrow record batches, with bounded memory.

fetch_arrow keeps every row of res.rows before it builds the table. Here
smartwire_async conn.stream() (#816) gives the rows as the caller reads
them, and each group of batch_rows rows becomes one RecordBatch. At most
one group of Python rows and the driver's own buffer (three fetch_size
batches) are in memory at one time.

The close rules are those of conn.stream(): an early close reads the rest
of the answer and drops it, with no cancel request, and the socket never
closes in the middle of an answer (NPS 7.2 restarts, #188). The
connection closes only after the stream has ended or drained.
"""

import asyncio
import itertools
import logging
import threading
from typing import Any, Dict, List, Optional, Sequence

import pyarrow as pa

_log = logging.getLogger("smartwire_arrow")

def _schema(column_info) -> pa.Schema:
    """The Arrow schema of to_arrow, from the declared column types."""
    from . import _OID_NUMERIC, _arrow_type
    fields = []
    for c in column_info:
        typ = _arrow_type(c.type_oid)
        if (c.type_oid == _OID_NUMERIC and c.precision is not None and c.scale is not None
                and 1 <= c.precision <= 38):
            typ = pa.decimal128(c.precision, c.scale)
        fields.append(pa.field(c.name, typ))
    return pa.schema(fields)


class ArrowBatchStream:
    """The rows of one SELECT as pyarrow.RecordBatch objects.

    Use it with `async with stream_arrow_async(...) as s: async for batch in s`.
    `schema` is set after the stream opens. aclose() ends the stream (a
    drain, no cancel) and then closes the connection; it is safe to call
    twice."""

    def __init__(self, connect_kw: Dict[str, Any], sql: str, params: Optional[Sequence],
                 batch_rows: int, fetch_size: int, timeout: Optional[float]):
        if not isinstance(batch_rows, int) or isinstance(batch_rows, bool) or batch_rows < 1:
            raise ValueError("smartwire_arrow: batch_rows must be an int of 1 or more (got %r)"
                             % (batch_rows,))
        self._kw, self._sql, self._params = connect_kw, sql, params
        self._batch_rows, self._fetch_size, self._timeout = batch_rows, fetch_size, timeout
        self._conn = None
        self._rows = None
        self._pending: Optional[pa.RecordBatch] = None
        self._done = False
        self.schema: Optional[pa.Schema] = None
        self._cols: List[tuple] = []

    async def open(self) -> "ArrowBatchStream":
        from . import smartwire_async
        sql = self._sql
        if self._params:
            # The driver's own rendering of '?' values (the one of
            # query_params): conn.stream() takes the SQL text only.
            sql = smartwire_async._render_params(sql, self._params)
        self._conn = await smartwire_async.connect(**self._kw)
        try:
            self._rows = self._conn.stream(sql, fetch_size=self._fetch_size,
                                           timeout=self._timeout)
            await self._rows.__aenter__()
            # The driver knows the columns after the first row or the end,
            # so the first batch is read now, and the schema comes with it.
            first = await self._take()
            info = self._rows.column_info
            self.schema = _schema(info)
            self._cols = [(c.name, c.type_oid, c.precision, c.scale) for c in info]
            self._pending = self._batch(first) if first else None
        except BaseException:
            await self.aclose()
            raise
        return self

    async def _take(self) -> List[List[Any]]:
        rows: List[List[Any]] = []
        while not self._done and len(rows) < self._batch_rows:
            try:
                rows.append(await self._rows.__anext__())
            except StopAsyncIteration:
                self._done = True
        return rows

    def _batch(self, rows: List[List[Any]]) -> pa.RecordBatch:
        from . import _to_table
        tbl = _to_table(self._cols, rows)
        for got, want in zip(tbl.schema, self.schema):
            if got.type != want.type:
                # to_arrow gives a string column for a NUMERIC with no size
                # whose values do not fit decimal128(38,10). A stream cannot
                # change the type of a column after its first batch.
                raise ValueError("smartwire_arrow: column %r: a value does not fit %s; cast the"
                                 " column in the SQL" % (want.name, want.type))
        return pa.RecordBatch.from_arrays([tbl.column(i).combine_chunks()
                                           for i in range(tbl.num_columns)], schema=self.schema)

    def __aiter__(self) -> "ArrowBatchStream":
        return self

    async def __anext__(self) -> pa.RecordBatch:
        if self._pending is not None:
            batch, self._pending = self._pending, None
            return batch
        try:
            rows = await self._take()
        except BaseException:
            await self.aclose()
            raise
        if not rows:
            await self.aclose()
            raise StopAsyncIteration
        try:
            return self._batch(rows)
        except BaseException:
            await self.aclose()
            raise

    async def aclose(self) -> None:
        rows, conn = self._rows, self._conn
        self._rows = self._conn = None
        try:
            if rows is not None:
                await rows.aclose()
        finally:
            if conn is not None:
                await conn.close()

    async def __aenter__(self) -> "ArrowBatchStream":
        if self._conn is None and self.schema is None:
            await self.open()
        return self

    async def __aexit__(self, exc_type, exc, tb) -> None:
        await self.aclose()


def _connect_kw(host, database, user, password, port, security_level,
                char_varchar_encoding, connect_opts) -> Dict[str, Any]:
    # #453: text_values=True, as _fetch: _parse reads the server's text,
    # which keeps BC dates.
    return dict(host=host, database=database, user=user, password=password, port=port,
                security_level=security_level, char_varchar_encoding=char_varchar_encoding,
                **{**connect_opts, "text_values": True})


def stream_arrow_async(*, host: str, database: str, user: str, password: str, sql: str,
                       params: Optional[Sequence] = None, port: int = 5480,
                       security_level: int = 0, char_varchar_encoding: str = "latin9",
                       batch_rows: int = 10000, fetch_size: int = 1000,
                       timeout: Optional[float] = None, **connect_opts) -> ArrowBatchStream:
    """An ArrowBatchStream for an async application:

        async with stream_arrow_async(..., sql=...) as s:
            async for batch in s: ...

    See stream_arrow for the options."""
    return ArrowBatchStream(
        _connect_kw(host, database, user, password, port, security_level,
                    char_varchar_encoding, connect_opts),
        sql, params, batch_rows, fetch_size, timeout)


def _drain_and_close(loop: asyncio.AbstractEventLoop, s: ArrowBatchStream) -> None:
    try:
        loop.run_until_complete(s.aclose())
    finally:
        loop.close()


def _finish(loop: asyncio.AbstractEventLoop, s: ArrowBatchStream) -> None:
    """Drain the stream and close the connection on the private loop.

    The reader can be dropped in a thread where another event loop runs
    (a notebook cell, an async handler). That thread cannot run the
    private loop: run_until_complete raises there, and the socket would
    close in the middle of the answer when the objects go (NPS 7.2
    restarts, #188). So the drain then runs in a helper thread. The
    thread is not a daemon: the process waits for the drain at exit."""
    try:
        asyncio.get_running_loop()
    except RuntimeError:
        _drain_and_close(loop, s)
        return
    _log.warning("smartwire_arrow: a stream_arrow reader was closed inside a running event"
                 " loop; the stream drains in a helper thread. Use stream_arrow_async in"
                 " async code")

    def run() -> None:
        try:
            _drain_and_close(loop, s)
        except BaseException as e:  # a thread has no caller to raise to
            _log.warning("smartwire_arrow: the drain of a dropped stream failed: %s: %s",
                         type(e).__name__, e)

    threading.Thread(target=run, name="smartwire_arrow-drain", daemon=False).start()


def stream_arrow(*, host: str, database: str, user: str, password: str, sql: str,
                 params: Optional[Sequence] = None, port: int = 5480, security_level: int = 0,
                 char_varchar_encoding: str = "latin9", batch_rows: int = 10000,
                 fetch_size: int = 1000, timeout: Optional[float] = None,
                 **connect_opts) -> pa.RecordBatchReader:
    """Run ONE SELECT and return a pyarrow.RecordBatchReader that reads the
    rows as the caller reads the batches. The column types are those of
    to_arrow. Each batch holds batch_rows rows (the last one fewer).

    fetch_size and timeout go to smartwire_async conn.stream(): timeout
    cancels the statement when the server is slower than that. Read the
    reader to its end, or drop it (del reader): pyarrow keeps the batch
    source until the reader object goes, and reader.close() alone does not
    end the stream. The early end reads the rest of the answer with no
    cancel request, then closes the connection. A
    NUMERIC value that does not fit its Arrow type raises ValueError: a
    stream never changes a column type. Do not call this inside a running
    event loop: use stream_arrow_async there. char_varchar_encoding and
    connect_opts: see fetch_arrow."""
    try:
        asyncio.get_running_loop()
    except RuntimeError:
        pass
    else:
        raise RuntimeError("smartwire_arrow.stream_arrow runs its own event loop; inside a"
                           " running loop use stream_arrow_async")
    s = stream_arrow_async(host=host, database=database, user=user, password=password,
                           sql=sql, params=params, port=port, security_level=security_level,
                           char_varchar_encoding=char_varchar_encoding, batch_rows=batch_rows,
                           fetch_size=fetch_size, timeout=timeout, **connect_opts)
    loop = asyncio.new_event_loop()
    try:
        loop.run_until_complete(s.open())
    except BaseException:
        loop.close()
        raise

    def batches():
        try:
            while True:
                try:
                    batch = loop.run_until_complete(s.__anext__())
                except StopAsyncIteration:
                    return
                yield batch
        finally:
            # Runs at the end, on an error, and when the reader is closed or
            # dropped: the stream drains (no cancel), then the connection
            # and the private loop close.
            _finish(loop, s)

    it = batches()
    # Start the generator now, so that its cleanup runs even when the
    # caller closes the reader before the first batch.
    first = next(it, None)
    head = [] if first is None else [first]
    return pa.RecordBatchReader.from_batches(s.schema, itertools.chain(head, it))
