"""Offline: the dialect on the REAL smartwire-python driver (#157, #186).

transactions_157_test.py checks the dialect against a copy of the driver
rules. This test runs the real Connection, Cursor, commit() and
rollback() of ../../smartwire-python/driver-src under the dialect, against
a scripted NPS server on the wire level (the frames of
smartwire-python/test/transactions_146_test.py and nextset_154_test.py):
P, T, D, C per statement, E for an error, *ABORT STATE* in a failed
transaction, and a ReadyForQuery with an empty body.
#186: a session that the server closes gives ConnectionClosedError, and
the pool must drop that connection.
Run: python3 test/transactions_157_driver_test.py
"""
import logging
import os
import re
import struct
import sys
import warnings
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python",
                                "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
warnings.simplefilter("ignore")

import sqlalchemy as sa  # noqa: E402
from sqlalchemy import exc as sa_exc  # noqa: E402
from sqlalchemy.dialects import registry  # noqa: E402

import smartwire  # noqa: E402
from smartwire import core  # noqa: E402

registry.register("smartwire", "smartwire_sqlalchemy.smartwire",
                  "NetezzaDialect_smartwire")
SA2 = sa.__version__.startswith("2.")
INT4, VARCHAR = 23, 1043
# What the dialect asks on the first connect.
CANNED = {"select version()": "'Release 11.2.1.0 [Build 1]'",
          "select current_schema": "'ADMIN'",
          "select identifier_case": "'UPPERCASE'"}


class Store:
    """What every session can see: the committed rows."""

    def __init__(self):
        self.committed = []
        self.sessions = []


class FakeNps:
    """One scripted NPS session (the measured frames, see the docstring)."""

    def __init__(self, store):
        self.store = store
        self.pending = []
        self.in_tx = False
        self.aborted = False
        self.dead = False
        self.sent = []
        self.out = bytearray(4)  # length word of the login ReadyForQuery
        store.sessions.append(self)

    # -- frames --------------------------------------------------------
    def _frame(self, code, body=None):
        self.out += code + b"\x00\x00\x00\x00"
        if body is not None:
            self.out += struct.pack("!i", len(body)) + body

    def _tag(self, tag):
        self._frame(b"C", tag.encode() + b"\x00")

    # -- the socket ----------------------------------------------------
    def write(self, buf):
        buf = bytes(buf)
        if buf == core.TERMINATE_MSG or self.dead:
            return len(buf)
        assert buf[:1] == b"P", buf
        sql = buf[5:].rstrip(b"\x00").decode()
        self.sent.append(sql)
        for stmt in [s.strip() for s in sql.split(";") if s.strip()]:
            if not self._run(stmt):
                break  # measured: an error ends the statement list
        self.out += b"Z\x00\x00\x00\x00\x00\x00\x00\x00"
        return len(buf)

    def flush(self):
        pass

    def close(self):
        pass

    def read(self, n):
        if self.dead:
            return b""  # the server closed the socket (DROP SESSION)
        assert len(self.out) >= n, "driver reads past the server answer"
        data = bytes(self.out[:n])
        del self.out[:n]
        return data

    # -- statements ----------------------------------------------------
    def _select(self, s):
        m = re.match(r"select (.*)$", s, re.I)
        cols, values = [], []
        for item in m.group(1).split(","):
            mm = re.match(r"\s*(\d+|'[^']*')\s*$", item)
            lit = mm.group(1)
            if lit.startswith("'"):
                cols.append(("?COLUMN?", VARCHAR))
                values.append(lit[1:-1].encode())
            else:
                cols.append(("?COLUMN?", INT4))
                values.append(lit.encode())
        self._frame(b"P", b"\x00")
        body = struct.pack("!h", len(cols))
        for name, oid in cols:
            body += name.encode() + b"\x00" + struct.pack("!ihic", oid, -1,
                                                          -1, b"\x00")
        self._frame(b"T", body)
        row = b"\xff" * ((len(cols) + 7) // 8)
        for v in values:
            row += struct.pack("!i", len(v) + 4) + v
        self._frame(b"D", row)
        self._tag("SELECT")
        return True

    def _run(self, s):
        low = s.lower()
        if low == "begin":
            self.in_tx = True
            self._tag("BEGIN")
            return True
        if low in ("commit", "rollback"):
            if low == "commit" and not self.aborted:
                self.store.committed += self.pending
            self.in_tx, self.aborted, self.pending = False, False, []
            self._tag(low.upper())
            return True
        if self.in_tx and self.aborted:
            self._tag("*ABORT STATE*")
            return True
        if low == "select 1/0":
            self._frame(b"E", b"ERROR:  Divide by 0\n\x00")
            if self.in_tx:
                self.aborted = True
            return False
        m = re.match(r"insert into t values \((\d+)\)$", low)
        if m:
            (self.pending if self.in_tx else self.store.committed).append(
                int(m.group(1)))
            self._tag("INSERT 0 1")
            return True
        return self._select("select " + CANNED.get(low, s[len("select "):]))


def _connection(store):
    """A real core.Connection after the login, on a FakeNps session."""
    srv = FakeNps(store)
    conn = object.__new__(core.Connection)
    conn._usock = mock.MagicMock()
    conn._sock = core._ExactFile(srv)  # the real short-read check
    conn._read = conn._sock.read
    conn._write = srv.write
    conn._flush = srv.flush
    conn.log = logging.getLogger("transactions-157-driver-test")
    conn.log.setLevel(logging.CRITICAL)
    conn.error = None
    conn._extab_load_error = None
    conn._client_encoding = "utf8"
    conn._commands_with_count = (b"INSERT", b"DELETE", b"UPDATE")
    conn._caches = {}
    conn.commandNumber = 0
    conn.status = core.CONN_EXECUTING
    conn.pg_types = {
        INT4: (core.FC_BINARY, core.int_in),
        VARCHAR: (core.FC_BINARY,
                  lambda d, o, n: d[o:o + n].decode("utf8")),
    }
    conn._cursor = core.Cursor(conn)
    conn.in_transaction = False
    conn.autocommit = True  # the driver default
    conn.fake = srv
    return conn


def _engine(store, **kw):
    if not SA2:
        kw.setdefault("future", True)
    return sa.create_engine("smartwire://u:p@h:5480/db",
                            creator=lambda: _connection(store),
                            pool_size=1, max_overflow=0, **kw)


def _raw(conn):
    fairy = conn.connection
    return getattr(fairy, "dbapi_connection", None) or fairy.connection


def test_engine_begin_commit_and_rollback():
    st = Store()
    eng = _engine(st)
    with eng.begin() as c:
        c.exec_driver_sql("INSERT INTO t VALUES (1)")
    try:
        with eng.begin() as c:
            c.exec_driver_sql("INSERT INTO t VALUES (2)")
            raise RuntimeError("boom")
    except RuntimeError:
        pass
    with eng.begin() as c:
        c.exec_driver_sql("INSERT INTO t VALUES (3)")
    assert st.committed == [1, 3], st.committed
    assert len(st.sessions) == 1, len(st.sessions)
    sent = [s.lower() for s in st.sessions[0].sent]
    assert sent.count("begin") == 4, sent  # initialize + 3
    print("ok   engine.begin: commit, rollback, commit on one pooled "
          "connection")


def test_failed_transaction_then_pool_return():
    st = Store()
    eng = _engine(st)
    with eng.connect() as c:
        first = _raw(c)
        c.exec_driver_sql("INSERT INTO t VALUES (1)")
        try:
            c.exec_driver_sql("SELECT 1/0")
        except sa_exc.ProgrammingError:
            pass
        try:
            c.exec_driver_sql("INSERT INTO t VALUES (2)")
        except sa_exc.DBAPIError as e:
            assert isinstance(e.orig, core.TransactionAbortedError), e.orig
            assert not e.connection_invalidated, "pool invalidated it"
        else:
            raise AssertionError("statement in a failed transaction passed")
    with eng.connect() as c:
        assert _raw(c) is first, "the pool did not keep the connection"
        assert not first._tx_failed and not first.in_transaction
        assert c.exec_driver_sql("SELECT 42").scalar() == 42
        c.exec_driver_sql("INSERT INTO t VALUES (3)")
        c.commit()
    assert st.committed == [3], st.committed
    print("ok   failed transaction, pool return: rolled back and kept")


def test_engine_begin_with_error_raises():
    st = Store()
    eng = _engine(st)
    try:
        with eng.begin() as c:
            c.exec_driver_sql("INSERT INTO t VALUES (1)")
            try:
                c.exec_driver_sql("SELECT 1/0")
            except sa_exc.ProgrammingError:
                pass
    except sa_exc.DBAPIError as e:
        assert isinstance(e.orig, core.TransactionRolledBackError), e.orig
    else:
        raise AssertionError("commit of a failed transaction raised nothing")
    assert st.committed == [], st.committed
    print("ok   engine.begin with a caught error: commit raises, no rows")


def test_autocommit_execution_option():
    st = Store()
    eng = _engine(st)
    for v in (1, 2):
        with eng.connect() as c:
            c.execution_options(isolation_level="AUTOCOMMIT") \
                .exec_driver_sql("INSERT INTO t VALUES (%d)" % v)
            assert st.committed[-1] == v, st.committed
    with eng.connect() as c:
        raw = _raw(c)
        assert not raw.autocommit and not raw.in_transaction
        c.exec_driver_sql("INSERT INTO t VALUES (3)")
        c.rollback()
    assert st.committed == [1, 2], st.committed
    sent = [s.lower() for s in st.sessions[0].sent]
    assert sent.count("begin") == 2, sent  # initialize + INSERT 3 only
    print("ok   AUTOCOMMIT option twice across pool returns, then a rollback")


def test_create_engine_autocommit():
    st = Store()
    eng = _engine(st, isolation_level="AUTOCOMMIT")
    with eng.connect() as c:
        c.exec_driver_sql("INSERT INTO t VALUES (9)")
        assert c.get_isolation_level() == "AUTOCOMMIT"
    assert st.committed == [9], st.committed
    assert not any(s.lower() == "begin" for s in st.sessions[0].sent), \
        st.sessions[0].sent
    print("ok   create_engine(isolation_level='AUTOCOMMIT'): no BEGIN, "
          "committed")


def test_closed_session_is_a_disconnect():
    """#186: the server closes the session (DROP SESSION). The error is a
    disconnect: SQLAlchemy invalidates the connection, and the next
    checkout gets a new one."""
    st = Store()
    eng = _engine(st)
    with eng.connect() as c:
        first = _raw(c)
        c.exec_driver_sql("SELECT 1")
        c.commit()
    first.fake.dead = True
    with eng.connect() as c:
        try:
            c.exec_driver_sql("SELECT 1")
        except sa_exc.DBAPIError as e:
            assert isinstance(e.orig, core.ConnectionClosedError), e.orig
            assert e.connection_invalidated, "dead connection not invalidated"
        else:
            raise AssertionError("a closed session raised nothing")
    with eng.connect() as c:
        assert _raw(c) is not first, "the pool gave out the dead connection"
        assert c.exec_driver_sql("SELECT 7").scalar() == 7
    print("ok   #186: a closed session invalidates; the pool reconnects")


def test_is_disconnect_classes():
    d = _engine(Store()).dialect
    yes = [core.ConnectionClosedError(),
           core.ConnectionClosedError("server closed the connection "
                                      "(wanted 1 bytes, got 0)"),
           core.InterfaceError("communication error", OSError()),
           core.InterfaceError("malformed server message: x")]
    no = [core.TransactionAbortedError(core._ABORTED_TEXT),
          core.TransactionRolledBackError("rolled back"),
          core.ProgrammingError("Divide by 0"),
          core.InterfaceError("Cursor closed"),
          core.InterfaceError("parameter nan is not a finite number")]
    for e in yes:
        assert d.is_disconnect(e, None, None) is True, repr(e)
    for e in no:
        assert d.is_disconnect(e, None, None) is False, repr(e)
    print("ok   #186: is_disconnect true for closed connections only")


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
        print("%d of %d dialect-driver tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d dialect-driver tests passed" % len(tests))
