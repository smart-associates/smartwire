"""Offline: executemany() under autocommit runs all parameter sets in ONE
transaction and commits once (#835).

Before, each set ran as its own autocommit statement: NPS committed after
every row (1000 rows: 143 s on NPS 7.2, 42 s on NPS 11.2). Now the driver
sends BEGIN, the sets, and one COMMIT. A failure at set k rolls back all
sets: none is committed, and the error text says so.

Runs the REAL cursor against the scripted server of nextset_154_test.py.
Run: python3 test/executemany_835_test.py
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import nextset_154_test as base  # noqa: E402
from nextset_154_test import core  # noqa: E402
from executemany_671_test import BadValueNps, SQL, _fail  # noqa: E402


def _tx_words(srv):
    return [s.strip().lower() for s in srv.sent
            if s.strip().lower() in ("begin", "commit", "rollback")]


def test_one_commit_for_the_batch():
    srv = BadValueNps()
    c = base._connection(srv)
    cur = c.cursor()
    cur.executemany(SQL, [(1,), (2,), (3,), (4,)])
    assert _tx_words(srv) == ["begin", "commit"], _tx_words(srv)
    assert srv.committed == [1, 2, 3, 4], srv.committed
    assert cur.rowcount == 4
    assert c.autocommit is True and not c.in_transaction
    print("ok   autocommit batch: one BEGIN, one COMMIT")


def test_failure_rolls_back_all_sets():
    srv = BadValueNps()
    c = base._connection(srv)
    cur = c.cursor()
    exc = _fail(cur, [(1,), (2,), (13,), (4,)])
    text = str(exc)
    assert "parameter set 3 failed" in text, text
    assert "rolled back" in text and "none is committed" in text, text
    assert srv.committed == [], srv.committed
    assert _tx_words(srv)[-1] == "rollback", _tx_words(srv)
    assert exc.executemany_failed_set == 3
    assert cur.rowcount == 0 and exc.executemany_rowcount == 0
    assert c.autocommit is True and not c.in_transaction
    assert not getattr(c, "_tx_failed", False)
    # The connection works after the failure.
    cur.execute(SQL, (7,))
    assert srv.committed == [7], srv.committed
    print("ok   failure at set 3: all sets rolled back, text says so")


def test_single_set_unchanged():
    srv = BadValueNps()
    c = base._connection(srv)
    cur = c.cursor()
    cur.executemany(SQL, [(1,)])
    assert _tx_words(srv) == [], _tx_words(srv)
    assert srv.committed == [1]
    print("ok   one set: no extra BEGIN/COMMIT")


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
    print("all #835 tests passed")
