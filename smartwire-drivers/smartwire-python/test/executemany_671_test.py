"""Offline: executemany() that fails at set k tells the caller what ran
before it (#671).

executemany() runs one statement per parameter set. Before, a failure at
set k left rowcount -1, and the #612 refusal text said "nothing was sent"
although sets 1 to k-1 ran (and were committed under autocommit). A retry
of the whole batch inserted duplicates. Now rowcount is the total of the
sets that ran, the error text says which set failed and how many sets ran
before it, and the error has the attributes executemany_failed_set
(1-based) and executemany_rowcount.

Runs the REAL cursor against the scripted server of nextset_154_test.py.
Run: python3 test/executemany_671_test.py
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import nextset_154_test as base  # noqa: E402
from nextset_154_test import core  # noqa: E402

SQL = "INSERT INTO t VALUES (?)"


class BadValueNps(base.FakeNps):
    """INSERT of the value 13 fails as a server error."""

    def _run(self, s):
        if s.lower().replace(" ", "") == "insertintotvalues(13)":
            self._frame(b"E", b"ERROR:  value 13 too large for column\n\x00")
            if self.in_tx:
                self.aborted = True
            return False
        return super()._run(s)


def _fail(cur, sets):
    try:
        cur.executemany(SQL, sets)
    except core.Error as exc:
        return exc
    raise AssertionError("executemany did not raise")


def test_client_refusal_after_two_sets():
    srv = BadValueNps()
    c = base._connection(srv)
    cur = c.cursor()
    exc = _fail(cur, [(1,), (2,), ("b\udfff",), (4,)])
    assert isinstance(exc, core.InterfaceError), exc
    text = str(exc)
    assert "nothing was sent" not in text, text
    assert "parameter set 3 failed" in text, text
    # #835: under autocommit the batch runs in one transaction, so the
    # failure rolls back sets 1 and 2 and nothing is committed.
    assert "sets 1 to 2 ran" in text and "rolled back" in text, text
    assert exc.executemany_failed_set == 3, exc.executemany_failed_set
    assert exc.executemany_rowcount == 0
    assert cur.rowcount == 0, cur.rowcount
    assert srv.committed == [], srv.committed
    print("ok   client refusal at set 3: rolled back, the text says so")


def test_server_error_after_two_sets():
    srv = BadValueNps()
    c = base._connection(srv)
    cur = c.cursor()
    exc = _fail(cur, iter([(11,), (12,), (13,), (14,)]))
    text = str(exc)
    assert "too large" in text, text
    assert "parameter set 3 failed" in text and "sets 1 to 2 ran" in text
    assert "none is committed" in text, text  # #835: one transaction
    assert cur.rowcount == 0 and exc.executemany_rowcount == 0
    assert srv.committed == [], srv.committed
    print("ok   server error at set 3: rolled back, the text says so")


def test_first_set_fails():
    srv = BadValueNps()
    c = base._connection(srv)
    cur = c.cursor()
    exc = _fail(cur, [(13,), (1,)])
    assert "parameter set 1 failed" in str(exc), str(exc)
    assert "no set ran before it" in str(exc), str(exc)
    assert cur.rowcount == 0 and exc.executemany_rowcount == 0
    print("ok   failure at set 1: rowcount 0, no set ran")


def test_in_transaction_the_text_says_not_committed():
    srv = BadValueNps()
    c = base._connection(srv, autocommit=False)
    cur = c.cursor()
    exc = _fail(cur, [(1,), (13,)])
    text = str(exc)
    assert "not committed" in text and "rollback()" in text, text
    assert cur.rowcount == 1
    assert srv.committed == []
    print("ok   in a transaction: the text says the sets are not committed")


def test_success_unchanged():
    srv = BadValueNps()
    c = base._connection(srv)
    cur = c.cursor()
    cur.executemany(SQL, [(1,), (2,), (3,)])
    assert cur.rowcount == 3
    print("ok   a batch with no error: rowcount is the total")


def test_single_execute_refusal_text():
    srv = BadValueNps()
    c = base._connection(srv)
    cur = c.cursor()
    try:
        cur.execute(SQL, ("b\udfff",))
    except core.InterfaceError as exc:
        assert "this statement was not sent" in str(exc), str(exc)
    else:
        raise AssertionError("no refusal")
    print("ok   execute() refusal: 'this statement was not sent'")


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
    print("all #671 tests passed")
