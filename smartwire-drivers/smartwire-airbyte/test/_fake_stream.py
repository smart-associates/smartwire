"""A fake smartwire_async RowStream for the offline tests (#991, #992).

FakeRowStream gives the rows of a result one by one, as conn.stream()
does: `columns` and `column_info` are set when the first row (or the end)
arrives. `pulled` counts the rows that the caller read; `closed` is set by
aclose(). fail_at raises SmartWireError before that row.
"""
import smartwire_async


class FakeRowStream:
    def __init__(self, columns, rows, column_info=None, fail_at=None, log=None):
        self._columns, self._rows = list(columns), [list(r) for r in rows]
        self._info = column_info
        self.columns, self.column_info = [], []
        self.fail_at, self.log = fail_at, log
        self.pulled = 0
        self.closed = False

    def _arrive(self):
        self.columns = self._columns
        self.column_info = (self._info if self._info is not None else
                            [smartwire_async.Column(n, o) for n, o in self._columns])

    async def __aenter__(self):
        return self

    async def __aexit__(self, *exc):
        await self.aclose()

    def __aiter__(self):
        return self

    async def __anext__(self):
        if self.fail_at is not None and self.pulled == self.fail_at:
            raise smartwire_async.SmartWireError("ERROR:  fake failure")
        self._arrive()
        if self.pulled >= len(self._rows):
            raise StopAsyncIteration
        self.pulled += 1
        if self.log is not None:
            self.log.append(("row", self.pulled))
        return self._rows[self.pulled - 1]

    async def aclose(self):
        self.closed = True
        if self.log is not None:
            self.log.append(("aclose", self.pulled))
