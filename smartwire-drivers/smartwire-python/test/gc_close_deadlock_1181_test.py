"""Offline: the garbage collector must not deadlock the driver (issue #1181).

_EXEC_LOCK_INIT is one lock for the whole process. Connection._cancel_cv
and Connection._exec_lock hold it while they make a new lock object.
Python can run the garbage collector at any allocation, so also inside
that block. The collector can then call Connection.__del__ of ANOTHER,
abandoned connection on the same thread: __del__ -> close() ->
_wait_for_running_statement() -> _exec_lock() needs _EXEC_LOCK_INIT
again. With a plain threading.Lock the thread waited for itself forever.

These tests replace the lock factory by a function that runs __del__ of
a second connection at exactly that point, on the same thread. Each test
runs in a daemon thread with a time limit, so a deadlock fails the test
and does not stop the test run.

No appliance is necessary.
Run: python3 test/gc_close_deadlock_1181_test.py
"""
import logging
import os
import sys
import threading
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
from smartwire import core  # noqa: E402

LIMIT = 10.0     # seconds; the real work takes milliseconds
_REAL_CONDITION = threading.Condition
_REAL_RLOCK = threading.RLock


def _connection(name):
    """An open connection without a server: close() writes the
    Terminate message to a mock socket."""
    conn = object.__new__(core.Connection)
    conn._usock = mock.MagicMock()
    conn._sock = mock.MagicMock()
    conn._write = mock.MagicMock()
    conn._flush = mock.MagicMock()
    conn._cancel_lock = threading.Lock()
    conn._stream = None
    conn.in_transaction = False
    conn._tx_failed = False
    conn.log = logging.getLogger("gc-close-deadlock-1181-" + name)
    conn.log.setLevel(logging.CRITICAL)
    return conn


def _run_with_limit(func):
    """Run func in a daemon thread. Fail when it does not end in LIMIT s
    (the deadlock of #1181), and re-raise an exception of func."""
    box = {}

    def body():
        try:
            box["result"] = func()
        except BaseException as exc:    # report it on the test thread
            box["error"] = exc

    t = threading.Thread(target=body, daemon=True)
    t.start()
    t.join(LIMIT)
    assert not t.is_alive(), (
        "deadlock: the thread did not end in %s s (the collector closed "
        "another connection while _EXEC_LOCK_INIT was held)" % LIMIT)
    if "error" in box:
        raise box["error"]
    return box.get("result")


def test_collector_closes_other_connection_inside_cancel_cv():
    """The collector runs Connection.__del__ of an abandoned connection
    while _cancel_cv() makes its Condition: __del__ must end."""
    first, abandoned = _connection("first"), _connection("abandoned")
    calls = []

    def condition(lock):
        if not calls:
            calls.append(1)
            abandoned.__del__()     # what the garbage collector does
        return _REAL_CONDITION(lock)

    def body():
        with mock.patch.object(core.threading, "Condition", condition):
            return first._cancel_cv()

    cv = _run_with_limit(body)
    assert calls == [1], "the collector step did not run"
    assert isinstance(cv, type(_REAL_CONDITION())), cv
    assert abandoned._sock is None, "the abandoned connection is not closed"
    abandoned._write.assert_called_once_with(core.TERMINATE_MSG)
    # The first connection still works: the same Condition comes back.
    assert first._cancel_cv() is cv


def test_collector_closes_other_connection_inside_exec_lock():
    """The collector runs Connection.__del__ of an abandoned connection
    while _exec_lock() makes its RLock: __del__ must end."""
    first, abandoned = _connection("first"), _connection("abandoned")
    calls = []

    def rlock(*args, **kw):
        if not calls:
            calls.append(1)
            abandoned.__del__()     # what the garbage collector does
        return _REAL_RLOCK(*args, **kw)

    def body():
        with mock.patch.object(core.threading, "RLock", rlock):
            return first._exec_lock()

    lock = _run_with_limit(body)
    assert calls == [1], "the collector step did not run"
    assert abandoned._sock is None, "the abandoned connection is not closed"
    # The first connection keeps one exec lock, and it is free.
    assert first._exec_lock() is lock
    assert lock.acquire(blocking=False)
    lock.release()


def test_factories_run_outside_the_init_lock():
    """Review N1: _cancel_cv() and _exec_lock() make their Condition and
    RLock BEFORE they take _EXEC_LOCK_INIT. A collection at that
    allocation can drain an abandoned stream for up to drain_timeout; it
    must not hold the lock that every new connection needs."""
    first = _connection("first")
    held = []

    def condition(lock):
        held.append(("Condition", core._EXEC_LOCK_INIT._is_owned()))
        return _REAL_CONDITION(lock)

    def rlock(*args, **kw):
        held.append(("RLock", core._EXEC_LOCK_INIT._is_owned()))
        return _REAL_RLOCK(*args, **kw)

    def body():
        with mock.patch.object(core.threading, "Condition", condition), \
                mock.patch.object(core.threading, "RLock", rlock):
            first._cancel_cv()
            first._exec_lock()

    _run_with_limit(body)
    assert held == [("Condition", False), ("RLock", False)], held


def test_init_lock_is_reentrant():
    """The same thread can take _EXEC_LOCK_INIT twice (an RLock)."""
    def body():
        with core._EXEC_LOCK_INIT:
            with core._EXEC_LOCK_INIT:
                return True
    assert _run_with_limit(body)


if __name__ == "__main__":
    failed = 0
    for name, fn in sorted(globals().items()):
        if name.startswith("test_") and callable(fn):
            try:
                fn()
                print("ok   ", name)
            except Exception as exc:
                failed += 1
                print("FAIL ", name, "-", exc)
    print("%d failed" % failed)
    sys.exit(1 if failed else 0)
