"""Offline: NPS 11.2 cancel text "Transaction rolled back by client" (#572).

NPS 7.2 answers a cancel with "Query was cancelled."; NPS 11.2 answers
with "Transaction rolled back by client". The driver matched only the 7.2
text, so on 11.2 a query_timeout raised ServerProgrammingError instead of
QueryTimeoutError, and cancel() gave the same opaque error. The 11.2 text
also ends a failed external-table load, so the driver must map it only
when it sent a cancel for this run. Uses the fake server of test 188.
Run: python3 test/cancel_text_572_test.py
"""
import os
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from cancel_188_test import (CancelListener, SlowNps, _conn,  # noqa: E402
                             _select)
from transactions_146_test import FakeNps  # noqa: E402
from smartwire import core  # noqa: E402

ROLLED = "Transaction rolled back by client"


def _run_in_thread(c, cur=None):
    result = {}

    def run():
        try:
            (cur or c.cursor()).execute("CALL sw188_loop()")
            result["ok"] = True
        except Exception as exc:  # noqa: BLE001
            result["exc"] = exc
    t = threading.Thread(target=run)
    t.start()
    return t, result


def test_timeout_with_112_text():
    lst = CancelListener()
    srv = SlowNps(lst, cancel_text=ROLLED)
    c = _conn(srv, lst)
    cur = c.cursor()
    cur.query_timeout = 0.3
    t, result = _run_in_thread(c, cur)
    t.join(10)
    exc = result.get("exc")
    assert isinstance(exc, core.QueryTimeoutError), repr(exc)
    assert ROLLED in str(exc), str(exc)
    assert _select(c, 42) == [[42]]
    lst.close()
    print("ok   query_timeout with the 11.2 text: QueryTimeoutError")


def test_cancel_with_112_text():
    lst = CancelListener()
    srv = SlowNps(lst, cancel_text=ROLLED)
    c = _conn(srv, lst)
    t, result = _run_in_thread(c)
    deadline = time.monotonic() + 5
    while c._running is None and time.monotonic() < deadline:
        time.sleep(0.01)
    assert c.cancel() is True
    t.join(10)
    exc = result.get("exc")
    assert isinstance(exc, core.OperationalError), repr(exc)
    assert not isinstance(exc, core.QueryTimeoutError), repr(exc)
    assert getattr(exc, "sqlstate", None) == "57014", \
        getattr(exc, "sqlstate", None)
    assert "cancel" in str(exc).lower() and ROLLED in str(exc), str(exc)
    assert _select(c, 42) == [[42]]
    lst.close()
    print("ok   cancel() with the 11.2 text: OperationalError 57014")


def test_112_text_without_cancel_is_unchanged():
    """The guard: with no cancel sent, the text is not called a cancel."""
    lst = CancelListener()
    srv = FakeNps()
    real_run = srv._run

    def run(stmt):
        if stmt.startswith("SELECT 7"):
            return srv._fail(ROLLED)
        return real_run(stmt)
    srv._run = run
    c = _conn(srv, lst)
    try:
        _select(c, 7)
        raise AssertionError("no error")
    except core.Error as exc:
        assert not isinstance(exc, core.QueryTimeoutError), repr(exc)
        assert getattr(exc, "sqlstate", None) != "57014", repr(exc)
        assert "cancel" not in str(exc).lower(), str(exc)
    assert lst.packets == []
    assert _select(c, 42) == [[42]]
    lst.close()
    print("ok   the 11.2 text with no cancel: not a cancel error")


def test_72_text_still_works():
    lst = CancelListener()
    srv = SlowNps(lst)
    c = _conn(srv, lst)
    cur = c.cursor()
    cur.query_timeout = 0.3
    t, result = _run_in_thread(c, cur)
    t.join(10)
    assert isinstance(result.get("exc"), core.QueryTimeoutError), result
    lst.close()
    print("ok   query_timeout with the 7.2 text: QueryTimeoutError")


if __name__ == "__main__":
    tests = [v for k, v in sorted(globals().items())
             if k.startswith("test_") and callable(v)]
    failed = 0
    for t in tests:
        try:
            t()
        except Exception as exc:  # noqa: BLE001
            failed += 1
            print("FAIL %s: %s: %s" % (t.__name__, type(exc).__name__, exc))
    if failed:
        print("%d of %d tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d tests passed" % len(tests))
