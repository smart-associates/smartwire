"""Offline: streamed results stay in bounded memory (issue #977).

The #977 survey said that fetchone() and fetchmany() read from a fully
loaded row cache. The code says otherwise: since #408, execute() returns
after the first batch of cursor.fetch_size rows, and each fetch reads the
next batch from the socket. This test proves it with memory numbers: it
streams 40 MB of rows, and the peak of the Python heap stays below 16 MB.
With fetch_size = 0 (the whole result in execute()), the same read needs
more than 32 MB: that run shows that the test can fail.

Runs the REAL driver on a real socket pair against the scripted server of
late_cancel_1025_test. Run: python3 test/stream_memory_977_test.py
"""
import os
import sys
import tracemalloc

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from late_cancel_1025_test import Server, _conn  # noqa: E402

ROWS, WIDTH = 10000, 4000          # 40 MB of row data
VALUE = b"v" * WIDTH


class BigServer(Server):
    """SELECT BIG: ROWS rows of WIDTH bytes, sent as the client reads."""

    def _run(self, stmt):
        if stmt.lower() == "select big":
            self.mode = ("big", 0)
            return False
        return Server._run(self, stmt)

    def _run_mode(self):
        if self.mode[0] != "big":
            return Server._run_mode(self)
        self._row_desc(b"t", 25)
        self._flush_out()
        for _ in range(ROWS // 100):
            for _ in range(100):
                self._data_row(VALUE)
            self._flush_out()
        self._tag("SELECT")
        self.mode = None
        self.out += b"Z\x00\x00\x00\x00\x00\x00\x00\x00"
        self._flush_out()


def _peak(fetch_size):
    srv = BigServer()
    c = _conn(srv, autocommit=True)
    cur = c.cursor()
    cur.fetch_size = fetch_size
    tracemalloc.start()
    try:
        cur.execute("SELECT BIG")
        n = 0
        while True:
            rows = cur.fetchmany(500)
            if not rows:
                break
            for r in rows:
                assert len(r[0]) == WIDTH
            n += len(rows)
        _, peak = tracemalloc.get_traced_memory()
    finally:
        tracemalloc.stop()
    assert n == ROWS, n
    srv.close()
    return peak


def test_stream_is_bounded():
    peak = _peak(1000)
    assert peak < 16 << 20, "streamed read peaked at %.1f MB" % (
        peak / 1048576.0)
    print("ok   40 MB streamed with fetch_size 1000: heap peak %.1f MB"
          % (peak / 1048576.0))


def test_unstreamed_read_is_not_bounded():
    peak = _peak(0)
    assert peak > 32 << 20, "the full read peaked at only %.1f MB" % (
        peak / 1048576.0)
    print("ok   the same read with fetch_size 0 peaks at %.1f MB (the test "
          "can fail)" % (peak / 1048576.0))


if __name__ == "__main__":
    test_stream_is_bounded()
    test_unstreamed_read_is_not_bounded()
    print("stream_memory_977_test: all passed")
