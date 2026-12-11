"""Offline: cancel and drain before any close (issue #188, rule F2).

NPS 7.2 aborts the backend and restarts the whole system when a client
closes its socket while a query runs. So on an interrupt or a socket
timeout the driver must (1) send the CancelRequest on a new socket and
wait until the server closes that socket, (2) drain the answer to 'Z',
(3) close only if that fails.

Runs the REAL driver against the scripted NPS of transactions_146_test and
a local TCP listener for the CancelRequest. No appliance is necessary.
Run: python3 test/cancel_188_test.py
"""
import os
import socket
import struct
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from transactions_146_test import FakeNps, _connection, _sql  # noqa: E402
from smartwire import core  # noqa: E402

PID, KEY = 4242, 987654321
CANCELLED = "Query was cancelled."
ABORTED = ("Current transaction block is aborted. Must issue ROLLBACK to "
           "continue.")


class CancelListener:
    """Accepts CancelRequests. Each one is applied after `delay` seconds;
    only then the listener closes the socket (as NPS does)."""

    def __init__(self, delay=0.0):
        self.delay = delay
        self.packets = []
        self.received = threading.Event()
        self.applied = threading.Event()
        self.pending = False
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(4)
        self.port = self.sock.getsockname()[1]
        threading.Thread(target=self._serve, daemon=True).start()

    def _serve(self):
        while True:
            try:
                s, _ = self.sock.accept()
            except OSError:
                return
            data = b""
            while len(data) < 16:
                part = s.recv(16 - len(data))
                if not part:
                    break
                data += part
            self.packets.append(data)
            self.pending = True
            self.received.set()
            time.sleep(self.delay)
            self.pending = False
            self.applied.set()
            s.close()

    def close(self):
        self.sock.close()


class SlowNps(FakeNps):
    """'CALL sw188_loop()' runs until a cancel is applied (or 3 s), then
    answers with `cancel_text`. A statement that arrives while a cancel is
    pending (sent, not applied) is the one that the cancel hits."""

    def __init__(self, listener, cancel_text=CANCELLED):
        FakeNps.__init__(self)
        self.listener = listener
        self.cancel_text = cancel_text
        self.running = False
        self.ran_out = False
        self.on_read = self._wait_for_cancel

    def _run(self, stmt):
        if self.listener.pending:
            # A late cancel hits this statement.
            return self._fail(CANCELLED)
        if stmt.lower().startswith("call sw188_loop"):
            self.running = True
            return False  # no answer yet; _wait_for_cancel writes it
        return FakeNps._run(self, stmt)

    def write(self, buf):
        FakeNps.write(self, buf)
        if self.running:
            # FakeNps.write added the 'Z' at once; the query still runs.
            del self.out[-9:]

    def _wait_for_cancel(self, srv, n):
        if self.running and not self.out:
            if not self.listener.applied.wait(3):
                self.ran_out = True
                self._tag("CALL")
            else:
                self._fail(self.cancel_text)
            self.running = False
            self.out += b"Z\x00\x00\x00\x00\x00\x00\x00\x00"


def _conn(srv, listener, autocommit=True):
    c = _connection(srv, autocommit=autocommit)
    c._backend_key_data = (PID, KEY)
    c._cancel_target = ("127.0.0.1", listener.port)
    c._cancel_lock = threading.Lock()
    c._running = None
    c._running_cursor = None
    c._statement_seq = 0
    c._timed_out = None
    return c


def _interrupt_first_type_read(srv, exc):
    """Raise exc at the first one-byte read after the next send: the
    stream is at a message boundary."""
    inner = srv.on_read
    state = {"armed": True}

    def on_read(s, n):
        if state["armed"] and n == 1:
            state["armed"] = False
            raise exc
        if inner is not None:
            inner(s, n)
    srv.on_read = on_read


def _select(c, n):
    cur = c.cursor()
    cur.execute("SELECT %d" % n)
    return [list(r) for r in cur.fetchall()]


def _packet():
    return struct.pack("!iiii", 16, 80877102, PID, KEY)


def test_interrupt_mid_query_sends_cancel_and_drains():
    lst = CancelListener()
    srv = SlowNps(lst)
    c = _conn(srv, lst)
    _interrupt_first_type_read(srv, KeyboardInterrupt())
    t0 = time.monotonic()
    try:
        c.cursor().execute("CALL sw188_loop()")
    except KeyboardInterrupt:
        pass
    else:
        raise AssertionError("no KeyboardInterrupt")
    took = time.monotonic() - t0
    assert lst.packets == [_packet()], lst.packets
    assert not srv.ran_out, "the query ran to its end: no cancel"
    assert c._sock is not None, "the connection was closed"
    assert took < 2, "%.1f s" % took
    assert _select(c, 42) == [[42]]
    lst.close()
    print("ok   interrupt mid-query: CancelRequest (pid, key) sent, drained, "
          "SELECT 42 returns 42 (%.2f s)" % took)


def test_socket_timeout_mid_query_sends_cancel_and_drains():
    lst = CancelListener()
    srv = SlowNps(lst)
    c = _conn(srv, lst)
    _interrupt_first_type_read(srv, socket.timeout("timed out"))
    try:
        c.cursor().execute("CALL sw188_loop()")
    except core.OperationalError as exc:
        # #446: the timeout reaches the caller as OperationalError.
        assert isinstance(exc.__cause__, socket.timeout), exc.__cause__
    else:
        raise AssertionError("no socket.timeout")
    assert lst.packets == [_packet()], lst.packets
    assert c._sock is not None, "the connection was closed on a timeout"
    assert _select(c, 42) == [[42]]
    lst.close()
    print("ok   socket timeout mid-query: cancel sent, drained, usable")


def test_aborted_block_answer_accepted():
    lst = CancelListener()
    srv = SlowNps(lst, cancel_text=ABORTED)
    c = _conn(srv, lst)
    _interrupt_first_type_read(srv, KeyboardInterrupt())
    try:
        c.cursor().execute("CALL sw188_loop()")
    except KeyboardInterrupt:
        pass
    assert lst.packets == [_packet()], lst.packets
    assert not srv.ran_out, "the query ran to its end: no cancel"
    assert c._sock is not None
    assert _select(c, 42) == [[42]]
    lst.close()
    print("ok   the answer 'Current transaction block is aborted' is "
          "accepted; the connection stays usable")


def test_late_cancel_does_not_hit_next_query():
    """F2 addendum 2: the driver waits until the server closes the cancel
    socket, so a cancel applied late cannot hit the next statement."""
    lst = CancelListener(delay=0.5)
    srv = FakeNps()
    srv.listener = lst
    real_run = srv._run

    def run(stmt):
        if lst.pending:
            return srv._fail(CANCELLED)
        return real_run(stmt)
    srv._run = run
    c = _conn(srv, lst)
    # The query ends on its own; the interrupt comes at its last message.
    _interrupt_first_type_read(srv, KeyboardInterrupt())
    try:
        _select(c, 7)
    except KeyboardInterrupt:
        pass
    assert lst.packets == [_packet()], lst.packets
    assert _select(c, 42) == [[42]], "the late cancel hit the next query"
    lst.close()
    print("ok   a late cancel: the driver waits for the cancel socket to "
          "close; SELECT 42 gets its own answer")


def test_cancel_from_second_thread():
    lst = CancelListener()
    srv = SlowNps(lst)
    c = _conn(srv, lst)
    result = {}

    def run():
        try:
            c.cursor().execute("CALL sw188_loop()")
            result["ok"] = True
        except Exception as exc:
            result["exc"] = exc
    t = threading.Thread(target=run)
    t.start()
    deadline = time.monotonic() + 5
    while c._running is None and time.monotonic() < deadline:
        time.sleep(0.01)
    t0 = time.monotonic()
    assert c.cancel() is True
    assert time.monotonic() - t0 < 2, "cancel() waited for the busy lock"
    t.join(5)
    assert lst.packets == [_packet()], lst.packets
    assert isinstance(result.get("exc"), core.ProgrammingError), result
    assert CANCELLED in str(result["exc"]), result
    assert not srv.ran_out
    assert _select(c, 42) == [[42]]
    assert c.cancel() is False, "nothing runs: no cancel"
    lst.close()
    print("ok   cancel() from a second thread: the query ends with '%s'; "
          "SELECT 42 returns 42" % CANCELLED)


def test_cancel_during_begin_rolls_back():
    """The interrupt hits the driver's BEGIN: after the drain a transaction
    is open, so the driver rolls it back."""
    lst = CancelListener()
    srv = FakeNps()
    c = _conn(srv, lst, autocommit=False)
    _interrupt_first_type_read(srv, KeyboardInterrupt())
    try:
        c.cursor().execute("INSERT INTO t VALUES (1)")
    except KeyboardInterrupt:
        pass
    else:
        raise AssertionError("no KeyboardInterrupt")
    assert lst.packets == [_packet()], lst.packets
    assert _sql(srv) == ["begin", "rollback"], srv.sent
    assert not c.in_transaction and not c._tx_failed
    assert not srv.in_tx
    c.cursor().execute("INSERT INTO t VALUES (2)")
    c.commit()
    assert srv.committed == [2], srv.committed
    lst.close()
    print("ok   a cancel during BEGIN: the open transaction is rolled back")


def test_no_cancel_key_still_drains():
    lst = CancelListener()
    srv = FakeNps()
    c = _conn(srv, lst)
    c._backend_key_data = None
    _interrupt_first_type_read(srv, KeyboardInterrupt())
    try:
        _select(c, 7)
    except KeyboardInterrupt:
        pass
    assert lst.packets == []
    assert _select(c, 42) == [[42]]
    lst.close()
    print("ok   no cancel key: no cancel, the answer is drained")


def _late_cancel_server(lst):
    """A FakeNps whose statement fails with 'Query was cancelled.' when it
    arrives while a cancel is sent but not yet applied."""
    srv = FakeNps()
    real_run = srv._run

    def run(stmt):
        if lst.pending:
            return srv._fail(CANCELLED)
        return real_run(stmt)
    srv._run = run
    return srv


def _fire_at_first_read(srv, lst, fire):
    """At the first one-byte read of the next statement (it runs), start
    fire() in a second thread and wait until the listener has the
    CancelRequest. Then the statement ends by itself."""
    state = {"armed": True}

    def on_read(s, n):
        if state["armed"] and n == 1:
            state["armed"] = False
            threading.Thread(target=fire, daemon=True).start()
            assert lst.received.wait(5), "no CancelRequest"
    srv.on_read = on_read


def test_cancel_thread_late_does_not_hit_next_statement():
    """F2 addendum 3: cancel() from a second thread as the query ends by
    itself. The end of the call waits for the in-flight cancel, so the
    next statement returns its own answer."""
    lst = CancelListener(delay=0.5)
    srv = _late_cancel_server(lst)
    c = _conn(srv, lst)
    _fire_at_first_read(srv, lst, c.cancel)
    assert _select(c, 7) == [[7]]
    assert _select(c, 42) == [[42]], "the late cancel hit the next statement"
    lst.close()
    print("ok   cancel() as the query ends: the next statement gets its "
          "own answer")


def test_timer_late_does_not_hit_next_statement():
    """The query_timeout timer fires as the query ends by itself."""
    lst = CancelListener(delay=0.5)
    srv = _late_cancel_server(lst)
    c = _conn(srv, lst)
    c.query_timeout = 3600
    seq = {}
    real = c._cancel_if_running

    def fire():
        real(c._running)
    _fire_at_first_read(srv, lst, fire)
    assert _select(c, 7) == [[7]]
    seq["done"] = True
    assert _select(c, 42) == [[42]], "the late timer cancel hit the next " \
        "statement"
    lst.close()
    print("ok   the timeout timer as the query ends: the next statement "
          "gets its own answer")


def test_second_interrupt_during_drain_does_not_close():
    """A second Ctrl-C during the drain is noted; the drain finishes and
    the interrupt is raised after it. The connection stays usable."""
    lst = CancelListener()
    srv = SlowNps(lst)
    c = _conn(srv, lst)
    inner = srv.on_read
    state = {"n": 0}

    def on_read(s, n):
        if n == 1 and state["n"] < 2:
            state["n"] += 1
            raise KeyboardInterrupt("interrupt %d" % state["n"])
        inner(s, n)
    srv.on_read = on_read
    try:
        c.cursor().execute("CALL sw188_loop()")
    except KeyboardInterrupt:
        pass
    else:
        raise AssertionError("no KeyboardInterrupt")
    assert state["n"] == 2
    assert lst.packets == [_packet()], lst.packets
    assert c._sock is not None, "a second interrupt closed mid-query"
    assert _select(c, 42) == [[42]]
    lst.close()
    print("ok   a second interrupt during the drain: noted, drained, raised")


def test_second_interrupt_during_cancel_wait_does_not_close():
    lst = CancelListener()
    srv = SlowNps(lst)
    c = _conn(srv, lst)
    real_send = c._send_cancel

    def send_then_interrupt(ticket):
        real_send(ticket)
        raise KeyboardInterrupt("second interrupt in the EOF wait")
    c._send_cancel = send_then_interrupt
    _interrupt_first_type_read(srv, KeyboardInterrupt())
    try:
        c.cursor().execute("CALL sw188_loop()")
    except KeyboardInterrupt:
        pass
    assert c._sock is not None, "a second interrupt closed mid-query"
    assert not srv.ran_out
    c._send_cancel = real_send
    assert _select(c, 42) == [[42]]
    lst.close()
    print("ok   a second interrupt in the cancel wait: the drain still runs")


def test_drain_watchdog_after_z_does_not_break_socket():
    """The watchdog fires just after the 'Z' was read. The drain must not
    report success on a socket that the watchdog shut down."""
    ours, theirs = socket.socketpair()
    c = _connection(FakeNps())
    f = core._ExactFile(ours.makefile(mode="rwb"))
    c._usock, c._sock = ours, f
    c._write, c._flush = f.write, f.flush
    c.status = None
    c._read = f.read
    srv = FakeNps()
    srv.out = bytearray()
    # #972: a decode error no longer drains (the reader reads on to 'Z').
    # An INTEGER text that int() refuses (ValueError) still takes the
    # rule F drain.
    srv._row_desc(b"x", 23)
    srv._data_row(b"zz")
    srv._tag("SELECT 1")
    answer = bytes(srv.out) + b"Z\x00\x00\x00\x00\x00\x00\x00\x00"
    srv.out = bytearray()
    srv._row_desc(b"x", 23)
    srv._data_row(b"42")
    srv._tag("SELECT 1")
    answer42 = bytes(srv.out) + b"Z\x00\x00\x00\x00\x00\x00\x00\x00"

    def serve():
        try:
            theirs.recv(65536)
            theirs.sendall(answer)
            theirs.recv(65536)
            theirs.sendall(answer42)
        except OSError:
            pass
    threading.Thread(target=serve, daemon=True).start()

    class RacingTimer(object):
        """A watchdog that is already running when the drain cancels it:
        Timer.cancel() cannot stop it any more."""
        def __init__(self, interval, function):
            self.function = function
            self.daemon = True

        def start(self):
            pass

        def cancel(self):
            self.function()

        def join(self, timeout=None):
            pass
    saved = core.threading.Timer
    core.threading.Timer = RacingTimer
    try:
        try:
            c.cursor().execute("SELECT bad")
        except ValueError:
            pass
    finally:
        core.threading.Timer = saved
    if c._sock is not None:
        try:
            got = _select(c, 42)
        except Exception as exc:
            raise AssertionError("the drain reported success on a socket "
                                 "that the watchdog shut down: %r" % exc)
        assert got == [[42]], got
    theirs.close()
    print("ok   a watchdog that fires after 'Z': no success on a dead socket")


def test_rollback_after_interrupted_begin_has_one_deadline():
    """The ROLLBACK after an interrupted BEGIN has ONE absolute deadline:
    a server that trickles one byte at a time cannot hold it."""
    ours, theirs = socket.socketpair()
    c = _connection(FakeNps())
    c._usock = ours
    f = core._ExactFile(ours.makefile(mode="rwb"))
    c._sock, c._read = f, f.read
    c._last_tx_tag = b"BEGIN"
    stop = threading.Event()

    def trickle():
        while not stop.is_set():
            try:
                theirs.send(b"N")
            except OSError:
                return
            time.sleep(0.05)
    threading.Thread(target=trickle, daemon=True).start()

    def slow_rollback():
        while True:
            if not c._read(1):
                raise core.ConnectionClosedError()
    c._send_rollback = slow_rollback
    saved = core.DRAIN_SECONDS
    core.DRAIN_SECONDS = 0.4
    t0 = time.monotonic()
    done = threading.Event()

    def run():
        try:
            c._rollback_interrupted_tx_control("BEGIN")
        finally:
            done.set()
    threading.Thread(target=run, daemon=True).start()
    try:
        finished = done.wait(3)
    finally:
        core.DRAIN_SECONDS = saved
        stop.set()
    took = time.monotonic() - t0
    theirs.close()
    assert finished, "the ROLLBACK ran past its deadline (a per-read timeout)"
    assert took < 1.5, took
    assert c._sock is None, "a ROLLBACK past its deadline must close"
    print("ok   the ROLLBACK after an interrupted BEGIN: one deadline")


class LossyListener(CancelListener):
    """Ignores the first CancelRequest (it is lost: for example the
    backend had not started the query yet) and applies the next one."""

    def _serve(self):
        while True:
            try:
                s, _ = self.sock.accept()
            except OSError:
                return
            data = b""
            while len(data) < 16:
                part = s.recv(16 - len(data))
                if not part:
                    break
                data += part
            self.packets.append(data)
            self.received.set()
            if len(self.packets) > 1:
                self.pending = True
                time.sleep(self.delay)
                self.pending = False
                self.applied.set()
            s.close()


def test_lost_cancel_is_sent_again_before_the_deadline():
    """F2 addendum 4: the first cancel is lost. At half the drain deadline
    the driver sends it once more; the query ends with the cancel error,
    and the connection stays open."""
    lst = LossyListener()
    srv = SlowNps(lst)
    c = _conn(srv, lst)
    _interrupt_first_type_read(srv, KeyboardInterrupt())
    saved = core.DRAIN_SECONDS
    core.DRAIN_SECONDS = 2
    try:
        try:
            c.cursor().execute("CALL sw188_loop()")
        except KeyboardInterrupt:
            pass
        else:
            raise AssertionError("no KeyboardInterrupt")
    finally:
        core.DRAIN_SECONDS = saved
    assert lst.packets == [_packet(), _packet()], lst.packets
    assert not srv.ran_out, "the query ran out: the second cancel was " \
        "not sent"
    assert c._sock is not None, "the drain deadline closed mid-query"
    assert _select(c, 42) == [[42]]
    lst.close()
    print("ok   a lost cancel: sent again at half the deadline, no close")


def test_close_from_second_thread_cancels_and_drains():
    """F2 addendum 4: close() while a query runs on another thread must
    cancel and drain first, never close the socket under the query."""
    lst = CancelListener()
    srv = SlowNps(lst)
    c = _conn(srv, lst)
    closed_while_running = []
    c._usock.close.side_effect = \
        lambda: closed_while_running.append(srv.running)
    out = {}

    def run():
        try:
            c.cursor().execute("CALL sw188_loop()")
        except Exception as exc:
            out["exc"] = exc
    t = threading.Thread(target=run, daemon=True)
    t.start()
    for _ in range(100):
        if srv.running:
            break
        time.sleep(0.01)
    assert srv.running, "the query did not start"
    c.close()
    t.join(10)
    assert closed_while_running == [False], \
        "close() closed the socket under a running query: %r" \
        % (closed_while_running,)
    assert lst.packets == [_packet()], lst.packets
    assert not srv.ran_out
    assert "cancelled" in str(out.get("exc")), out
    assert c._sock is None
    lst.close()
    print("ok   close() during a query: cancel, drain, then close")


if __name__ == "__main__":
    tests = [v for k, v in sorted(globals().items())
             if k.startswith("test_") and callable(v)]
    failed = 0
    for t in tests:
        try:
            t()
        except Exception as exc:
            failed += 1
            print("FAIL %s: %s: %s" % (t.__name__, type(exc).__name__, exc))
    if failed:
        print("%d of %d cancel tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d cancel tests passed" % len(tests))
