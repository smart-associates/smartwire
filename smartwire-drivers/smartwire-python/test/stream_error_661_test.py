"""Offline: with streaming (#408), the error of a LATER statement of a
multi-statement text must not take the rows of an earlier set (#661).

Contract of #154: after an error in statement k, the sets of statements 1
to k-1 stay readable. With fetch_size = 0 the error raises at execute() and
the sets stay. With streaming, the error arrives while the caller reads
set 1. The rule: the rows of set 1 are delivered completely. The error of
statement k raises at nextset() after the last complete set, or at the next
fetch after the last complete set has ended.

Runs the REAL cursor and result reader against the scripted server of
stream_408_test.py. Run: python3 test/stream_error_661_test.py
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import nextset_154_test as base  # noqa: E402
from stream_408_test import StreamNps, core  # noqa: E402

N = 2500


def _cursor(fetch_size=1000):
    srv = StreamNps()
    c = base._connection(srv)
    cur = c.cursor()
    cur.fetch_size = fetch_size
    cur.execute("SELECT GEN %d; SELECT 1/0" % N)
    return c, cur


def _ints(rows):
    return [r[0] for r in rows]


def _raises_divide(fn):
    try:
        fn()
    except core.ProgrammingError as exc:
        assert "Divide by 0" in str(exc), exc
        return
    raise AssertionError("the error of statement 2 was not raised")


def test_fetchall_gets_every_row_then_the_error():
    for size in (1000, 10):
        c, cur = _cursor(size)
        rows = _ints(cur.fetchall())
        assert rows == list(range(1, N + 1)), (size, len(rows))
        _raises_divide(cur.fetchall)
        # Raised once: the connection is usable and in step.
        assert c._stream is None
        cur.execute("SELECT 7")
        assert _ints(cur.fetchall()) == [7]
    print("ok   fetchall() returns all rows of set 1; the next fetch raises")


def test_fetchmany_loop_gets_every_row():
    c, cur = _cursor()
    got = []
    while True:
        part = cur.fetchmany(100)
        if not part:
            break
        got.extend(_ints(part))
    assert got == list(range(1, N + 1)), len(got)
    _raises_divide(cur.fetchone)
    print("ok   a fetchmany(100) loop reads all rows; then the error")


def test_fetchone_returns_none_then_raises():
    c, cur = _cursor(10)
    got = []
    while True:
        r = cur.fetchone()
        if r is None:
            break
        got.append(r[0])
    assert len(got) == N, len(got)
    _raises_divide(cur.fetchone)
    print("ok   fetchone() gives None at the end of set 1, then raises")


def test_nextset_raises_the_error():
    c, cur = _cursor()
    assert cur.fetchone() == [1]
    _raises_divide(cur.nextset)
    assert c._stream is None
    print("ok   nextset() after set 1 raises the error of statement 2")


def test_fetch_size_zero_unchanged():
    srv = StreamNps()
    c = base._connection(srv)
    cur = c.cursor()
    cur.fetch_size = 0
    _raises_divide(lambda: cur.execute("SELECT GEN %d; SELECT 1/0" % N))
    assert len(cur.fetchall()) == N
    print("ok   fetch_size 0: the error at execute(), set 1 readable")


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
    print("all #661 tests passed")
