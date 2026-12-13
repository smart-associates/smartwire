"""Offline: the small API items of CATALOG-AND-LOAD.md section 6.

- conn.transaction(): a context manager. It commits on success, rolls back
  on an exception and raises again. A nested call raises an error.
- cursor.callproc(name, params): CALL name(?, ...) with bound values; the
  name is checked as a possibly schema-qualified identifier.
- cursor.rownumber: the 0-based index of the next row, or None.
- cursor.statusmessage: the last command tag, for example 'INSERT 0 1'.
- connect(..., on_connect=callable): runs after the login and before
  connect() returns; if it raises, the connection closes and the error
  goes to the caller.
- pool.stats(): size, idle, in use, waits and timeouts, as one dict.

Runs the REAL Cursor and Connection code against the scripted NPS server
of transactions_146_test, and the real Pool against the scripted sessions
of pool_977_test. No appliance is necessary.
Run: python3 test/api_items_test.py
"""
import os
import re
import sys
import threading
import time
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import transactions_146_test as tx  # noqa: E402
from transactions_146_test import core  # noqa: E402
import smartwire  # noqa: E402


class CallNps(tx.FakeNps):
    """Adds CALL and EXEC: the answer is one VARCHAR row with the
    argument text, as NPS answers a procedure that returns a value."""

    def _run(self, stmt):
        s = stmt.strip()
        m = re.match(r"(?is)^(call|exec)\s+(.+?)\((.*)\)$", s)
        if m and not (self.in_tx and self.aborted):
            self._row_desc(b"P", 25)
            self._data_row(m.group(3).encode())
            self._tag("CALL")
            return True
        return tx.FakeNps._run(self, stmt)


def _conn(autocommit=True, server=None):
    srv = server or CallNps()
    return srv, tx._connection(srv, autocommit=autocommit)


def _raises(exc_class, fn, *args, **kw):
    try:
        fn(*args, **kw)
    except exc_class as exc:
        return exc
    raise AssertionError("%s did not raise %s" % (fn, exc_class.__name__))


# ---------------------------------------------------------------- transaction()

def test_transaction_commits_under_autocommit():
    srv, c = _conn(autocommit=True)
    with c.transaction() as same:
        assert same is c
        cur = c.cursor()
        cur.execute("insert into t values (1)")
        cur.execute("insert into t values (2)")
        assert srv.committed == [], "a row was committed before the end"
        assert c.in_transaction and not c.autocommit
    assert srv.committed == [1, 2], srv.committed
    assert tx._sql(srv) == ["begin", "insert into t values (1)",
                            "insert into t values (2)", "commit"], srv.sent
    assert c.autocommit is True and not c.in_transaction
    print("ok   transaction(): one BEGIN, one COMMIT, autocommit back on")


def test_transaction_rolls_back_and_raises():
    srv, c = _conn(autocommit=True)
    try:
        with c.transaction():
            c.cursor().execute("insert into t values (1)")
            raise KeyError("caller")
    except KeyError as exc:
        assert exc.args == ("caller",)
    else:
        raise AssertionError("the exception of the block was lost")
    assert srv.committed == [] and tx._sql(srv)[-1] == "rollback", srv.sent
    assert c.autocommit is True and not c.in_transaction
    # The connection is usable after the block.
    c.cursor().execute("insert into t values (3)")
    assert srv.committed == [3]
    print("ok   transaction(): an exception rolls back and raises again")


def test_transaction_server_error_rolls_back():
    srv, c = _conn(autocommit=False)
    _raises(core.ProgrammingError, _block_with_error, c)
    assert srv.committed == [] and tx._sql(srv)[-1] == "rollback", srv.sent
    assert c.autocommit is False and not c.in_transaction
    assert not c._tx_failed
    print("ok   transaction(): a server error rolls back, autocommit stays off")


def _block_with_error(c):
    with c.transaction():
        cur = c.cursor()
        cur.execute("insert into t values (1)")
        cur.execute("select 1/0")


def test_transaction_caught_error_cannot_commit():
    # The caller catches the error inside the block: the end of the block
    # must not report a commit, because NPS rolls the transaction back.
    srv, c = _conn(autocommit=True)

    def body():
        with c.transaction():
            cur = c.cursor()
            cur.execute("insert into t values (1)")
            try:
                cur.execute("select 1/0")
            except core.ProgrammingError:
                pass
    _raises(core.TransactionRolledBackError, body)
    assert srv.committed == [], srv.committed
    assert c.autocommit is True and not c.in_transaction
    print("ok   transaction(): an error caught in the block fails the commit")


def test_transaction_nested_raises():
    srv, c = _conn(autocommit=True)

    def body():
        with c.transaction():
            c.cursor().execute("insert into t values (1)")
            with c.transaction():
                c.cursor().execute("insert into t values (2)")
    exc = _raises(core.ProgrammingError, body)
    assert "nested" in str(exc), exc
    # The outer block saw the error and rolled back.
    assert srv.committed == [] and tx._sql(srv)[-1] == "rollback", srv.sent
    assert "insert into t values (2)" not in tx._sql(srv)
    print("ok   transaction(): a nested call raises; the outer block rolls back")


def test_transaction_refuses_an_open_transaction():
    # autocommit off and a statement already ran: a block would commit
    # work that is not its own. NPS has no savepoint.
    srv, c = _conn(autocommit=False)
    c.cursor().execute("insert into t values (1)")
    sent = len(srv.sent)

    def body():
        with c.transaction():
            raise AssertionError("the body ran")
    exc = _raises(core.ProgrammingError, body)
    assert "already open" in str(exc), exc
    assert len(srv.sent) == sent, srv.sent[sent:]
    assert c.in_transaction and srv.committed == []
    c.rollback()
    print("ok   transaction(): refused while a transaction is open, nothing sent")


def test_transaction_refuses_commit_inside():
    srv, c = _conn(autocommit=True)

    def body(action):
        with c.transaction():
            c.cursor().execute("insert into t values (1)")
            action()
    for action in (c.commit, c.rollback,
                   lambda: setattr(c, "autocommit", True),
                   lambda: c.cursor().execute("commit"),
                   lambda: c.cursor().execute("insert into t values (2); rollback")):
        before = len(srv.sent)
        exc = _raises(core.ProgrammingError, body, action)
        assert "transaction()" in str(exc), exc
        assert srv.committed == [], srv.committed
        assert tx._sql(srv)[before:][-1] == "rollback", srv.sent[before:]
        assert c.autocommit is True and not c.in_transaction
    print("ok   transaction(): commit(), rollback(), autocommit and COMMIT text "
          "inside the block raise")


def test_transaction_autocommit_off_keeps_mode():
    srv, c = _conn(autocommit=False)
    with c.transaction():
        c.cursor().execute("insert into t values (5)")
    assert srv.committed == [5] and c.autocommit is False
    assert not c.in_transaction
    print("ok   transaction(): autocommit off stays off, the block commits")


def test_transaction_on_closed_connection():
    srv, c = _conn()
    c._sock = None
    _raises(core.InterfaceError, lambda: c.transaction().__enter__())
    print("ok   transaction(): a closed connection raises")


# ---------------------------------------------------------------- callproc

def test_callproc_binds_values():
    srv, c = _conn()
    cur = c.cursor()
    out = cur.callproc("MY_PROC", (7, "a'b", None))
    # The driver renders a bound value as a literal with a space before it.
    sent = " ".join(srv.sent[-1].replace("(", "( ").split())
    assert sent == "CALL MY_PROC( 7, 'a''b', NULL)", srv.sent[-1]
    assert out == (7, "a'b", None) and isinstance(out, tuple), out
    assert cur.fetchall() == ([" 7, 'a''b', NULL"],), cur.fetchall()
    cur.callproc("ADMIN.MY_PROC", [1])
    assert srv.sent[-1].replace(" ", "") == "CALLADMIN.MY_PROC(1)", srv.sent[-1]
    cur.callproc('"Mixed Case"."P$1"', ())
    assert srv.sent[-1] == 'CALL "Mixed Case"."P$1"()', srv.sent[-1]
    cur.callproc("P2")
    assert srv.sent[-1] == "CALL P2()", srv.sent[-1]
    # The '?' placeholders bind also under the 'format' paramstyle.
    saved = smartwire.paramstyle
    smartwire.paramstyle = "format"
    try:
        cur.callproc("P3", ("x",))
    finally:
        smartwire.paramstyle = saved
    assert srv.sent[-1].replace(" ", "") == "CALLP3('x')", srv.sent[-1]
    print("ok   callproc(): CALL name(?, ...) with bound values, quoted names")


def test_callproc_refuses_bad_names():
    srv, c = _conn()
    cur = c.cursor()
    sent = len(srv.sent)
    for bad in ("", "p; DROP TABLE t", "p()", "a.b.c", "a..b", ".p", "p.",
                '"un"closed', "p q", "p--x", None, 5, '"a""', "1p"):
        _raises(core.ProgrammingError, cur.callproc, bad, ())
    for bad_params in ({"a": 1}, "abc", 5):
        _raises(core.ProgrammingError, cur.callproc, "P", bad_params)
    assert len(srv.sent) == sent, srv.sent[sent:]
    print("ok   callproc(): a bad name or parameter list is refused, nothing sent")


# ---------------------------------------------------------------- rownumber and statusmessage

def test_rownumber():
    srv, c = _conn()
    cur = c.cursor()
    assert cur.rownumber is None
    cur.execute("select 5")
    assert cur.rownumber == 0, cur.rownumber
    assert cur.fetchone() == [5]
    assert cur.rownumber == 1, cur.rownumber
    assert cur.fetchone() is None and cur.rownumber == 1
    cur.execute("insert into t values (1)")
    assert cur.rownumber is None, cur.rownumber
    cur.execute("select 6")
    assert cur.fetchall() == ([6],) and cur.rownumber == 1
    cur.execute("select 7")
    assert cur.fetchmany(5) == ([7],) and cur.rownumber == 1
    print("ok   rownumber: None, 0, then the index of the next row")


def test_rownumber_nextset():
    srv = tx.FakeNps()
    c = tx._connection(srv)
    cur = c.cursor()
    cur.execute("select 1; select 2")
    cur.fetchone()
    assert cur.rownumber == 1
    assert cur.nextset()
    assert cur.rownumber == 0, cur.rownumber
    cur.fetchone()
    assert cur.rownumber == 1
    print("ok   rownumber: nextset() starts at 0 again")


def test_statusmessage():
    srv, c = _conn()
    cur = c.cursor()
    assert cur.statusmessage is None
    cur.execute("insert into t values (1)")
    assert cur.statusmessage == "INSERT 0 1", cur.statusmessage
    cur.execute("select 5")
    cur.fetchall()
    assert cur.statusmessage == "SELECT 1", cur.statusmessage
    # autocommit off: the driver's BEGIN must not show.
    srv2, c2 = _conn(autocommit=False)
    cur2 = c2.cursor()
    cur2.execute("insert into t values (2)")
    assert cur2.statusmessage == "INSERT 0 1", cur2.statusmessage
    try:
        cur2.execute("select 1/0")
    except core.ProgrammingError:
        pass
    assert cur2.statusmessage is None, cur2.statusmessage
    print("ok   statusmessage: the last command tag, None after an error")


# ---------------------------------------------------------------- on_connect

class _FakeConnection(object):
    instances = []

    def __init__(self, *args, **kwargs):
        self.closed = False
        self.kwargs = kwargs
        self.in_transaction = False
        self._tx_failed = False
        _FakeConnection.instances.append(self)

    def close(self):
        self.closed = True


def test_on_connect():
    seen = []
    with mock.patch("smartwire.Connection", _FakeConnection):
        conn = smartwire.connect(user="u", on_connect=seen.append)
        assert seen == [conn] and not conn.closed
        assert "on_connect" not in conn.kwargs

        def boom(c):
            raise ValueError("setup failed")
        _FakeConnection.instances = []
        exc = _raises(ValueError, smartwire.connect, user="u", on_connect=boom)
        assert exc.args == ("setup failed",)
        assert _FakeConnection.instances[0].closed

        _FakeConnection.instances = []
        exc = _raises(core.ProgrammingError, smartwire.connect, user="u",
                      on_connect="not callable")
        assert _FakeConnection.instances == [], "a connection was opened"

        def leaves_tx(c):
            c.in_transaction = True
        _FakeConnection.instances = []
        exc = _raises(core.ProgrammingError, smartwire.connect, user="u",
                      on_connect=leaves_tx)
        assert "transaction" in str(exc), exc
        assert _FakeConnection.instances[0].closed
    print("ok   on_connect: runs before connect() returns; an error closes "
          "the connection")


# ---------------------------------------------------------------- Pool.stats()

def test_pool_stats():
    from pool_977_test import _pool
    pool = _pool(max_size=2)
    s = pool.stats()
    assert s == {"size": 0, "idle": 0, "in_use": 0, "min_size": 0,
                 "max_size": 2, "waits": 0, "timeouts": 0, "discarded": 0,
                 "closed": False}, s
    a = pool.acquire()
    b = pool.acquire()
    _raises(smartwire.PoolTimeoutError, pool.acquire, timeout=0.1)
    s = pool.stats()
    assert (s["size"], s["idle"], s["in_use"], s["waits"], s["timeouts"]) == \
        (2, 0, 2, 1, 1), s
    got = []
    t = threading.Thread(target=lambda: got.append(pool.acquire(timeout=5)))
    t.start()
    time.sleep(0.2)
    a.close()
    t.join(5)
    s = pool.stats()
    assert (s["size"], s["idle"], s["in_use"], s["waits"], s["timeouts"]) == \
        (2, 0, 2, 2, 1), s
    got[0].close()
    b.close()
    s = pool.stats()
    assert (s["idle"], s["in_use"]) == (2, 0), s
    pool.close()
    assert pool.stats()["closed"] is True
    print("ok   Pool.stats(): size, idle, in use, waits and timeouts")


if __name__ == "__main__":
    tests = [v for k, v in sorted(globals().items())
             if k.startswith("test_") and callable(v)]
    failed = 0
    for t in tests:
        try:
            t()
        except Exception as exc:  # report every test, then fail
            failed += 1
            print("FAIL %s: %s: %s" % (t.__name__, type(exc).__name__, exc))
    if failed:
        print("%d of %d API item tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d API item tests passed" % len(tests))
