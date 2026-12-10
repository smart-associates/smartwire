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


class BadCommitNps(BadValueNps):
    """COMMIT answers a server error: the server did not commit."""

    def _run(self, s):
        if s.strip().lower() == "commit":
            self._frame(b"E", b"ERROR:  commit refused\n\x00")
            self.pending = []
            self.in_tx = False
            return False
        return super()._run(s)


def test_commit_failure_rowcount_zero():
    srv = BadCommitNps()
    c = base._connection(srv)
    cur = c.cursor()
    try:
        cur.executemany(SQL, [(1,), (2,)])
    except core.Error as exc:
        assert exc.executemany_rowcount == 0, exc.executemany_rowcount
    else:
        raise AssertionError("no error")
    assert cur.rowcount == 0, cur.rowcount
    assert srv.committed == [] and c.autocommit and not c.in_transaction
    print("ok   failed COMMIT: rowcount 0")


def test_commit_outcome_unknown_rowcount_minus_one():
    srv = BadValueNps()
    c = base._connection(srv)
    cur = c.cursor()

    def unknown():
        raise core.CommitOutcomeUnknownError("link lost in COMMIT")
    c.commit = unknown
    try:
        cur.executemany(SQL, [(1,), (2,)])
    except core.CommitOutcomeUnknownError as exc:
        assert exc.executemany_rowcount == -1
    else:
        raise AssertionError("no error")
    assert cur.rowcount == -1, cur.rowcount
    print("ok   COMMIT outcome unknown (08007): rowcount -1")


def test_rollback_not_confirmed_closes_connection():
    srv = BadValueNps()
    c = base._connection(srv)
    cur = c.cursor()

    def broken():
        raise core.OperationalError("ROLLBACK was not confirmed")
    c._send_rollback = broken
    exc = _fail(cur, [(1,), (13,)])
    text = str(exc)
    assert "they are rolled back" not in text, text
    assert "not confirmed" in text and "closed the connection" in text, text
    assert cur.rowcount == 0
    assert c._sock is None, "the connection must be closed"
    sent = len(srv.sent)
    try:
        cur.execute(SQL, (7,))
    except core.Error:
        pass
    else:
        raise AssertionError("execute after the failed ROLLBACK ran")
    assert len(srv.sent) == sent, srv.sent[sent:]
    assert srv.committed == [], srv.committed
    print("ok   unconfirmed ROLLBACK: connection closed, nothing runs")


def test_generator_raises_mid_batch():
    srv = BadValueNps()
    c = base._connection(srv)
    cur = c.cursor()

    def gen():
        yield (1,)
        yield (2,)
        raise ValueError("source broke")
    try:
        cur.executemany(SQL, gen())
    except ValueError:
        pass
    else:
        raise AssertionError("no error")
    assert srv.committed == [], srv.committed
    assert _tx_words(srv)[-1] == "rollback", _tx_words(srv)
    assert cur.rowcount == 0, cur.rowcount
    assert c.autocommit and not c.in_transaction
    print("ok   generator error mid-batch: rolled back, rowcount 0")


def test_open_transaction_keeps_old_path():
    srv = BadValueNps()
    c = base._connection(srv)
    cur = c.cursor()
    cur.execute("begin")
    assert c.in_transaction
    cur.executemany(SQL, [(1,), (2,)])
    assert _tx_words(srv) == ["begin"], _tx_words(srv)
    assert srv.committed == [] and c.in_transaction
    print("ok   SQL-text transaction open: no batch BEGIN/COMMIT")


def test_autocommit_off_keeps_old_path():
    srv = BadValueNps()
    c = base._connection(srv, autocommit=False)
    cur = c.cursor()
    cur.executemany(SQL, [(1,), (2,)])
    assert _tx_words(srv) == ["begin"], _tx_words(srv)
    assert srv.committed == [] and c.in_transaction
    c.commit()
    assert srv.committed == [1, 2]
    print("ok   autocommit off: the caller commits")


def _no_batch_begin(sql):
    srv = BadValueNps()
    c = base._connection(srv)
    cur = c.cursor()
    try:
        cur.executemany(sql, [(1,), (2,)])
    except Exception:
        pass  # the fake server does not run this SQL; only BEGIN counts
    assert srv.sent, "nothing was sent"
    assert srv.sent[0].strip().lower() != "begin", srv.sent[0]


def test_ddl_and_with_keep_old_path():
    _no_batch_begin("CREATE TABLE t2 AS SELECT ? AS a")
    _no_batch_begin("WITH x AS (SELECT ? AS a) INSERT INTO t SELECT a FROM x")
    print("ok   DDL and WITH ... INSERT: no batch transaction")


def test_sql_with_own_commit_keeps_old_path():
    _no_batch_begin("INSERT INTO t VALUES (?); COMMIT")
    print("ok   SQL text with its own COMMIT: no batch transaction")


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
