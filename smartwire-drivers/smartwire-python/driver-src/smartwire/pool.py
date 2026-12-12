"""A thread-safe pool of NPS connections (issue #977).

Use::

    import smartwire
    pool = smartwire.create_pool(max_size=8, host=..., user=...,
                                 password=..., database=...)
    with pool.acquire() as conn:
        cur = conn.cursor()
        cur.execute("SELECT 1")
        conn.commit()
    pool.close()

acquire() gives a lease: a PooledConnection that acts as the Connection
until it goes back to the pool (at the end of the with block, at
conn.close(), or at pool.release(conn)). After that, the lease and every
cursor that it made refuse all use, so one checkout never reaches the
session of the next caller.

At the return the pool makes the session clean for the next caller, or
closes it (fail closed). It closes the session when:

- the connection is closed or broken;
- a statement still runs on another thread, or a cancel request is in
  flight or went out during the last statement (a late cancel answer could
  hit the next caller, issue #1025);
- the session ran a statement that can change it beyond the transaction:
  any first keyword outside an allowlist (SET, RESET, CALL, EXEC, EXECUTE,
  ALTER SESSION, CREATE TEMP/TEMPORARY/GLOBAL/LOCAL, SELECT ... INTO TEMP,
  and every unknown keyword), or the application called
  conn.mark_session_dirty();
- an open result cannot be ended without a cancel, or the ROLLBACK of an
  open transaction fails.

An open result is read to its end when its rest is already on the socket;
otherwise the driver cancels it and reads the answer to ReadyForQuery
(issue #188: never a socket close under a running query, NPS 7.2 restarts),
and the pool closes the session. An open or failed transaction is rolled
back. autocommit and query_timeout go back to their values at the login.

acquire() gives the most recently returned idle session. A session that
was idle for health_check_after seconds or more runs "SELECT 1" first; a
session that fails it is closed and replaced. A session that was idle for
max_idle seconds or more is closed. At max_size, acquire() waits for a
return, and raises PoolTimeoutError after acquire_timeout seconds.
"""
import contextlib
import threading
import time
import weakref
from collections import deque

from . import core

__all__ = ["Pool", "PooledConnection", "PoolTimeoutError", "create_pool"]


class PoolTimeoutError(core.OperationalError):
    """#977: acquire() found no free session within its timeout."""


def _seconds(name, value, zero_ok):
    if value is None:
        return None
    if (isinstance(value, bool) or not isinstance(value, (int, float))
            or value != value or value in (float("inf"), float("-inf"))
            or value < 0 or (value == 0 and not zero_ok)):
        raise core.ProgrammingError(
            "%s must be a number of seconds %s, or None (got %r); no "
            "connection was opened"
            % (name, "of 0 or more" if zero_ok else "above 0", value))
    return float(value)


def _size(name, value, low):
    if isinstance(value, bool) or not isinstance(value, int) or value < low:
        raise core.ProgrammingError(
            "%s must be an integer of %d or more (got %r); no connection "
            "was opened" % (name, low, value))
    return value


class _Lease(object):
    """The state of one checkout."""

    def __init__(self, conn):
        self.conn = conn
        self.cursors = weakref.WeakSet()
        self.returned = False


class PooledConnection(object):
    """#977: one checkout of a pooled connection. It forwards to the
    Connection while the lease is open. close() gives the session back to
    the pool; it never closes it."""

    __slots__ = ("_pool", "_lease", "__weakref__")

    def __init__(self, pool, lease):
        object.__setattr__(self, "_pool", pool)
        object.__setattr__(self, "_lease", lease)

    def _conn(self):
        lease = self._lease
        if lease.returned:
            raise core.InterfaceError(
                "this connection went back to the pool; acquire() a new one")
        return lease.conn

    def cursor(self):
        cur = self._conn().cursor()
        self._lease.cursors.add(cur)
        return cur

    def transaction(self):
        """Connection.transaction() of the session. `with lease.transaction()
        as conn` gives this lease, not the raw Connection, so that the
        cursors of the block are tracked by the lease (review of PR #1110,
        N3)."""
        return core._TransactionBlock(self._conn(), handle=self)

    def close(self):
        """Give the session back to the pool (it stays open there). A
        second call does nothing."""
        if not self._lease.returned:
            self._pool._release_lease(self._lease)

    @property
    def returned(self):
        return self._lease.returned

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_value, traceback):
        self.close()

    def __getattr__(self, name):
        return getattr(self._conn(), name)

    def __setattr__(self, name, value):
        setattr(self._conn(), name, value)

    def __repr__(self):
        return "<PooledConnection %s>" % (
            "returned" if self._lease.returned else repr(self._lease.conn))


class Pool(object):
    """#977: a thread-safe pool of NPS connections. Make it with
    create_pool() (or Pool(...) and open()). connect_kwargs go to
    smartwire.connect() for each new session."""

    def __init__(self, min_size=0, max_size=10, acquire_timeout=60.0,
                 health_check_after=30.0, max_idle=600.0, **connect_kwargs):
        self._min = _size("min_size", min_size, 0)
        self._max = _size("max_size", max_size, 1)
        if self._min > self._max:
            raise core.ProgrammingError(
                "min_size (%d) must not be above max_size (%d); no "
                "connection was opened" % (min_size, max_size))
        self._acquire_timeout = _seconds("acquire_timeout", acquire_timeout,
                                         False)
        self._health_after = _seconds("health_check_after",
                                      health_check_after, True)
        self._max_idle = _seconds("max_idle", max_idle, False)
        self._connect_kwargs = connect_kwargs
        self._cv = threading.Condition(threading.Lock())
        self._idle = deque()        # (Connection, monotonic time of return)
        self._leases = set()
        self._size = 0              # idle + in use + opening
        self._closed = False
        self._opened = False
        self.discarded = 0          # sessions closed at the return
        # CATALOG-AND-LOAD.md section 6: acquire() calls that had to wait
        # for a session, and the ones that ended in PoolTimeoutError.
        self._waits = 0
        self._timeouts = 0

    # -- monitoring -----------------------------------------------------
    @property
    def size(self):
        return self._size

    @property
    def idle(self):
        return len(self._idle)

    @property
    def in_use(self):
        return len(self._leases)

    @property
    def closed(self):
        return self._closed

    def stats(self):
        """The state of the pool as one dict, read under the pool lock
        (CATALOG-AND-LOAD.md section 6): size (sessions open or opening),
        idle, in_use, min_size, max_size, waits (acquire() calls that
        waited for a session), timeouts (acquire() calls that raised
        PoolTimeoutError), discarded (sessions closed at their return)
        and closed."""
        with self._cv:
            return {"size": self._size, "idle": len(self._idle),
                    "in_use": len(self._leases), "min_size": self._min,
                    "max_size": self._max, "waits": self._waits,
                    "timeouts": self._timeouts, "discarded": self.discarded,
                    "closed": self._closed}

    # -- open and close ---------------------------------------------------
    def _connect(self):
        import smartwire
        return smartwire.connect(**self._connect_kwargs)

    def _new_session(self):
        conn = self._connect()
        conn._track_session = True
        conn._session_dirty = False
        conn._pool_autocommit = conn.autocommit
        return conn

    def open(self):
        """Open min_size sessions. A failure closes the ones opened and
        raises: a pool that cannot log in fails at the start."""
        with self._cv:
            if self._opened:
                return self
            self._check_open()
            self._opened = True
        try:
            while True:
                with self._cv:
                    if self._size >= self._min:
                        break
                    self._size += 1
                try:
                    conn = self._new_session()
                except BaseException:
                    with self._cv:
                        self._size -= 1
                    raise
                with self._cv:
                    self._idle.append((conn, time.monotonic()))
                    self._cv.notify()
        except BaseException:
            self.close()
            raise
        return self

    def close(self):
        """Close the idle sessions now. A session in use closes when its
        lease ends. acquire() after close() raises. Safe to call twice."""
        with self._cv:
            self._closed = True
            idle, self._idle = list(self._idle), deque()
            self._size -= len(idle)
            self._cv.notify_all()
        for conn, _since in idle:
            self._close_session(conn)

    def __enter__(self):
        return self.open()

    def __exit__(self, exc_type, exc_value, traceback):
        self.close()

    def _check_open(self):
        if self._closed:
            raise core.InterfaceError("the pool is closed")

    # -- acquire and release ----------------------------------------------
    def acquire(self, timeout=None):
        """A lease on a session: use it in a with block, or call its
        close() (or release()) at the end. timeout (seconds) replaces
        acquire_timeout for this call."""
        timeout = (_seconds("timeout", timeout, False) if timeout is not None
                   else self._acquire_timeout)
        deadline = None if timeout is None else time.monotonic() + timeout
        waited = False
        while True:
            conn = None
            with self._cv:
                expired = self._take_expired()
            self._close_expired(expired)
            with self._cv:
                while True:
                    self._check_open()
                    if self._idle:
                        conn, since = self._idle.pop()
                        break
                    if self._size < self._max:
                        self._size += 1
                        break
                    left = None if deadline is None else (
                        deadline - time.monotonic())
                    if left is not None and left <= 0:
                        self._timeouts += 1
                        raise PoolTimeoutError(
                            "no free connection in the pool within %s s "
                            "(max_size %d)" % (timeout, self._max))
                    if not waited:
                        waited = True
                        self._waits += 1
                    self._cv.wait(left)
            if conn is None:
                try:
                    conn = self._new_session()
                except BaseException:
                    with self._cv:
                        self._size -= 1
                        self._cv.notify()
                    raise
            elif not self._usable(conn, time.monotonic() - since):
                self._drop(conn)
                continue
            lease = _Lease(conn)
            with self._cv:
                self._leases.add(lease)
            return PooledConnection(self, lease)

    def release(self, conn):
        """Give a lease back to the pool (the same as conn.close())."""
        if not isinstance(conn, PooledConnection):
            raise core.InterfaceError(
                "release() takes a PooledConnection from acquire()")
        conn.close()

    def _usable(self, conn, idle_for):
        """The checks at acquire(): open, not too long idle, and a health
        check after health_check_after seconds of idle time."""
        if conn._sock is None:
            return False
        if self._max_idle is not None and idle_for >= self._max_idle:
            return False
        if self._health_after is not None and idle_for >= self._health_after:
            try:
                cur = conn.cursor()
                cur.execute("SELECT 1")
                ok = [list(r) for r in cur.fetchall()] == [[1]]
                cur.close()
            except Exception as exc:
                conn.log.warning("pool: the health check failed (%s): the "
                                 "session is closed", type(exc).__name__)
                return False
            return ok and conn._sock is not None
        return True

    def _release_lease(self, lease):
        with self._cv:
            if lease.returned:
                return
            # One lease per checkout: from here the lease and its cursors
            # refuse every call.
            lease.returned = True
            self._leases.discard(lease)
        conn = lease.conn
        reason = self._reset(conn, lease)
        if reason is not None:
            conn.log.info("pool: the session is closed, not reused: %s",
                          reason)
            with self._cv:
                self.discarded += 1     # review N3: one writer at a time
            self._drop(conn)
            return
        with self._cv:
            if self._closed:
                self._size -= 1
                closing = True
            else:
                self._idle.append((conn, time.monotonic()))
                closing = False
            expired = self._take_expired()
            self._cv.notify()
        if closing:
            self._close_session(conn)
        self._close_expired(expired)

    def _take_expired(self):
        """Review S3, caller holds _cv: take the sessions at the old end of
        the idle list that passed max_idle. acquire() takes the newest
        session (LIFO), so under a steady load the old ones were never
        checked and stayed open for ever. Returns them; the caller closes
        them outside the lock."""
        expired = []
        if self._max_idle is None:
            return expired
        now = time.monotonic()
        while self._idle and now - self._idle[0][1] >= self._max_idle:
            expired.append(self._idle.popleft()[0])
        self._size -= len(expired)
        if expired:
            self._cv.notify_all()
        return expired

    def _close_expired(self, expired):
        for conn in expired:
            conn.log.info("pool: the session was idle for max_idle (%s s): "
                          "it is closed", self._max_idle)
            self._close_session(conn)

    def _reset(self, conn, lease):
        """Make the session clean for the next caller. Returns None when it
        is clean, else the reason to close it."""
        if conn._sock is None:
            return "the connection is closed"
        if conn._stream is not None:
            # #1025 rule: the rest of the answer is read when it is here;
            # a cancel goes out only when the server still works. Either
            # way the answer is read to ReadyForQuery (#188).
            lock = conn._exec_lock()
            if not lock.acquire(blocking=False):
                return "another thread reads the open result"
            try:
                conn._abort_stream()
            finally:
                lock.release()
            if conn._sock is None:
                return "the open result could not be ended"
        # Review N2: read the statement state under the cancel lock of the
        # session, as the end of a run writes it.
        lock = getattr(conn, "_cancel_lock", None)
        with lock if lock is not None else contextlib.nullcontext():
            busy = conn._running is not None or conn._cancel_inflight > 0
        if busy:
            return "a statement or a cancel request still runs"
        for cur in list(lease.cursors):
            try:
                cur.close()
            except Exception as exc:
                return "a cursor did not close (%s)" % type(exc).__name__
        if conn._late_cancel_sent:
            return "a cancel request went out during the last statement"
        if conn._session_dirty:
            return "a statement changed the session (SET, a temporary " \
                   "table, CALL, ...)"
        if conn.in_transaction or conn._tx_failed:
            try:
                conn.rollback()
            except Exception as exc:
                return "the ROLLBACK failed (%s)" % type(exc).__name__
            if conn.in_transaction or conn._sock is None:
                return "the ROLLBACK did not end the transaction"
        try:
            conn.autocommit = conn._pool_autocommit
            conn.query_timeout = conn._session_query_timeout
        except Exception as exc:
            return "the settings could not be reset (%s)" % type(exc).__name__
        return None

    def _drop(self, conn):
        with self._cv:
            self._size -= 1
            self._cv.notify()
        self._close_session(conn)

    @staticmethod
    def _close_session(conn):
        if conn._sock is None:
            return
        try:
            conn.close()     # cancels and drains a running query (#188)
        except Exception as exc:
            conn.log.warning("pool: close failed: %s", type(exc).__name__)


def create_pool(min_size=0, max_size=10, acquire_timeout=60.0,
                health_check_after=30.0, max_idle=600.0, **connect_kwargs):
    """#977: make and open a Pool. connect_kwargs are the arguments of
    smartwire.connect()."""
    return Pool(min_size=min_size, max_size=max_size,
                acquire_timeout=acquire_timeout,
                health_check_after=health_check_after, max_idle=max_idle,
                **connect_kwargs).open()
