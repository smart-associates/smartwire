"""Offline: executemany() pipelines the sets of an autocommit DML batch
(#842).

Before, the driver sent one set and waited for its answer before it sent
the next set: 1000 rows took 13.1 s on NPS 11.2 (one round trip per set).
Now the driver sends a window of sets, and then reads the answers in
order. The window is bounded, so memory stays bounded and the server
never blocks on a full socket while the driver still sends.

The failure report stays exact: a failure at set k names k, and all sets
roll back (#835). The stream stays in step after a failure.

Runs the REAL cursor against the scripted server of nextset_154_test.py.
Run: python3 test/executemany_842_test.py
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import nextset_154_test as base  # noqa: E402
from nextset_154_test import core  # noqa: E402
from executemany_671_test import BadValueNps, SQL, _fail  # noqa: E402


class PipeNps(BadValueNps):
    """Counts the statements that are sent, but whose answer the driver
    has not read yet (the statements in flight)."""

    def __init__(self):
        super().__init__()
        self.consumed = 0      # bytes the driver read
        self.produced = 4      # bytes the server wrote (login length word)
        self.ends = []         # stream offset where each answer ends
        self.max_in_flight = 0

    def _write_one(self, buf):
        before = len(self.out)
        super()._write_one(buf)
        self.produced += len(self.out) - before
        # The driver reads the 4-byte length word after 'Z' only before
        # its next send, so an answer counts as read at 'Z' + 4 bytes.
        self.ends.append(self.produced - 4)
        flight = sum(1 for e in self.ends if e > self.consumed)
        self.max_in_flight = max(self.max_in_flight, flight)

    def read(self, n):
        data = super().read(n)
        self.consumed += n
        return data


def _inserts(srv):
    return [s for s in srv.sent if s.lower().startswith("insert")]


def test_batch_is_pipelined():
    srv = PipeNps()
    c = base._connection(srv)
    cur = c.cursor()
    cur.executemany(SQL, [(i,) for i in range(100, 1100)])
    assert srv.max_in_flight > 1, srv.max_in_flight
    assert srv.max_in_flight <= core.EXECUTEMANY_WINDOW, srv.max_in_flight
    assert srv.committed == list(range(100, 1100)), srv.committed[:5]
    assert cur.rowcount == 1000, cur.rowcount
    assert c.autocommit is True and not c.in_transaction
    # The stream is in step: the next statement gets its own answer.
    cur.execute(SQL, (7,))
    assert cur.rowcount == 1 and srv.committed[-1] == 7
    print("ok   1000 sets: pipelined (max %d in flight), one commit"
          % srv.max_in_flight)


def test_window_bounds_a_large_generator():
    srv = PipeNps()
    c = base._connection(srv)
    cur = c.cursor()
    cur.executemany(SQL, ((i,) for i in range(100, 5100)))
    assert srv.max_in_flight <= core.EXECUTEMANY_WINDOW, srv.max_in_flight
    assert len(srv.committed) == 5000
    print("ok   5000 sets from a generator: in flight <= the window")


def test_server_failure_mid_pipeline_names_set_k():
    srv = PipeNps()
    c = base._connection(srv)
    cur = c.cursor()
    sets = [(i,) for i in range(100, 1100)]
    sets[499] = (13,)    # set 500 fails on the server
    exc = _fail(cur, sets)
    text = str(exc)
    assert "too large" in text, text
    assert "parameter set 500 failed" in text, text
    assert "sets 1 to 499 ran" in text and "none is committed" in text
    assert exc.executemany_failed_set == 500
    assert cur.rowcount == 0 and exc.executemany_rowcount == 0
    assert srv.committed == [], srv.committed[:5]
    # Sets after the failure were sent ahead (pipelined), so the server
    # ignored them in the aborted transaction: none ran.
    assert srv.max_in_flight > 1
    assert c.autocommit is True and not c.in_transaction
    assert not c._tx_failed
    # The stream is in step after the drain and the ROLLBACK.
    cur.execute(SQL, (8,))
    assert srv.committed == [8], srv.committed
    print("ok   server error at set 500 mid-pipeline: exact, all rolled "
          "back, stream in step")


def test_client_refusal_mid_pipeline_is_not_sent():
    srv = PipeNps()
    c = base._connection(srv)
    cur = c.cursor()
    sets = [(i,) for i in range(100, 400)]
    sets[149] = ("b\udfff",)   # set 150 cannot be encoded
    exc = _fail(cur, sets)
    assert isinstance(exc, core.InterfaceError), exc
    text = str(exc)
    assert "parameter set 150 failed" in text, text
    assert "sets 1 to 149 ran" in text and "rolled back" in text, text
    # Nothing at or after set 150 went to the server.
    assert len(_inserts(srv)) == 149, len(_inserts(srv))
    assert srv.committed == []
    cur.execute(SQL, (9,))
    assert srv.committed == [9]
    print("ok   client refusal at set 150: not sent, exact, rolled back")


def test_explicit_transaction_not_pipelined():
    srv = PipeNps()
    c = base._connection(srv, autocommit=False)
    cur = c.cursor()
    cur.executemany(SQL, [(i,) for i in range(100, 150)])
    assert srv.max_in_flight == 1, srv.max_in_flight
    c.commit()
    assert len(srv.committed) == 50
    print("ok   explicit transaction: one set at a time, as before")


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
    print("all #842 tests passed")
