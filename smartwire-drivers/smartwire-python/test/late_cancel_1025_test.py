"""Offline: no cancel request after the complete answer (issue #1025).

On NPS a CancelRequest that reaches a session that is idle in a
transaction aborts the transaction. The server then sends 'E' ("Query was
cancelled.") and 'Z' after the 'Z' of the answer (measured on NPS 11.2).
Before the fix, a query_timeout, cancel() or Ctrl-C that came while the
complete answer was already on the socket sent such a cancel: the caller
saw success, and the next statement or rollback() closed the connection.

The rules that these tests check:
1. No cancel when the complete answer ('Z' included) is already here.
2. A cancel at once when the reader must wait for the server.
3. A bounded wait: a server that keeps sending gets the cancel after
   LATE_CANCEL_MAX_BYTES or LATE_CANCEL_MAX_READ.
4. A cancel that still came too late: the driver reads the late 'E',
   marks the transaction failed, and the connection stays usable.

Runs the REAL driver on a real socket pair against a scripted server and a
local TCP listener for the CancelRequest. No appliance is necessary.
Run: python3 test/late_cancel_1025_test.py
"""
import os
import socket
import struct
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from transactions_146_test import FakeNps, _connection  # noqa: E402
from smartwire import core  # noqa: E402

PID, KEY = 4242, 987654321
CANCELLED = "Query was cancelled."
Z = b"Z\x00\x00\x00\x00\x00\x00\x00\x00"


class Server(FakeNps):
    """FakeNps on a real socket. Extra statements:

    - SELECT ROWS n: n rows, the whole answer at once.
    - SELECT SLOW: the answer comes only after a cancel (cancel error).
    - SELECT HOLD n: n rows at once, then the rest waits for a cancel.
    - SELECT FLOOD: rows without a pause until a cancel (16 MiB at most,
      then a normal end).
    - SELECT TRICKLE: a notice every 2 ms until a cancel (10 s at most).
    - SELECT RACE: one row; at the cancel the server ends the statement
      normally, and then answers the cancel as an idle session (the race
      between the 'Z' and the cancel). late_delay delays that answer.
    A cancel that reaches an idle session in a transaction sends the late
    'E' and 'Z', and aborts the transaction (as NPS 11.2)."""

    def __init__(self):
        FakeNps.__init__(self)
        self.sock, self.client = socket.socketpair()
        self.wlock = threading.Lock()
        self.cancels = []
        self.cancel_event = threading.Event()
        self.mode = None
        self.late_delay = 0.0
        self.listener = socket.socket()
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(4)
        self.port = self.listener.getsockname()[1]
        self.stop = False
        threading.Thread(target=self._serve_cancels, daemon=True).start()
        threading.Thread(target=self._serve, daemon=True).start()
        self._send(bytes(self.out))      # the login length word
        del self.out[:]

    # -- socket side ---------------------------------------------------
    def _send(self, data):
        with self.wlock:
            self.sock.sendall(data)

    def _flush_out(self):
        data = bytes(self.out)
        del self.out[:]
        if data:
            self._send(data)

    def _recv_exact(self, n):
        buf = b""
        while len(buf) < n:
            part = self.sock.recv(n - len(buf))
            if not part:
                raise EOFError
            buf += part
        return buf

    def _serve(self):
        try:
            while True:
                code = self._recv_exact(1)
                if code == b"X":
                    return
                head = self._recv_exact(4)
                sql = b""
                while not sql.endswith(b"\x00"):
                    sql += self._recv_exact(1)
                self.mode = None
                self.write(code + head + sql)
                if self.mode is None:
                    self._flush_out()
                else:
                    self._run_mode()
        except (EOFError, OSError):
            return

    def _serve_cancels(self):
        while True:
            try:
                s, _ = self.listener.accept()
            except OSError:
                return
            data = b""
            while len(data) < 16:
                part = s.recv(16 - len(data))
                if not part:
                    break
                data += part
            self.cancels.append((time.monotonic(), data))
            if self.mode is not None:
                self.cancel_event.set()     # the running statement
            elif self.in_tx:
                self._late_answer()         # an idle session
            s.close()

    def _late_answer(self):
        if self.late_delay:
            time.sleep(self.late_delay)
        self.aborted = True
        self._error(CANCELLED)
        self.out += Z
        self._flush_out()

    # -- statements ----------------------------------------------------
    def write(self, buf):
        FakeNps.write(self, buf)
        if self.mode is not None:
            del self.out[-len(Z):]      # the statement still runs

    def _run(self, stmt):
        s = stmt.lower()
        if self.in_tx and self.aborted:
            return FakeNps._run(self, stmt)
        if s.startswith("select rows "):
            self._rows(int(s.split()[2]))
            self._tag("SELECT")
            return True
        for name in ("slow", "hold", "flood", "trickle", "race"):
            if s.startswith("select " + name):
                self.mode = (name, s.split()[2:] and int(s.split()[2]) or 0)
                return False
        return FakeNps._run(self, stmt)

    def _rows(self, n):
        self._row_desc(b"n", 23)
        for i in range(n):
            self._data_row(str(i).encode())

    def _run_mode(self):
        name, n = self.mode
        self.cancel_event.clear()
        if name in ("hold", "race", "slow"):
            if name != "slow":
                self._rows(n or 1)
                self._flush_out()
            if not self.cancel_event.wait(5):
                self._tag("SELECT")
            elif name == "race":
                # The statement ends; the cancel then reaches an idle
                # session.
                self._tag("SELECT")
                self.out += Z
                self.mode = None
                self._flush_out()
                if self.in_tx:
                    threading.Thread(target=self._late_answer,
                                     daemon=True).start()
                return
            else:
                self._error(CANCELLED)
                if self.in_tx:
                    self.aborted = True
        elif name == "flood":
            self._row_desc(b"t", 25)
            self._flush_out()
            value = b"x" * 4000
            row = (b"D\x00\x00\x00\x00" + struct.pack(
                "!i", len(value) + 5) + b"\x80" + struct.pack(
                "!i", len(value) + 4) + value)
            sent = 0
            while not self.cancel_event.is_set() and sent < (16 << 20):
                self._send(row * 16)
                sent += len(row) * 16
            if self.cancel_event.is_set():
                self._error(CANCELLED)
            else:
                self._tag("SELECT")
        elif name == "trickle":
            self._row_desc(b"n", 23)
            end = time.monotonic() + 10
            while not self.cancel_event.is_set() and time.monotonic() < end:
                self._data_row(b"7")
                self._flush_out()
                time.sleep(0.002)
            if self.cancel_event.is_set():
                self._error(CANCELLED)
            else:
                self._tag("SELECT")
        self.mode = None
        self.out += Z
        self._flush_out()

    def close(self):
        for s in (self.sock, self.listener):
            try:
                s.close()
            except OSError:
                pass


def _conn(srv, autocommit=False):
    c = _connection(srv, autocommit=autocommit)
    c._usock = srv.client
    c._sock = core._socket_file(srv.client)
    c._read, c._write, c._flush = c._sock.read, c._sock.write, c._sock.flush
    c._watch_socket_file()
    c._backend_key_data = (PID, KEY)
    c._cancel_target = ("127.0.0.1", srv.port)
    c._cancel_lock = threading.Lock()
    c._running = None
    c._running_cursor = None
    c._statement_seq = 0
    c._timed_out = None
    c.query_timeout = 0
    return c


def _rows(cur):
    return [r[0] for r in cur.fetchall()]


def test_socket_reads_are_watched():
    srv = Server()
    c = _conn(srv)
    assert c._sock_watched
    cur = c.cursor()
    cur.execute("SELECT ROWS 3")
    assert _rows(cur) == [0, 1, 2]
    srv.close()
    print("ok   the socket reads of a connection go through _watched_recv")


def test_no_timeout_cancel_on_buffered_answer():
    """Rule 1: the timer fires while the caller holds a stream whose whole
    answer is already here. No cancel; commit() works."""
    srv = Server()
    c = _conn(srv)
    cur = c.cursor()
    cur.fetch_size = 5
    cur.query_timeout = 0.2
    cur.execute("SELECT ROWS 40")
    first = cur.fetchone()
    time.sleep(0.6)                 # the timer fires here
    rest = _rows(cur)
    assert [first[0]] + rest == list(range(40))
    time.sleep(0.2)
    assert srv.cancels == [], "a cancel went out after the complete answer"
    assert not c._tx_failed
    c.commit()
    assert not c.in_transaction
    srv.close()
    print("ok   query_timeout on a complete buffered answer sends no cancel")


def test_no_user_cancel_on_buffered_answer():
    """Rule 1 for cancel() from another thread: the answer is here, so the
    cancel never goes out, and the stream reads to its end."""
    srv = Server()
    c = _conn(srv)
    cur = c.cursor()
    cur.fetch_size = 5
    cur.execute("SELECT ROWS 40")
    cur.fetchone()
    assert c.cancel() is True       # queued: the statement still counts
    rest = _rows(cur)
    assert len(rest) == 39
    time.sleep(0.2)
    assert srv.cancels == [], "cancel() went out after the complete answer"
    c.commit()
    srv.close()
    print("ok   cancel() on a complete buffered answer sends no cancel")


def test_no_cancel_on_interrupt_with_buffered_answer():
    """Rule 1 for Ctrl-C: the interrupt comes while the driver reads rows
    of a complete answer. The drain reads to 'Z' with no cancel, and the
    transaction stays usable."""
    srv = Server()
    c = _conn(srv)
    cur = c.cursor()
    cur.execute("SELECT ROWS 1")
    cur.fetchall()
    orig = c.handle_DATA_ROW
    state = {"n": 0}

    def interrupted(data, cursor):
        state["n"] += 1
        if state["n"] == 3:
            raise KeyboardInterrupt()
        return orig(data, cursor)
    c.handle_DATA_ROW = interrupted
    time.sleep(0.05)
    try:
        cur.execute("SELECT ROWS 20")
    except KeyboardInterrupt:
        pass
    else:
        raise AssertionError("no KeyboardInterrupt")
    c.handle_DATA_ROW = orig
    time.sleep(0.2)
    assert srv.cancels == [], "Ctrl-C sent a cancel after the complete answer"
    assert c._sock is not None and not c._tx_failed
    cur.execute("SELECT ROWS 2")
    assert _rows(cur) == [0, 1]
    c.commit()
    srv.close()
    print("ok   Ctrl-C on a complete answer: no cancel, transaction usable")


def test_cancel_at_once_when_reader_waits():
    """Rule 2: the reader waits for the server: the cancel goes out at
    the deadline."""
    srv = Server()
    c = _conn(srv, autocommit=True)
    cur = c.cursor()
    cur.query_timeout = 0.3
    t0 = time.monotonic()
    try:
        cur.execute("SELECT SLOW")
    except core.QueryTimeoutError:
        pass
    else:
        raise AssertionError("no QueryTimeoutError")
    took = time.monotonic() - t0
    assert len(srv.cancels) == 1 and took < 1.5, (srv.cancels, took)
    cur.execute("SELECT ROWS 1")
    assert _rows(cur) == [0]
    srv.close()
    print("ok   the cancel goes out at once when the reader waits (%.2f s)"
          % took)


def test_cancel_when_probe_finds_no_byte():
    """Rule 2 with a held stream: the timer fires while the caller holds
    rows and the statement still runs. The next read finds no byte, so
    the cancel goes out then."""
    srv = Server()
    c = _conn(srv, autocommit=True)
    cur = c.cursor()
    cur.fetch_size = 5
    cur.query_timeout = 0.2
    cur.execute("SELECT HOLD 20")
    cur.fetchone()
    time.sleep(0.5)
    assert srv.cancels == [], "the cancel did not wait for the reader"
    try:
        _rows(cur)
    except core.QueryTimeoutError:
        pass
    else:
        raise AssertionError("no QueryTimeoutError")
    assert len(srv.cancels) == 1, srv.cancels
    srv.close()
    print("ok   a held stream of a running statement gets the cancel at the "
          "first read that finds no byte")


def test_byte_bound():
    """Rule 3: a server that sends without a pause never lets a probe find
    no byte. The cancel goes out after LATE_CANCEL_MAX_BYTES."""
    srv = Server()
    c = _conn(srv, autocommit=True)
    c.LATE_CANCEL_MAX_BYTES = 1 << 20
    c.LATE_CANCEL_MAX_READ = 30.0
    cur = c.cursor()
    cur.fetch_size = 10
    cur.query_timeout = 0.2
    cur.execute("SELECT FLOOD")
    cur.fetchone()
    time.sleep(0.4)                 # the timer fires; nothing is read
    try:
        while cur.fetchmany(1000):
            pass
    except core.QueryTimeoutError:
        pass
    else:
        raise AssertionError("no QueryTimeoutError: the flood ended "
                             "without a cancel")
    assert len(srv.cancels) == 1, srv.cancels
    srv.close()
    print("ok   the byte bound sends the cancel to a server that keeps "
          "sending")


def test_read_time_bound():
    """Rule 3: a server that sends a little at short intervals, so that
    every probe finds a byte. The cancel goes out after
    LATE_CANCEL_MAX_READ seconds of socket reads."""
    srv = Server()
    c = _conn(srv, autocommit=True)
    c.LATE_CANCEL_MAX_READ = 0.3
    c.LATE_CANCEL_PROBE_WAIT = 0.05
    cur = c.cursor()
    cur.fetch_size = 1
    cur.query_timeout = 0.2
    cur.execute("SELECT TRICKLE")
    cur.fetchone()
    time.sleep(0.4)                 # the timer fires; nothing is read
    assert srv.cancels == []
    t0 = time.monotonic()
    try:
        while cur.fetchone() is not None:
            pass
    except core.QueryTimeoutError:
        pass
    else:
        raise AssertionError("no QueryTimeoutError: the trickle ended "
                             "without a cancel")
    took = time.monotonic() - t0
    assert len(srv.cancels) == 1 and took < 5, (srv.cancels, took)
    srv.close()
    print("ok   the read-time bound sends the cancel (%.2f s of reads)"
          % took)


def test_late_error_read_at_statement_end():
    """Rule 4: the cancel and the 'Z' cross. The statement ends without an
    error, then the late 'E' comes. The driver reads it, raises
    QueryTimeoutError, marks the transaction failed; rollback() and the
    next statement work."""
    srv = Server()
    c = _conn(srv)
    cur = c.cursor()
    cur.query_timeout = 0.2
    try:
        cur.execute("SELECT RACE")
    except core.QueryTimeoutError as exc:
        assert "rollback()" in str(exc), exc
    else:
        raise AssertionError("no error for the late cancel")
    assert len(srv.cancels) == 1
    assert c._tx_failed
    try:
        c.commit()
    except core.TransactionRolledBackError:
        pass
    else:
        raise AssertionError("commit() of an aborted transaction passed")
    cur.query_timeout = None
    cur.execute("SELECT ROWS 2")
    assert _rows(cur) == [0, 1]
    c.rollback()
    srv.close()
    print("ok   a late cancel answer at the statement end fails the "
          "transaction; the connection stays usable")


def test_late_error_read_before_next_statement():
    """Rule 4: the late 'E' comes after the bounded wait. The next
    statement reads it (before: ConnectionClosedError "b'E' after
    ReadyForQuery"), and rollback() works."""
    srv = Server()
    srv.late_delay = 0.3
    c = _conn(srv)
    c.LATE_CANCEL_ERROR_WAIT = 0.0
    cur = c.cursor()
    cur.query_timeout = 0.2
    cur.execute("SELECT RACE")
    assert _rows(cur) == [0]
    time.sleep(0.6)                 # the late 'E' is on the socket now
    c.rollback()
    assert c._sock is not None, "the late answer closed the connection"
    assert not c.in_transaction
    cur.query_timeout = None
    cur.execute("SELECT ROWS 1")
    assert _rows(cur) == [0]
    srv.close()
    print("ok   a late cancel answer before the next statement is read, "
          "the connection stays usable")


def test_commit_reads_late_answer_first():
    """Rule 4 for commit(): a late cancel answer waits on the socket. NPS
    answers the COMMIT of an aborted transaction with the tag COMMIT and
    rolls back, so commit() must read the late answer first and raise."""
    srv = Server()
    c = _conn(srv)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    assert c.in_transaction
    c._send_cancel(c._cancel_ticket())   # the cancel crosses the 'Z'
    time.sleep(0.2)
    try:
        c.commit()
    except core.TransactionRolledBackError:
        pass
    else:
        raise AssertionError("commit() reported a commit that the server "
                             "rolled back")
    assert srv.committed == [], srv.committed
    cur.execute("SELECT ROWS 1")
    assert _rows(cur) == [0]
    srv.close()
    print("ok   commit() reads a late cancel answer first and raises")


def test_cancel_at_once_during_load():
    """Rule 2: while an external-table load sends its file, the reader
    does not read, so a cancel must not wait for it."""
    srv = Server()
    c = _conn(srv)
    with c._cancel_cv():
        assert c._late_cancel_wait() is not None
        c._release_late_cancel()
        c._ext_loading = True
        assert c._late_cancel_wait() is None
    srv.close()
    print("ok   a cancel during a load file send goes out at once")


def test_idle_bytes_without_cancel_still_close():
    """#739 stays: bytes after 'Z' with no cancel sent close the
    connection."""
    srv = Server()
    c = _conn(srv, autocommit=True)
    cur = c.cursor()
    cur.execute("SELECT ROWS 1")
    _rows(cur)
    srv._error(CANCELLED)
    srv.out += Z
    srv._flush_out()
    time.sleep(0.1)
    try:
        cur.execute("SELECT ROWS 1")
    except core.ConnectionClosedError:
        pass
    else:
        raise AssertionError("stray bytes after 'Z' were accepted")
    srv.close()
    print("ok   bytes after 'Z' with no cancel sent still close (#739)")


def _interrupted_flood(srv, drain_one):
    """Ctrl-C while the driver reads a running FLOOD stream; drain_one
    replaces _drain_one, so the drain ends early. Returns the count of
    cancel requests that the server had when the driver closed."""
    c = _conn(srv, autocommit=True)
    cur = c.cursor()
    cur.fetch_size = 10
    cur.execute("SELECT FLOOD")
    cur.fetchone()
    orig_row = c.handle_DATA_ROW
    state = {"n": 0}

    def row(data, cursor):
        state["n"] += 1
        if state["n"] == 50:
            raise KeyboardInterrupt()
        return orig_row(data, cursor)
    c.handle_DATA_ROW = row
    c._drain_one = lambda: drain_one(c)
    at_close = []
    orig_close = c._close_quietly

    def close():
        at_close.append(len(srv.cancels))
        orig_close()
    c._close_quietly = close
    try:
        while cur.fetchmany(1000):
            pass
    except KeyboardInterrupt:
        pass
    else:
        raise AssertionError("no KeyboardInterrupt")
    assert c._sock is None, "the failed drain did not close"
    return at_close


def test_failed_drain_sends_held_cancel_before_close():
    """Review M1: the Ctrl-C recovery holds its cancel until the reader
    must wait. When the drain ends early (a frame with no fixed size, as
    an external-table frame), the driver closes the socket. A close under
    a running query restarts NPS 7.2 (#816), so the held cancel must go
    out first."""
    srv = Server()
    at_close = _interrupted_flood(srv, lambda c: False)
    assert at_close and at_close[0] == 1, (
        "the socket closed under the running query with %r cancel "
        "requests sent" % (at_close,))
    srv.close()
    print("ok   a drain that ends early sends the held cancel before the "
          "close")


def test_interrupted_drain_sends_held_cancel_before_close():
    """Review M1: a second Ctrl-C inside a message of the drain (the
    position is lost) also closes. The held cancel goes out first."""
    srv = Server()

    def broken(c):
        c._pos_known = False
        raise KeyboardInterrupt()
    at_close = _interrupted_flood(srv, broken)
    assert at_close and at_close[0] == 1, (
        "the socket closed under the running query with %r cancel "
        "requests sent" % (at_close,))
    srv.close()
    print("ok   a drain that a second Ctrl-C breaks sends the held cancel "
          "before the close")


class _SigintAfterRecv(object):
    """The real socket, but a Ctrl-C becomes pending when a probe recv
    returns data, and Python raises it at the next call (as the signal
    check of the interpreter does)."""

    def __init__(self, sock, conn):
        self.s, self.conn = sock, conn
        self.pending, self.fired, self.lost = False, 0, 0

    def gettimeout(self):
        return self.s.gettimeout()

    def settimeout(self, t):
        self.s.settimeout(t)
        if self.pending:
            self.pending = False
            self.fired += 1
            raise KeyboardInterrupt()

    def recv_into(self, b):
        n = self.s.recv_into(b)
        # Only a probe read sets a timeout of its own on the socket.
        if n and self.fired == 0 and not self.pending \
                and self.s.gettimeout() == self.conn.LATE_CANCEL_PROBE_WAIT:
            self.pending = True
            self.lost = n
        return n


def test_probe_keeps_bytes_on_interrupt():
    """Review M2: a Ctrl-C that comes just after the 5 ms probe read got
    data was raised in the probe's clean-up, so the bytes in the buffer
    were lost (8192 in the review), the drain read garbage and the
    connection closed. Now the probe returns the bytes and the interrupt
    comes at the next message boundary: the recovery drains to 'Z', and
    the connection stays usable."""
    srv = Server()
    c = _conn(srv, autocommit=True)
    # A long probe wait: on a slow host a 5 ms probe can find no byte of
    # the flood and send the cancel before the interrupt (CI run).
    c.LATE_CANCEL_PROBE_WAIT = 0.5
    cur = c.cursor()
    cur.fetch_size = 10
    cur.query_timeout = 0.2
    cur.execute("SELECT FLOOD")
    cur.fetchone()
    time.sleep(0.4)                 # the timer fires: the cancel is held
    raw = c._sock._watch
    px = _SigintAfterRecv(raw._sockobj, c)
    raw._sockobj = px
    try:
        while cur.fetchmany(1000):
            pass
    except KeyboardInterrupt:
        pass
    else:
        raise AssertionError("no KeyboardInterrupt")
    raw._sockobj = px.s
    assert px.fired == 1, px.fired
    assert c._sock is not None, (
        "the interrupt after a probe read lost %d bytes and closed the "
        "connection" % px.lost)
    assert c._usock.gettimeout() != c.LATE_CANCEL_PROBE_WAIT, \
        "the probe left its short timeout on the socket"
    cur.query_timeout = None
    cur.execute("SELECT ROWS 2")
    assert _rows(cur) == [0, 1]
    srv.close()
    print("ok   a Ctrl-C after a probe read keeps the bytes; the drain "
          "ends at 'Z'")


def test_kept_interrupt_at_statement_end_is_raised():
    """Review M2: the probe read that kept a Ctrl-C back can be the last
    read of the answer. The interrupt is then raised after the complete
    statement, never dropped; the transaction stays usable."""
    srv = Server()
    c = _conn(srv)
    cur = c.cursor()
    orig = c._answer_at_z

    def at_z():
        orig()
        c._read_interrupt = KeyboardInterrupt()   # kept by the last read
    c._answer_at_z = at_z
    try:
        cur.execute("SELECT ROWS 3")
    except KeyboardInterrupt:
        pass
    else:
        raise AssertionError("the kept-back interrupt was dropped")
    c._answer_at_z = orig
    assert c._sock is not None and not c._tx_failed
    assert srv.cancels == []
    cur.execute("SELECT ROWS 2")
    assert _rows(cur) == [0, 1]
    c.commit()
    srv.close()
    print("ok   a Ctrl-C kept back by the last read is raised after the "
          "statement")


def test_hard_cap_paused_consumer():
    """S2 (cross-driver rule): the application stops fetching while the
    statement still runs. No read happens, so no probe can release the
    held cancel. A timer sends it at LATE_CANCEL_HARD_CAP after the
    timeout (30 s; shortened here)."""
    srv = Server()
    c = _conn(srv, autocommit=True)
    c.LATE_CANCEL_HARD_CAP = 0.6
    cur = c.cursor()
    cur.fetch_size = 10
    cur.query_timeout = 0.2
    cur.execute("SELECT FLOOD")
    cur.fetchone()
    time.sleep(0.5)                 # the timer fired; the cancel is held
    assert srv.cancels == [], "the cancel did not wait for the reader"
    time.sleep(0.8)                 # no fetch: the cap passes
    assert len(srv.cancels) == 1, (
        "a paused consumer got no cancel at the hard cap: %r" % srv.cancels)
    try:
        while cur.fetchmany(1000):
            pass
    except core.QueryTimeoutError:
        pass
    else:
        raise AssertionError("no QueryTimeoutError")
    assert len(srv.cancels) == 1, srv.cancels
    cur.query_timeout = None
    cur.execute("SELECT ROWS 1")
    assert _rows(cur) == [0]
    srv.close()
    print("ok   the hard cap sends the held cancel of a paused consumer")


def test_hard_cap_slow_consumer():
    """S2: a slow consumer of a streaming answer. Every probe finds bytes,
    and the reads stay under the byte and read-time bounds, so only the
    hard cap sends the cancel."""
    srv = Server()
    c = _conn(srv, autocommit=True)
    c.LATE_CANCEL_MAX_BYTES = 1 << 40
    c.LATE_CANCEL_MAX_READ = 300.0
    c.LATE_CANCEL_HARD_CAP = 0.8
    cur = c.cursor()
    cur.fetch_size = 10
    cur.query_timeout = 0.2
    cur.execute("SELECT FLOOD")
    cur.fetchone()
    t0 = time.monotonic()
    timed_out = False
    try:
        while time.monotonic() - t0 < 3.0:
            if not cur.fetchmany(50):
                break
            time.sleep(0.05)
    except core.QueryTimeoutError:
        timed_out = True
    assert len(srv.cancels) == 1, (
        "a slow consumer got no cancel at the hard cap: %r" % srv.cancels)
    took = srv.cancels[0][0] - t0
    assert took < 0.2 + 0.8 + 0.8, took
    if not timed_out:
        try:
            while cur.fetchmany(1000):
                pass
        except core.QueryTimeoutError:
            pass
        else:
            raise AssertionError("no QueryTimeoutError")
    cur.query_timeout = None
    cur.execute("SELECT ROWS 1")
    assert _rows(cur) == [0]
    srv.close()
    print("ok   the hard cap sends the held cancel of a slow consumer "
          "(%.2f s after the fetch start)" % took)


def test_hard_cap_on_complete_answer_fails_tx_visibly():
    """S2: the cap also fires when the complete answer is already here
    (the consumer paused). The cancel reaches an idle session in a
    transaction; the late 'E' logic reports it: QueryTimeoutError, the
    transaction is failed, and the connection stays usable."""
    srv = Server()
    c = _conn(srv)
    c.LATE_CANCEL_HARD_CAP = 0.4
    cur = c.cursor()
    cur.fetch_size = 5
    cur.query_timeout = 0.2
    cur.execute("SELECT ROWS 40")
    cur.fetchone()
    time.sleep(1.0)
    assert len(srv.cancels) == 1, srv.cancels
    try:
        _rows(cur)
    except core.QueryTimeoutError as exc:
        assert "rollback()" in str(exc), exc
    else:
        raise AssertionError("the late cancel answer was not reported")
    assert c._tx_failed and c._sock is not None
    try:
        c.commit()
    except core.TransactionRolledBackError:
        pass
    else:
        raise AssertionError("commit() of an aborted transaction passed")
    cur.query_timeout = None
    cur.execute("SELECT ROWS 1")
    assert _rows(cur) == [0]
    c.rollback()
    srv.close()
    print("ok   a cap cancel that crosses the complete answer fails the "
          "transaction visibly; the connection stays usable")


def test_held_cancel_thread_ends_when_release_is_lost():
    """S2: a Ctrl-C between `_late_wake = None` and `wake.set()` leaves
    the Event unset. The thread of the held cancel must not wait for ever:
    it sees that the statement ended, and sends nothing."""
    srv = Server()
    c = _conn(srv)
    c.LATE_CANCEL_HARD_CAP = 60.0
    with c._cancel_cv():
        c._running = 7
        wake = c._late_cancel_wait()
    t = threading.Thread(target=c._cancel_after_wake,
                         args=(7, wake, "timeout"), daemon=True)
    t.start()
    with c._cancel_cv():
        c._late_wake = None         # the release, then the interrupt
        c._running = None           # the statement ended
    t.join(3.0)
    assert not t.is_alive(), "the held cancel thread waits for ever"
    assert srv.cancels == []
    srv.close()
    print("ok   the held cancel thread ends when its release is lost")


def test_slow_send_does_not_mark_next_statement():
    """Review N4: the end of a statement waits for a cancel send for
    CANCEL_CONNECT_TIMEOUT at most. A send that outlives that wait must
    not mark the NEXT statement as cancelled (its end would then wait for
    a late error, and a pool would close the session)."""
    srv = Server()
    c = _conn(srv, autocommit=True)
    cur = c.cursor()
    cur.execute("SELECT ROWS 1")
    _rows(cur)
    with c._cancel_cv():
        ticket = c._cancel_ticket()     # taken for the statement before
    cur.execute("SELECT ROWS 1")        # the next statement
    _rows(cur)
    c._send_cancel(ticket)              # the slow send ends only now
    assert not c._late_cancel_sent, \
        "a slow cancel send marked the next statement"
    with c._cancel_cv():
        ticket = c._cancel_ticket()
    c._send_cancel(ticket)
    assert c._late_cancel_sent, "a send for this statement must mark it"
    srv.close()
    print("ok   a cancel send that outlives its statement does not mark "
          "the next one")


if __name__ == "__main__":
    for name, fn in list(globals().items()):
        if name.startswith("test_") and callable(fn):
            fn()
    print("late_cancel_1025_test: all passed")
