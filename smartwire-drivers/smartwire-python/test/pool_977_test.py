"""Offline: the connection pool smartwire.create_pool (issue #977).

The rules:
1. acquire() reuses an idle session; at max_size it waits and raises
   PoolTimeoutError after the timeout.
2. One lease per checkout: after the return the lease and its cursors
   refuse every call.
3. The return rolls back an open or failed transaction and puts
   autocommit and query_timeout back.
4. A session that ran a statement that can change it (SET, CALL, EXEC,
   ALTER SESSION, CREATE TEMP, SELECT ... INTO TEMP, an unknown keyword,
   mark_session_dirty()) is closed, never reused (fail closed).
5. An open result: read to its end when it is complete (no cancel, the
   session is reused); a running one is cancelled and drained to 'Z'
   (#188), and the session is closed.
6. A session with a cancel in flight or a late cancel is closed.
7. A health check runs after health_check_after; a dead session is
   replaced. max_idle closes an old idle session.
8. close() closes idle sessions; acquire() after close() raises.

Runs the REAL driver on real socket pairs against the scripted server of
late_cancel_1025_test. Run: python3 test/pool_977_test.py
"""
import os
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from late_cancel_1025_test import Server, _conn, _rows  # noqa: E402
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402


class PoolServer(Server):
    """Accepts the statements that change a session."""

    def _run(self, stmt):
        s = stmt.lower()
        if not (self.in_tx and self.aborted):
            for head in ("create temp", "create global temp", "call",
                         "execute", "alter session", "select 1 into temp",
                         "lock"):
                if s.startswith(head):
                    self._tag(head.split()[0].upper())
                    return True
        return Server._run(self, stmt)


class TestPool(smartwire.Pool):
    """A pool whose sessions are scripted servers."""

    def __init__(self, **kw):
        self.servers = []
        smartwire.Pool.__init__(self, **kw)

    def _connect(self):
        srv = PoolServer()
        self.servers.append(srv)
        c = _conn(srv, autocommit=True)
        c._session_query_timeout = 0
        return c


def _pool(**kw):
    kw.setdefault("health_check_after", None)
    return TestPool(**kw).open()


def _real(lease):
    return lease._lease.conn


def test_option_checks():
    for kw in ({"max_size": 0}, {"min_size": -1}, {"max_size": True},
               {"min_size": 3, "max_size": 2}, {"acquire_timeout": 0},
               {"health_check_after": -1}, {"max_idle": float("nan")}):
        try:
            TestPool(**kw)
        except core.ProgrammingError:
            pass
        else:
            raise AssertionError("bad option passed: %r" % (kw,))
    print("ok   bad pool options raise before any connection")


def test_reuse_and_min_size():
    pool = _pool(min_size=2, max_size=3)
    assert pool.size == 2 and pool.idle == 2
    with pool.acquire() as conn:
        first = _real(conn)
        cur = conn.cursor()
        cur.execute("SELECT 1")
        assert _rows(cur) == [1]
    with pool.acquire() as conn:
        assert _real(conn) is first, "the last returned session is reused"
    assert pool.size == 2 and pool.discarded == 0
    pool.close()
    print("ok   acquire() reuses the last returned session")


def test_one_lease_per_checkout():
    pool = _pool(max_size=1)
    conn = pool.acquire()
    cur = conn.cursor()
    conn.close()
    for what, call in (("cursor()", lambda: conn.cursor()),
                       ("commit()", lambda: conn.commit()),
                       ("autocommit", lambda: conn.autocommit)):
        try:
            call()
        except core.InterfaceError:
            pass
        else:
            raise AssertionError("%s worked after the return" % what)
    try:
        cur.execute("SELECT 1")
    except core.Error:
        pass
    else:
        raise AssertionError("a cursor of a returned lease ran a statement")
    conn.close()        # a second close does nothing
    assert pool.in_use == 0 and pool.idle == 1
    pool.close()
    print("ok   a returned lease and its cursors refuse every call")


def test_rollback_at_return():
    pool = _pool(max_size=1)
    with pool.acquire() as conn:
        srv = pool.servers[0]
        conn.autocommit = False
        conn.query_timeout = 7
        cur = conn.cursor()
        cur.execute("INSERT INTO t VALUES (5)")
        assert conn.in_transaction
    assert srv.committed == [] and srv.sent[-1].lower() == "rollback", \
        srv.sent
    with pool.acquire() as conn:
        assert not conn.in_transaction
        assert conn.autocommit is True and conn.query_timeout == 0
        cur = conn.cursor()
        cur.execute("INSERT INTO t VALUES (6)")
    assert srv.committed == [6]
    assert pool.discarded == 0
    pool.close()
    print("ok   the return rolls back and resets autocommit and "
          "query_timeout")


def test_failed_transaction_at_return():
    pool = _pool(max_size=1)
    with pool.acquire() as conn:
        conn.autocommit = False
        cur = conn.cursor()
        try:
            cur.execute("SELECT 1/0")
        except core.Error:
            pass
        assert _real(conn)._tx_failed
    with pool.acquire() as conn:
        assert not _real(conn)._tx_failed and not conn.in_transaction
        cur = conn.cursor()
        cur.execute("SELECT 2")
        assert _rows(cur) == [2]
    assert pool.discarded == 0
    pool.close()
    print("ok   a failed transaction is rolled back at the return")


def test_changed_session_is_closed():
    for sql in ("SET x = 1", "CREATE TEMP TABLE tt (a int)",
                "CREATE GLOBAL TEMP TABLE tt (a int)", "CALL p()",
                "EXECUTE p", "ALTER SESSION SET x", "SELECT 1 INTO TEMP tt",
                "LOCK t", "SELECT 1; SET x = 1", "dirty"):
        pool = _pool(max_size=1)
        with pool.acquire() as conn:
            first = _real(conn)
            if sql == "dirty":
                conn.mark_session_dirty()
            else:
                conn.cursor().execute(sql)
        assert pool.discarded == 1, (sql, pool.discarded)
        assert first._sock is None, "the changed session stays open"
        with pool.acquire() as conn:
            assert _real(conn) is not first, sql
        pool.close()
    print("ok   a session that ran SET, CALL, EXECUTE, ALTER SESSION, a "
          "temp table, LOCK or mark_session_dirty() is closed")


def test_clean_statements_keep_the_session():
    pool = _pool(max_size=1)
    with pool.acquire() as conn:
        first = _real(conn)
        cur = conn.cursor()
        for sql in ("SELECT 1", "CREATE TABLE t2 (a int)",
                    "INSERT INTO t VALUES (1)", "SHOW x",
                    "/* SET */ SELECT 'SET x = 1'"):
            cur.execute(sql)
    with pool.acquire() as conn:
        assert _real(conn) is first
    assert pool.discarded == 0
    pool.close()
    print("ok   SELECT, CREATE TABLE, INSERT, SHOW keep the session")


def test_classifier():
    dirty = ("SET x=1", "reset all", "CALL p()", "exec p", "execute p",
             "ALTER SESSION SET a", "CREATE TEMPORARY TABLE t (a int)",
             "create local temp table t (a int)", "select * into temp t "
             "from x", "with a as (select 1) select * into temp t from a",
             "SET/**/SCHEMA x", "select 1; set a = 1", "lock table t",
             # NPS nests block comments (PR #1110, N6): an unclosed
             # nested comment cannot be split, so it counts as a change.
             "select 1 /* /* */", "select 'x", b"SET x = 1", None,
             # Review N1: a bare CREATE or ALTER (as the .NET pool).
             "CREATE", "alter", "create;", "select 1; ALTER")
    clean = ("select 1", "select 1 /* /* set */ */", "SELECT 'set x'",
             "create table t (a int)",
             "alter table t add column b int", "insert into t values "
             "('a;set')", "-- set\nselect 1", "drop table t", "begin",
             "commit", "rollback", "select a into t2 from t",
             "update t set a = 1", b"select 1")
    for sql in dirty:
        assert core._changes_session(sql), sql
    for sql in clean:
        assert not core._changes_session(sql), sql
    print("ok   the session classifier fails closed (%d dirty, %d clean)"
          % (len(dirty), len(clean)))


def test_complete_open_result_is_read():
    pool = _pool(max_size=1)
    with pool.acquire() as conn:
        first = _real(conn)
        srv = pool.servers[0]
        cur = conn.cursor()
        cur.fetch_size = 5
        cur.execute("SELECT ROWS 40")
        cur.fetchone()
    time.sleep(0.1)
    assert srv.cancels == [], "a cancel went out for a complete answer"
    with pool.acquire() as conn:
        assert _real(conn) is first
        cur = conn.cursor()
        cur.execute("SELECT 3")
        assert _rows(cur) == [3]
    pool.close()
    print("ok   a complete open result is read at the return, no cancel, "
          "the session is reused")


def test_running_open_result_is_cancelled_and_closed():
    pool = _pool(max_size=1)
    with pool.acquire() as conn:
        first = _real(conn)
        srv = pool.servers[0]
        cur = conn.cursor()
        cur.fetch_size = 5
        cur.execute("SELECT HOLD 20")
        cur.fetchone()
    assert len(srv.cancels) == 1, srv.cancels
    assert first._sock is None and pool.discarded == 1
    pool.close()
    print("ok   a running open result is cancelled, drained and closed")


def test_cancel_state_closes():
    pool = _pool(max_size=1)
    with pool.acquire() as conn:
        first = _real(conn)
        conn.cursor().execute("SELECT 1")
        first._late_cancel_sent = True
    assert first._sock is None and pool.discarded == 1
    with pool.acquire() as conn:
        second = _real(conn)
        second._cancel_inflight = 1
    second._cancel_inflight = 0
    assert pool.discarded == 2
    pool.close()
    print("ok   a session with a cancel in flight or a late cancel is "
          "closed")


def test_wait_and_timeout():
    pool = _pool(max_size=1)
    held = pool.acquire()
    held_conn = _real(held)
    t0 = time.monotonic()
    try:
        pool.acquire(timeout=0.2)
    except smartwire.PoolTimeoutError:
        pass
    else:
        raise AssertionError("acquire() at max_size did not time out")
    assert time.monotonic() - t0 >= 0.19
    got = []
    t = threading.Thread(target=lambda: got.append(pool.acquire(timeout=5)))
    t.start()
    time.sleep(0.2)
    held.close()
    t.join(5)
    assert got and _real(got[0]) is held_conn, got
    got[0].close()
    assert pool.size == 1
    pool.close()
    print("ok   acquire() waits at max_size and raises PoolTimeoutError")


def test_health_check_and_max_idle():
    pool = _pool(max_size=2, health_check_after=0)
    with pool.acquire() as conn:
        first = _real(conn)
    srv = pool.servers[0]
    before = len(srv.sent)
    with pool.acquire() as conn:
        assert _real(conn) is first
    assert srv.sent[before:] == ["SELECT 1"], srv.sent[before:]
    # A dead session: the server end is gone.
    srv.close()
    with pool.acquire() as conn:
        assert _real(conn) is not first, "a dead session was given out"
        cur = conn.cursor()
        cur.execute("SELECT 4")
        assert _rows(cur) == [4]
    pool.close()
    pool = _pool(max_size=1, max_idle=0.1)
    with pool.acquire() as conn:
        first = _real(conn)
    time.sleep(0.2)
    with pool.acquire() as conn:
        assert _real(conn) is not first
    assert first._sock is None
    pool.close()
    print("ok   the health check replaces a dead session; max_idle closes "
          "an old one")


def test_max_idle_closes_old_end():
    """Review S3: acquire() takes the newest idle session (LIFO), so a
    steady load of one caller never reached the old sessions, and
    max_idle never closed them. Each acquire and release now closes the
    expired sessions at the old end of the idle list."""
    pool = _pool(max_size=4, max_idle=0.3)
    a = pool.acquire()
    b = pool.acquire()
    old = _real(a)
    a.close()                       # idle: [a, b]; b is the newest
    b.close()
    for _ in range(8):              # one caller, steady load
        time.sleep(0.1)
        with pool.acquire():
            pass
    assert old._sock is None, "max_idle did not close the old session"
    assert pool.idle == 1 and pool.size == 1, (pool.idle, pool.size)
    pool.close()
    print("ok   max_idle closes old idle sessions under a steady load")


def test_reset_reads_running_under_lock():
    """Review N2: the return reads the statement state of the session
    under its cancel lock. A statement end that holds the lock (as the
    end of a run does) is seen complete, so the session is reused."""
    pool = _pool(max_size=1)
    lease = pool.acquire()
    conn = _real(lease)
    holding = threading.Event()

    def statement_end():
        with conn._cancel_lock:
            conn._running = 5
            holding.set()
            time.sleep(0.3)
            conn._running = None
    t = threading.Thread(target=statement_end)
    t.start()
    holding.wait(2)
    lease.close()
    t.join()
    assert pool.discarded == 0 and conn._sock is not None, (
        "the return read the statement state outside the lock")
    pool.close()
    print("ok   the return reads the statement state under the cancel lock")


def test_close():
    pool = _pool(min_size=1, max_size=2)
    idle_conn = pool._idle[-1][0]
    lease = pool.acquire()
    other = pool.acquire()
    other_conn = _real(other)
    other.close()
    pool.close()
    assert lease._lease.conn is idle_conn       # the idle one was taken
    assert other_conn._sock is None, "an idle session stayed open"
    in_use = _real(lease)
    lease.close()
    assert in_use._sock is None, "a session in use stayed open after close"
    try:
        pool.acquire()
    except core.InterfaceError:
        pass
    else:
        raise AssertionError("acquire() after close() worked")
    assert pool.size == 0, pool.size
    print("ok   close() closes idle sessions and each session at its return")


def test_exports():
    assert set(("Pool", "PooledConnection", "PoolTimeoutError",
                "create_pool")) <= set(smartwire.__all__)
    print("ok   smartwire exports the pool")


if __name__ == "__main__":
    for name, fn in list(globals().items()):
        if name.startswith("test_") and callable(fn):
            fn()
    print("pool_977_test: all passed")
