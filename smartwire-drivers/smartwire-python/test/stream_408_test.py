"""Offline: a result streams from the socket (#408).

Before the fix, execute() read the WHOLE answer to ReadyForQuery into
cursor._cached_rows before it returned. A 5.1 M row result took 1.25 GB and
290 s before the first row.

Runs the REAL Cursor.execute, Connection.execute and the result reader
against the scripted NPS server of nextset_154_test.py, extended with a
statement "SELECT GEN n [FAIL]" that sends n rows (and then an error).
The test measures how much of the answer the driver read. No appliance is
necessary. Run: python3 test/stream_408_test.py
"""
import os
import struct
import sys
import threading

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import nextset_154_test as base  # noqa: E402
from nextset_154_test import core  # noqa: E402

INT4 = base.INT4


class StreamNps(base.FakeNps):
    """FakeNps plus 'select gen N' (N rows 1..N) and 'select gen N fail'
    (N rows, then an error, as NPS sends a runtime error mid-result)."""

    def __init__(self):
        super().__init__()
        self.terminated_with_unread = None

    def write(self, buf):
        if bytes(buf) == core.TERMINATE_MSG:
            self.terminated_with_unread = len(self.out)
            return
        super().write(buf)

    def _run(self, s):
        parts = s.lower().split()
        if parts[:2] != ["select", "gen"]:
            return super()._run(s)
        n = int(parts[2])
        self._frame(b"P", b"\x00")
        self._frame(b"T", struct.pack("!h", 1) + b"N\x00"
                    + struct.pack("!ihic", INT4, 4, -1, b"\x00"))
        for i in range(1, n + 1):
            v = str(i).encode()
            self._frame(b"D", b"\x80" + struct.pack("!i", len(v) + 4) + v)
        if parts[3:] == ["fail"]:
            self._frame(b"E", b"ERROR:  Divide by 0\n\x00")
            if self.in_tx:
                self.aborted = True
            return False
        self._tag("SELECT")
        return True


def _ints(rows):
    return [r[0] for r in rows]


def test_execute_returns_before_the_last_row():
    srv = StreamNps()
    c = base._connection(srv)
    cur = c.cursor()
    cur.fetch_size = 100
    cur.execute("SELECT GEN 5000")
    assert len(srv.out) > 4, "execute() read the whole answer"
    assert len(cur._cached_rows) <= 100, len(cur._cached_rows)
    assert [d[0] for d in cur.description] == ["N"], cur.description
    assert cur.rowcount == -1
    first = cur.fetchone()
    assert first == [1], first
    assert len(srv.out) > 4, "fetchone() read the whole answer"
    rest = _ints(cur.fetchall())
    assert rest == list(range(2, 5001)), (rest[:3], rest[-3:], len(rest))
    assert len(srv.out) <= 4 and c._stream is None
    print("ok   execute() returns after one batch; fetchall reads the rest")


def test_fetchmany_and_iteration_read_in_batches():
    srv = StreamNps()
    c = base._connection(srv)
    cur = c.cursor()
    cur.fetch_size = 10
    cur.execute("SELECT GEN 35")
    got = _ints(cur.fetchmany(25))
    assert got == list(range(1, 26)), got
    assert len(srv.out) > 4
    got += [r[0] for r in cur]
    assert got == list(range(1, 36)), got
    assert cur.fetchone() is None
    print("ok   fetchmany() and iteration read batch by batch, in order")


def test_fetch_size_zero_buffers_everything():
    srv = StreamNps()
    c = base._connection(srv)
    cur = c.cursor()
    cur.fetch_size = 0
    cur.execute("SELECT GEN 500")
    assert len(srv.out) <= 4 and len(cur._cached_rows) == 500
    print("ok   fetch_size 0 reads the whole result in execute()")


def test_error_mid_stream_raises_at_the_fetch():
    srv = StreamNps()
    c = base._connection(srv)
    cur = c.cursor()
    cur.fetch_size = 10
    cur.execute("SELECT GEN 50 FAIL")
    assert _ints(cur.fetchmany(10)) == list(range(1, 11))
    try:
        cur.fetchall()
    except core.ProgrammingError as exc:
        assert "Divide by 0" in str(exc), exc
    else:
        raise AssertionError("the error after the rows was not raised")
    assert len(srv.out) <= 4 and c._stream is None
    cur.execute("SELECT 7")
    assert _ints(cur.fetchall()) == [7]
    print("ok   an error after rows raises at the fetch that meets it")


def test_other_cursor_execute_keeps_the_open_result():
    """The nested pattern 'for row in a: b.execute(...)' must not lose the
    rows of a: the driver reads the rest of a into memory first."""
    srv = StreamNps()
    c = base._connection(srv)
    a, b = c.cursor(), c.cursor()
    a.fetch_size = 10
    a.execute("SELECT GEN 100")
    assert a.fetchone() == [1]
    b.execute("SELECT 42")
    assert _ints(b.fetchall()) == [42]
    rest = _ints(a.fetchall())
    assert rest == list(range(2, 101)), (len(rest), rest[:3])
    print("ok   execute on another cursor keeps every row of the open result")


def test_same_cursor_execute_drains_the_open_result():
    srv = StreamNps()
    c = base._connection(srv)
    cur = c.cursor()
    cur.fetch_size = 10
    cur.execute("SELECT GEN 100")
    cur.fetchone()
    cur.execute("SELECT 8")
    assert _ints(cur.fetchall()) == [8]
    assert srv.sent[-1] == "SELECT 8"
    print("ok   a new execute on the same cursor drains the open result")


def test_commit_drains_and_keeps_rows():
    srv = StreamNps()
    c = base._connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    cur.fetch_size = 10
    cur.execute("SELECT GEN 30")
    assert cur.fetchone() == [1]
    c.commit()
    assert srv.committed == [1], srv.committed
    assert not c.in_transaction
    assert _ints(cur.fetchall()) == list(range(2, 31))
    print("ok   commit() drains the open result first; its rows stay")


def test_failed_stream_in_tx_fails_commit():
    srv = StreamNps()
    c = base._connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    cur.fetch_size = 10
    cur.execute("SELECT GEN 30 FAIL")
    cur.fetchone()
    try:
        c.commit()
    except core.TransactionRolledBackError:
        pass
    else:
        raise AssertionError("commit() after a failed stream did not raise")
    assert srv.committed == [], srv.committed
    try:
        cur.fetchall()
    except core.ProgrammingError as exc:
        assert "Divide by 0" in str(exc), exc
    else:
        raise AssertionError("the stream error was lost")
    print("ok   an error in the drained rest fails commit() and the fetch")


def test_nextset_after_streamed_set():
    srv = StreamNps()
    c = base._connection(srv)
    cur = c.cursor()
    cur.fetch_size = 10
    cur.execute("SELECT GEN 100; SELECT 5")
    assert cur.fetchone() == [1]
    assert cur.nextset() is True
    assert _ints(cur.fetchall()) == [5]
    assert cur.nextset() is None
    print("ok   nextset() skips the rest of a streamed set")


def test_other_thread_is_refused():
    srv = StreamNps()
    c = base._connection(srv)
    cur = c.cursor()
    cur.fetch_size = 10
    cur.execute("SELECT GEN 100")
    errors = []

    def other():
        try:
            c.cursor().execute("SELECT 1")
        except core.InterfaceError as exc:
            errors.append(exc)
    t = threading.Thread(target=other)
    t.start()
    t.join()
    assert errors and "busy" in str(errors[0]), errors
    assert srv.sent == ["SELECT GEN 100"], srv.sent
    assert _ints(cur.fetchall()) == list(range(1, 101))
    print("ok   another thread cannot run a statement over an open result")


def test_close_drains_before_the_socket_closes():
    """#188: NPS 7.2 restarts when a socket closes under a running query.
    close() with an open result must read to ReadyForQuery first."""
    srv = StreamNps()
    c = base._connection(srv)
    c._backend_key_data = None   # no cancel key: drain only
    cur = c.cursor()
    cur.fetch_size = 10
    cur.execute("SELECT GEN 100")
    cur.fetchone()
    cancels = []
    real_cancel = c._cancel_for_drain
    c._cancel_for_drain = lambda exc: (cancels.append(exc), real_cancel(exc))
    c.close()
    assert srv.terminated_with_unread <= 4, srv.terminated_with_unread
    assert len(cancels) == 1, cancels   # cancel, then drain
    print("ok   close() drains the open result before the socket closes")


def test_cursor_close_drains():
    srv = StreamNps()
    c = base._connection(srv)
    cur = c.cursor()
    cur.fetch_size = 10
    cur.execute("SELECT GEN 100")
    cur.close()
    assert c._stream is None and len(srv.out) <= 4
    c.cursor().execute("SELECT 1")
    print("ok   cursor.close() drains its open result")


def test_rowcount_of_select_and_dml():
    """NPS sends no row count for a SELECT: rowcount is -1 in every mode,
    as before #408. DML counts are unchanged."""
    for fs in (0, 10):
        srv = StreamNps()
        c = base._connection(srv)
        cur = c.cursor()
        cur.fetch_size = fs
        cur.execute("SELECT GEN 50")
        assert cur.rowcount == -1, (fs, cur.rowcount)
        cur.fetchall()
        assert cur.rowcount == -1, (fs, cur.rowcount)
        cur.execute("INSERT INTO t VALUES (1)")
        assert cur.rowcount == 1, (fs, cur.rowcount)
    print("ok   rowcount: -1 for SELECT (fetch_size 0 and 10), 1 for INSERT")


def test_rollback_from_another_thread():
    """A pool returns a connection on another thread and calls rollback().
    The owner does not read: the other thread drains the result."""
    srv = StreamNps()
    c = base._connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    cur.fetch_size = 10
    cur.execute("SELECT GEN 100")
    cur.fetchone()
    errors = []

    def other():
        try:
            c.rollback()
        except Exception as exc:
            errors.append(exc)
    t = threading.Thread(target=other)
    t.start()
    t.join()
    assert not errors, errors
    assert c._stream is None and not c.in_transaction
    assert srv.sent[-1].lower() == "rollback", srv.sent
    print("ok   rollback() on another thread drains the open result")


def test_sqlalchemy_pool_return_on_another_thread():
    try:
        from sqlalchemy.pool import QueuePool
    except ImportError:
        print("skip sqlalchemy is not installed (the thread case above "
              "covers the driver)")
        return
    srv = StreamNps()
    c = base._connection(srv, autocommit=False)
    pool = QueuePool(lambda: c, pool_size=1, max_overflow=0)
    conn = pool.connect()
    cur = conn.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    cur.fetch_size = 10
    cur.execute("SELECT GEN 100")
    cur.fetchone()
    errors = []

    def give_back():
        try:
            conn.close()        # the pool resets with rollback()
        except Exception as exc:
            errors.append(exc)
    t = threading.Thread(target=give_back)
    t.start()
    t.join()
    assert not errors, errors
    assert c._stream is None and srv.sent[-1].lower() == "rollback", srv.sent
    print("ok   a SQLAlchemy pool return on another thread drains and "
          "rolls back")


def test_decode_error_mid_stream_is_itself():
    srv = StreamNps()
    c = base._connection(srv)
    cur = c.cursor()
    cur.fetch_size = 10
    cur.execute("SELECT GEN 30")

    def bad(data, offset, length):
        raise TypeError("decode failed (test)")
    cur.ps["input_funcs"] = (bad,)
    cur.fetchmany(10)
    for fetch in (cur.fetchone, cur.fetchall, lambda: cur.fetchmany(5)):
        try:
            fetch()
        except TypeError as exc:
            assert "decode failed" in str(exc), exc
            break
        except core.ProgrammingError as exc:
            raise AssertionError("decode error hidden as %r" % exc)
    else:
        raise AssertionError("no decode error")
    print("ok   a decode error mid-stream raises as itself")


if __name__ == "__main__":
    failed = 0
    for name, fn in sorted(globals().items()):
        if name.startswith("test_") and callable(fn):
            try:
                fn()
            except Exception as exc:
                failed += 1
                print("FAIL %s: %r" % (name, exc))
    if failed:
        sys.exit(1)
    print("all #408 stream tests passed")
