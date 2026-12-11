"""Offline: the smartwire:// dialect drives real transactions (issue #157).

#157 inherits #146 of smartwire-python: after the first commit of a pooled
connection, rollback undid nothing. The driver fix (#146, #154) makes the
driver follow the server's command tags. This test checks the dialect side
of the contract:

- set_isolation_level() sends no "BEGIN" text. A stray BEGIN on connect or
  on pool return opened a transaction that the next user inherited.
- do_begin() keeps AUTOCOMMIT. It set autocommit=False on every begin, so
  execution_options(isolation_level="AUTOCOMMIT") was undone and the pool
  return rolled the work back.
- create_engine(isolation_level=...) is used, not dropped.
- get_isolation_level() reads the connection: AUTOCOMMIT or SERIALIZABLE
  (NPS runs every transaction as SERIALIZABLE).
- The #154 errors are not disconnects, so the pool keeps the connection.

FakeNpsConnection copies the transaction rules of the #146 driver
(autocommit setter, BEGIN before the first statement, commit() and
rollback() that send nothing without a transaction, failed transactions).
The live test transactions_157_live.py runs the real driver on NPS.
Run: python3 test/transactions_157_test.py
"""
import os
import re
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python",
                                "driver-src"))
warnings.simplefilter("ignore")

import sqlalchemy as sa  # noqa: E402
from sqlalchemy import exc as sa_exc  # noqa: E402
from sqlalchemy.dialects import registry  # noqa: E402
from sqlalchemy.orm import Session  # noqa: E402

import smartwire  # noqa: E402
from smartwire import core  # noqa: E402

registry.register("smartwire", "smartwire_sqlalchemy.smartwire",
                  "NetezzaDialect_smartwire")
SA2 = sa.__version__.startswith("2.")


class FakeServer:
    """The rows that other sessions can see."""

    def __init__(self):
        self.committed = []
        self.connections = []


class FakeCursor:
    def __init__(self, conn):
        self.c = conn
        self.description = None
        self.rowcount = -1
        self._rows = []
        self.notices = []

    def execute(self, sql, args=None):
        c = self.c
        if c.failed:
            # The #146/#154 driver: COMMIT as SQL text acts as commit(),
            # which rolls back and raises; only ROLLBACK passes.
            keyword = core._first_keyword(sql)
            if keyword == "COMMIT":
                c.commit()
            if keyword != "ROLLBACK":
                raise core.TransactionAbortedError(core._ABORTED_TEXT)
        if not c.in_transaction and not c.autocommit:
            c._send("begin", auto=True)
        self._rows, self.description = c._send(sql), None
        if self._rows is not None:
            name = "VERSION" if "version()" in sql.lower() else "col"
            self.description = [(name, 23, None, None, None, None, None)]
        else:
            self._rows = []

    def executemany(self, sql, seq):
        for args in seq:
            self.execute(sql, args)

    def fetchone(self):
        return self._rows.pop(0) if self._rows else None

    def fetchall(self):
        rows, self._rows = self._rows, []
        return rows

    def fetchmany(self, n=None):
        return self.fetchall()

    def close(self):
        pass


class FakeNpsConnection:
    """The transaction rules of the #146/#154 driver, on a fake server."""

    def __init__(self, server):
        self.server = server
        self.sent = []
        self.in_transaction = False
        self.failed = False
        self._autocommit = True
        self.pending = []
        server.connections.append(self)

    @property
    def autocommit(self):
        return self._autocommit

    @autocommit.setter
    def autocommit(self, value):
        value = bool(value)
        if value and not self._autocommit and self.in_transaction:
            self.commit()
        self._autocommit = value

    def cursor(self):
        return FakeCursor(self)

    def commit(self):
        if not self.in_transaction:
            return
        if self.failed:
            self._send("rollback")
            raise core.TransactionRolledBackError("rolled back, not committed")
        self._send("commit")

    def rollback(self):
        if not self.in_transaction:
            return
        self._send("rollback")

    def close(self):
        self.in_transaction = False
        self.pending = []

    def _send(self, sql, auto=False):
        """Run one statement. Returns rows for a query, else None.
        auto: the BEGIN that the driver itself sends."""
        self.sent.append("<driver begin>" if auto else sql)
        s = sql.strip().lower()
        if s == "begin":
            self.in_transaction, self.failed = True, False
            return None
        if s in ("commit", "rollback"):
            if s == "commit":
                self.server.committed += self.pending
            self.pending = []
            self.in_transaction, self.failed = False, False
            return None
        if s == "select 1/0":
            if self.in_transaction:
                self.failed = True
            raise core.ProgrammingError("Divide by 0")
        m = re.match(r"insert into t values \((\d+)\)", s)
        if m:
            (self.pending if self.in_transaction
             else self.server.committed).append(int(m.group(1)))
            return None
        if s == "select version() as version":   # #1019: the catalog file
            return [("Release 11.2.1.0 [Build 1]",)]
        if s == "select identifier_case":
            return [("UPPERCASE",)]
        if s == "select current_schema":
            return [("ADMIN",)]
        if s.startswith("select"):
            return [(42,)]
        raise core.ProgrammingError("syntax error: %s" % sql)


def _engine(server, **kw):
    if not SA2:
        kw.setdefault("future", True)
    return sa.create_engine("smartwire://u:p@h:5480/db",
                            creator=lambda: FakeNpsConnection(server),
                            pool_size=1, max_overflow=0, **kw)


def _raw(conn):
    fairy = conn.connection
    return getattr(fairy, "dbapi_connection", None) or fairy.connection


def _begins(server):
    """BEGIN text from the dialect or the caller (not the driver's own)."""
    return [s for c in server.connections for s in c.sent
            if s.strip().lower() == "begin"]


def test_connect_sends_no_begin_and_leaves_no_transaction():
    srv = FakeServer()
    eng = _engine(srv)
    with eng.connect() as c:
        raw = _raw(c)
        assert raw.in_transaction is False, "a transaction is open on checkout"
        assert raw.autocommit is False, "autocommit on a READ COMMITTED engine"
    assert _begins(srv) == [], "BEGIN text sent: %r" % srv.connections[0].sent
    print("ok   connect sends no BEGIN and leaves no open transaction")


def test_three_transactions_on_one_pooled_connection():
    srv = FakeServer()
    eng = _engine(srv)
    for v, act in [(1, "commit"), (2, "rollback"), (3, "commit")]:
        with eng.connect() as c:
            c.exec_driver_sql("INSERT INTO t VALUES (%d)" % v)
            getattr(c, act)()
    assert srv.committed == [1, 3], srv.committed
    assert len(srv.connections) == 1, "pool opened %d connections" % len(
        srv.connections)
    print("ok   three transactions on one pooled connection: commit, "
          "rollback, commit")


def test_engine_begin_rolls_back_on_error():
    srv = FakeServer()
    eng = _engine(srv)
    with eng.begin() as c:
        c.exec_driver_sql("INSERT INTO t VALUES (1)")
    try:
        with eng.begin() as c:
            c.exec_driver_sql("INSERT INTO t VALUES (2)")
            raise RuntimeError("boom")
    except RuntimeError:
        pass
    try:
        with eng.begin() as c:
            c.exec_driver_sql("INSERT INTO t VALUES (3)")
            c.exec_driver_sql("SELECT 1/0")
    except sa_exc.ProgrammingError:
        pass
    else:
        raise AssertionError("engine.begin() with an error did not raise")
    assert srv.committed == [1], srv.committed
    print("ok   engine.begin(): commit, rollback on raise, rollback on error")


def test_session_commit_and_rollback():
    srv = FakeServer()
    eng = _engine(srv)
    s = Session(eng)
    s.execute(sa.text("INSERT INTO t VALUES (3)"))
    s.commit()
    s.execute(sa.text("INSERT INTO t VALUES (4)"))
    s.rollback()
    s.execute(sa.text("INSERT INTO t VALUES (5)"))
    try:
        s.execute(sa.text("SELECT 1/0"))
    except sa_exc.ProgrammingError:
        pass
    try:
        s.commit()
    except sa_exc.DBAPIError:
        pass
    else:
        raise AssertionError("Session.commit() of a failed transaction "
                             "raised nothing")
    s.rollback()
    s.close()
    assert srv.committed == [3], srv.committed
    print("ok   Session: commit, rollback, failed commit raises")


def test_autocommit_execution_option_commits_each_statement():
    srv = FakeServer()
    eng = _engine(srv)
    with eng.connect() as c:
        ac = c.execution_options(isolation_level="AUTOCOMMIT")
        assert ac.get_isolation_level() == "AUTOCOMMIT", \
            ac.get_isolation_level()
        ac.exec_driver_sql("INSERT INTO t VALUES (7)")
        assert srv.committed == [7], "AUTOCOMMIT insert not committed: %r" % (
            srv.committed,)
    with eng.connect() as c:
        raw = _raw(c)
        assert raw.autocommit is False, "AUTOCOMMIT leaked into the pool"
        assert raw.in_transaction is False, "pool return opened a transaction"
        c.exec_driver_sql("INSERT INTO t VALUES (8)")
        c.rollback()
    assert srv.committed == [7], srv.committed
    assert _begins(srv) == [], _begins(srv)
    print("ok   AUTOCOMMIT execution option commits; the pool resets it")


def test_autocommit_twice_across_pool_return():
    """Coordinator finding (#146 review): reset_isolation_level on pool
    return sent BEGIN, so the next AUTOCOMMIT user wrote inside that open
    transaction, and the next pool return rolled it back."""
    srv = FakeServer()
    eng = _engine(srv)
    for v in (60, 61):
        with eng.connect() as c:
            ac = c.execution_options(isolation_level="AUTOCOMMIT")
            ac.exec_driver_sql("INSERT INTO t VALUES (%d)" % v)
    with eng.connect() as c:
        c.execution_options(isolation_level="AUTOCOMMIT").exec_driver_sql(
            "INSERT INTO t VALUES (62)")
    assert srv.committed == [60, 61, 62], srv.committed
    assert len(srv.connections) == 1, len(srv.connections)
    assert _begins(srv) == [], _begins(srv)
    print("ok   AUTOCOMMIT, pool return, AUTOCOMMIT again: every write stays")


def test_create_engine_autocommit_is_used():
    srv = FakeServer()
    eng = _engine(srv, isolation_level="AUTOCOMMIT")
    with eng.connect() as c:
        assert _raw(c).autocommit is True, "isolation_level=AUTOCOMMIT dropped"
        c.exec_driver_sql("INSERT INTO t VALUES (9)")
    assert srv.committed == [9], srv.committed
    assert eng.dialect.get_isolation_level(_raw_conn(eng)) == "AUTOCOMMIT"
    print("ok   create_engine(isolation_level='AUTOCOMMIT') is used")


def _raw_conn(eng):
    with eng.connect() as c:
        return _raw(c)


def test_isolation_levels():
    srv = FakeServer()
    eng = _engine(srv)
    d = eng.dialect
    raw = FakeNpsConnection(srv)
    d.set_isolation_level(raw, "AUTOCOMMIT")
    assert raw.autocommit is True and d.get_isolation_level(raw) == "AUTOCOMMIT"
    d.set_isolation_level(raw, "READ_COMMITTED")
    assert raw.autocommit is False
    assert d.get_isolation_level(raw) == "SERIALIZABLE", \
        d.get_isolation_level(raw)
    assert raw.sent == [], raw.sent
    try:
        d.set_isolation_level(raw, "CHAOS")
    except sa_exc.ArgumentError:
        pass
    else:
        raise AssertionError("an unknown isolation level was accepted")
    assert "AUTOCOMMIT" in d.get_isolation_level_values(raw)
    print("ok   isolation levels: AUTOCOMMIT, SERIALIZABLE, refuse unknown")


def test_pool_return_after_failed_transaction():
    srv = FakeServer()
    eng = _engine(srv)
    with eng.connect() as c:
        first = _raw(c)
        c.exec_driver_sql("INSERT INTO t VALUES (1)")
        try:
            c.exec_driver_sql("SELECT 1/0")
        except sa_exc.ProgrammingError:
            pass
        try:
            c.exec_driver_sql("SELECT 2")
        except sa_exc.DBAPIError as e:
            assert not e.connection_invalidated, "the pool invalidated it"
        else:
            raise AssertionError("statement in a failed transaction passed")
    with eng.connect() as c:
        assert _raw(c) is first, "the pool did not keep the connection"
        assert c.exec_driver_sql("SELECT 42").scalar() == 42
    assert srv.committed == [], srv.committed
    print("ok   pool return after a failed transaction: rolled back, kept")


def test_sql_commit_of_failed_transaction_rolls_back():
    srv = FakeServer()
    eng = _engine(srv)
    with eng.connect() as c:
        c.exec_driver_sql("INSERT INTO t VALUES (1)")
        try:
            c.exec_driver_sql("SELECT 1/0")
        except sa_exc.ProgrammingError:
            pass
        try:
            c.exec_driver_sql("COMMIT")
        except sa_exc.DBAPIError as e:
            assert isinstance(e.orig, core.TransactionRolledBackError), e.orig
        else:
            raise AssertionError("SQL COMMIT of a failed transaction passed")
    assert srv.committed == [], srv.committed
    print("ok   SQL-text COMMIT of a failed transaction rolls back, raises")


def test_legacy_14_autocommit_and_begin():
    if SA2:
        print("skip legacy 1.4 engine test on SQLAlchemy 2")
        return
    srv = FakeServer()
    eng = _engine(srv, future=False)
    with eng.connect() as c:
        c.execute(sa.text("INSERT INTO t VALUES (1)"))  # SA autocommit
        tx = c.begin()
        c.execute(sa.text("INSERT INTO t VALUES (2)"))
        tx.rollback()
        tx = c.begin()
        c.execute(sa.text("INSERT INTO t VALUES (3)"))
        tx.commit()
    assert srv.committed == [1, 3], srv.committed
    print("ok   1.4 legacy engine: autocommit DML, begin/rollback/commit")


def test_transaction_errors_are_not_disconnects():
    d = _engine(FakeServer()).dialect
    for e in (core.TransactionAbortedError("x"),
              core.TransactionRolledBackError("x")):
        assert d.is_disconnect(e, None, None) is False, type(e).__name__
    print("ok   TransactionAbortedError and TransactionRolledBackError are "
          "not disconnects")


if __name__ == "__main__":
    print("sqlalchemy", sa.__version__, "smartwire", smartwire.__version__)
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
        print("%d of %d dialect transaction tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d dialect transaction tests passed" % len(tests))
