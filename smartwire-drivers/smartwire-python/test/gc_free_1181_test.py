"""Offline: the garbage collector frees an abandoned connection (#1181).

The socket file of a connection is an io.BufferedRWPair (#1025). CPython
does not show the reader and the writer of a BufferedRWPair to the
garbage collector. The raw stream under it (_WatchedRaw) pointed back to
the connection (owner). So the collector could never free an abandoned
connection: its session stayed open until the process ended.

The rules that these tests check:
1. An abandoned, idle connection on a real watched socket is freed by
   gc.collect(), and __del__ sends the Terminate message.
2. An abandoned connection with an OPEN streamed result is freed too.
   close() cancels the query and drains the answer to ReadyForQuery
   before the Terminate message: never a close in the middle of the
   answer (NPS 7.2 restarts then). The collection does not hang.
3. close() clears the owner of the socket file.

Runs the REAL driver on a real socket pair against the scripted server
of late_cancel_1025_test. No appliance is necessary.
Run: python3 test/gc_free_1181_test.py
"""
import gc
import os
import sys
import threading
import time
import weakref

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from late_cancel_1025_test import Server, _conn, _rows  # noqa: E402
from smartwire import core  # noqa: E402

LIMIT = 30.0     # seconds; the real work takes well under 1 s


class TerminateServer(Server):
    """Server that records the Terminate message ('X'). The server reads
    the next message only after the end of the running statement, so an
    'X' proves that the client closed after the answer, not in it."""

    def __init__(self):
        self.terminated = threading.Event()
        Server.__init__(self)

    def _recv_exact(self, n):
        data = Server._recv_exact(self, n)
        if n == 1 and data == b"X":
            self.terminated.set()
        return data


def _run_with_limit(func):
    box = {}

    def body():
        try:
            box["result"] = func()
        except BaseException as exc:    # report it on the test thread
            box["error"] = exc

    t = threading.Thread(target=body, daemon=True)
    t.start()
    t.join(LIMIT)
    assert not t.is_alive(), "the collection did not end in %s s" % LIMIT
    if "error" in box:
        raise box["error"]
    return box.get("result")


def _abandon(srv, stream):
    """Open a connection, run one statement and drop every reference.
    Returns a weak reference to the connection."""
    c = _conn(srv, autocommit=True)
    assert c._sock_watched, "the test needs a watched socket file"
    cur = c.cursor()
    if stream:
        cur.fetch_size = 10
        cur.execute("SELECT FLOOD")     # the server sends until a cancel
        assert cur.fetchone() is not None
        assert c._stream is not None, "the result is not open"
    else:
        cur.execute("SELECT ROWS 3")
        assert _rows(cur) == [0, 1, 2]
    ref = weakref.ref(c)
    del c, cur
    return ref


def test_abandoned_idle_connection_is_freed():
    srv = TerminateServer()
    try:
        ref = _abandon(srv, stream=False)
        _run_with_limit(gc.collect)
        assert ref() is None, (
            "the collector did not free the abandoned connection")
        assert srv.terminated.wait(5), "__del__ sent no Terminate message"
    finally:
        srv.close()
    print("ok   the collector frees an abandoned idle connection")


def test_abandoned_open_stream_is_drained_and_freed():
    srv = TerminateServer()
    try:
        ref = _abandon(srv, stream=True)
        start = time.monotonic()
        _run_with_limit(gc.collect)
        took = time.monotonic() - start
        assert ref() is None, (
            "the collector did not free the connection with an open result")
        assert len(srv.cancels) == 1, (
            "close() sent %d cancel requests, want 1" % len(srv.cancels))
        # The 'X' comes only after the server sent 'Z' of the cancelled
        # statement: the client did not close in the middle of the answer.
        assert srv.terminated.wait(5), (
            "no Terminate message after the drain: the socket closed in "
            "the middle of the answer")
    finally:
        srv.close()
    print("ok   the collector drains an open result, then frees the "
          "connection (%.2f s)" % took)


def _abandon_file_first(srv, stream):
    """As _abandon, but the socket file is made first and moved to an
    older collector generation. The collector then finalizes the file
    before the connection, unless _OPEN_SOCKET_FILES keeps the file out of
    the garbage."""
    f = core._socket_file(srv.client)
    gc.collect()
    c = _conn(srv, autocommit=True)
    c._sock = f
    c._read, c._write, c._flush = f.read, f.write, f.flush
    c._watch_socket_file()
    cur = c.cursor()
    if stream:
        cur.fetch_size = 10
        cur.execute("SELECT FLOOD")
        assert cur.fetchone() is not None
    else:
        cur.execute("SELECT ROWS 3")
        assert _rows(cur) == [0, 1, 2]
    ref = weakref.ref(c)
    del c, cur, f
    return ref


def test_file_finalizer_cannot_run_first():
    """The order of the finalizers in one cycle is not fixed. With the
    socket file older than the connection, the file was finalized first:
    no Terminate, and an open result closed in the middle of the answer."""
    for stream in (False, True):
        for _ in range(5):
            srv = TerminateServer()
            try:
                ref = _abandon_file_first(srv, stream)
                _run_with_limit(gc.collect)
                assert ref() is None, "the connection was not freed"
                assert srv.terminated.wait(5), (
                    "the socket file closed before Connection.__del__ "
                    "(stream=%s): no Terminate message" % stream)
                if stream:
                    assert len(srv.cancels) == 1, srv.cancels
            finally:
                srv.close()
    print("ok   the socket file stays open until Connection.__del__ ends")


def test_stream_finalizer_with_dead_owner_sends_the_cancel():
    """The collector clears the weak owner first, and it can finalize the
    open stream (the generator) before Connection.__del__. The recovery
    must set the owner again: else the held cancel never goes out, and
    the drain reads the whole answer of a query that runs on."""
    srv = TerminateServer()
    try:
        c = _conn(srv, autocommit=True)
        cur = c.cursor()
        cur.fetch_size = 10
        cur.execute("SELECT FLOOD")
        assert cur.fetchone() is not None
        c._sock._watch.owner = None     # what the collector does first
        gen = c._stream[0]
        _run_with_limit(gen.close)      # what it does to the stream next
        assert len(srv.cancels) == 1, (
            "the drain sent %d cancel requests, want 1" % len(srv.cancels))
        assert c._at_z and c._sock is not None, "the drain did not end at 'Z'"
        c.close()
        assert srv.terminated.wait(5)
    finally:
        srv.close()
    print("ok   a stream finalized with a dead owner still sends the cancel")


def test_reopen_reader_releases_the_old_file():
    """After a socket timeout at a message boundary, _reopen_reader() puts
    a new socket file on the same socket. The old file must leave
    _OPEN_SOCKET_FILES, else each such timeout keeps one file for ever."""
    srv = TerminateServer()
    try:
        c = _conn(srv, autocommit=True)
        old = c._sock
        assert old in core._OPEN_SOCKET_FILES
        c._reopen_reader()
        new = c._sock
        assert new is not old
        assert old not in core._OPEN_SOCKET_FILES, (
            "the old socket file stayed in _OPEN_SOCKET_FILES")
        assert old._watch.owner is None, "the old file kept its owner"
        assert new in core._OPEN_SOCKET_FILES and new._watch.owner is c
        cur = c.cursor()
        cur.execute("SELECT ROWS 2")      # the new file reads the stream
        assert _rows(cur) == [0, 1]
        c.close()
        assert new not in core._OPEN_SOCKET_FILES
        assert new._watch.owner is None
    finally:
        srv.close()
    print("ok   _reopen_reader() releases the old socket file")


def test_failed_setup_query_closes_the_session():
    """Review N3: an error of a setup query after the login raised from
    Connection.__init__ and left the session open until the garbage
    collector ran. __init__ now closes it: Terminate, socket closed, and
    the socket file leaves _OPEN_SOCKET_FILES. No collection here, so
    only __init__ can do it."""
    import session_settings_102_test as sst
    gc.disable()
    try:
        for key in ("nz_encoding", "DateStyle", "version()"):
            srv = sst.FakeServer(errors={key: "ERROR:  setup failed"})
            files = len(core._OPEN_SOCKET_FILES)
            with sst._env():
                try:
                    sst._connect(srv)
                except core.Error:
                    pass
                else:
                    raise AssertionError("connect() did not fail (%s)" % key)
            assert srv.terminated.wait(5), (
                "no Terminate after the failed setup query %s" % key)
            assert srv.client_closed.wait(5), "the socket stayed open"
            assert len(core._OPEN_SOCKET_FILES) == files, (
                "the socket file stayed in _OPEN_SOCKET_FILES (%s)" % key)
    finally:
        gc.enable()
    print("ok   a failed setup query closes the session in __init__")


def test_close_clears_the_owner():
    srv = TerminateServer()
    try:
        c = _conn(srv, autocommit=True)
        raw = c._sock._watch
        assert raw.owner is c
        c.close()
        assert raw.owner is None, "close() kept the owner of the socket file"
    finally:
        srv.close()
    print("ok   close() clears the owner of the socket file")


def test_dead_owner_reads_as_no_owner():
    """The owner is a weak reference: when the connection is gone, the
    raw stream reads as a stream with no owner."""
    class Owner(object):
        pass

    a, b = __import__("socket").socketpair()
    try:
        raw = core._WatchedRaw(a)
        o = Owner()
        raw.owner = o
        assert raw.owner is o
        del o
        gc.collect()
        assert raw.owner is None
        b.sendall(b"hi")
        buf = bytearray(2)
        assert raw.readinto(buf) == 2 and bytes(buf) == b"hi"
        raw.close()
    finally:
        a.close()
        b.close()
    print("ok   a dead owner reads as no owner")


if __name__ == "__main__":
    failed = 0
    for name, fn in sorted(globals().items()):
        if name.startswith("test_") and callable(fn):
            try:
                fn()
            except Exception as exc:
                failed += 1
                print("FAIL ", name, "-", exc)
    print("%d failed" % failed)
    sys.exit(1 if failed else 0)
