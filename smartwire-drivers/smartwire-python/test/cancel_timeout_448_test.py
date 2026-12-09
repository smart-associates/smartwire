"""Offline: a cancel is an OperationalError; query_timeout is checked (#448).

Before the fix, a statement that cancel() stopped raised
ServerProgrammingError (no error-rules row for "Query was cancelled.").
query_timeout = -1 or nan cancelled every statement at once, and '5' (str)
killed the timer thread with TypeError, so no timeout ran. The
QueryTimeoutError text said "query_timeout from None" when the
application set connection.query_timeout.
Run: python3 test/cancel_timeout_448_test.py
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import nextset_154_test as base  # noqa: E402
from nextset_154_test import core  # noqa: E402


def test_cancel_text_is_operational():
    exc = core._server_error("ERROR:  Query was cancelled.\n\x00")
    assert isinstance(exc, core.OperationalError), type(exc).__mro__
    assert exc.sqlstate == "57014", exc.sqlstate
    print("ok   'Query was cancelled.' is OperationalError, SQLSTATE 57014")


def test_bad_query_timeout_refused_before_send():
    for where in ("connection", "cursor"):
        for bad in (-1, float("nan"), float("inf"), "5", True, 10 ** 12):
            srv = base.FakeNps()
            c = base._connection(srv)
            cur = c.cursor()
            if where == "connection":
                c.query_timeout = bad
            else:
                cur.query_timeout = bad
            try:
                cur.execute("SELECT 1")
            except core.ProgrammingError as exc:
                assert "query_timeout" in str(exc), exc
            else:
                raise AssertionError("%s.query_timeout=%r accepted"
                                     % (where, bad))
            assert srv.sent == [], (where, bad, srv.sent)
    print("ok   a bad query_timeout raises ProgrammingError; nothing is sent")


def test_good_query_timeout_values_pass():
    for good in (0, 5, 2.5, None):
        srv = base.FakeNps()
        c = base._connection(srv)
        c._cancel_lock = None     # no cancel machinery in the fake
        cur = c.cursor()
        cur.query_timeout = good
        cur.execute("SELECT 1")
        assert [list(r) for r in cur.fetchall()] == [[1]]
    print("ok   0, 5, 2.5 and None are accepted")


def test_timeout_source_names_the_attribute():
    c = base._connection(base.FakeNps())
    c._session_query_timeout = 0
    c._query_timeout_source = None
    c.query_timeout = 3
    cur = c.cursor()
    assert c._timeout_source(cur) == "connection.query_timeout"
    cur.query_timeout = 4
    assert c._timeout_source(cur) == "cursor.query_timeout"
    c._session_query_timeout = 3
    c._query_timeout_source = "SMARTWIRE_SESSION (test)"
    cur.query_timeout = None
    assert c._timeout_source(cur) == "SMARTWIRE_SESSION (test)"
    print("ok   the timeout message names its source")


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
    print("all #448 tests passed")
