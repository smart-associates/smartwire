"""Offline: transactions follow the server (issue #146).

#146: with autocommit=False only the first transaction was real. NPS sends
ReadyForQuery with an empty body, so the driver read "in transaction" after
every statement, never sent BEGIN again, and rollback() undid nothing.
#154: after an error inside a transaction, NPS ignores later statements
(tag *ABORT STATE*) and COMMIT rolls back. The driver reported success.

Runs the REAL Cursor.execute, Connection.execute, commit and rollback
against a scripted NPS server on the wire level (simple-query frames,
command tags, notices, errors, empty ReadyForQuery). No appliance is
necessary. Run: python3 test/transactions_146_test.py
"""
import logging
import os
import re
import struct
import sys
import warnings
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402

ABORTED_NOTICE = ("current transaction is aborted, queries ignored until "
                  "end of transaction block")


class FakeNps:
    """A scripted NPS session: the behaviour measured on NPS 7.2 and 11.2.

    - BEGIN opens a transaction (tag BEGIN); a nested BEGIN gives a notice.
    - After an error in a transaction, every statement except COMMIT and
      ROLLBACK gets the tag *ABORT STATE* and a notice, and does nothing.
    - COMMIT of an aborted transaction answers COMMIT but rolls back.
    - GROOM inside a transaction is refused (error).
    - ReadyForQuery has an empty body.
    """

    def __init__(self):
        self.committed = []      # rows that another session can see
        self.pending = []        # rows of the open transaction
        self.ddl_committed = set()
        self.ddl_pending = set()
        self.in_tx = False
        self.aborted = False
        self.sent = []           # every SQL text the driver sent
        # The length word (0) of the ReadyForQuery of the login: the driver
        # reads it at the start of the next statement.
        self.out = bytearray(4)

    # -- frames --------------------------------------------------------
    def _frame(self, code, body=None):
        self.out += code + b"\x00\x00\x00\x00"
        if body is not None:
            self.out += struct.pack("!i", len(body)) + body

    def _tag(self, tag):
        self._frame(b"C", tag.encode() + b"\x00")

    def _notice(self, text):
        self._frame(b"N", ("NOTICE:  " + text + "\n\x00").encode())

    def _error(self, text):
        self._frame(b"E", ("ERROR:  " + text + "\n\x00").encode())

    # -- driver side ---------------------------------------------------
    def write(self, buf):
        buf = bytes(buf)
        if buf == core.TERMINATE_MSG:
            return
        assert buf[:1] == b"P", buf
        sql = buf[5:].rstrip(b"\x00").decode()
        self.sent.append(sql)
        for stmt in [s.strip() for s in sql.split(";")]:
            if stmt and not self._run(stmt):
                break
        # 'Z', 4 bytes, and a length word of 0: no transaction-status byte.
        self.out += b"Z\x00\x00\x00\x00\x00\x00\x00\x00"

    def flush(self):
        pass

    def read(self, n):
        assert len(self.out) >= n, "driver reads past the server answer"
        data = bytes(self.out[:n])
        del self.out[:n]
        return data

    # -- statements ----------------------------------------------------
    def _run(self, stmt):
        """Run one statement. False: an error ends the statement list."""
        s = re.sub(r"^(\s|--[^\n]*\n|/\*.*?\*/)*", "", stmt, flags=re.S)
        s = s.lower()
        head = s.split()[0]
        if head == "begin":
            if self.in_tx:
                self._notice("already a transaction in progress")
            self.in_tx = True
            self._tag("BEGIN")
            return True
        if head == "commit":
            if self.in_tx and not self.aborted:
                self.committed += self.pending
                self.ddl_committed |= self.ddl_pending
            elif not self.in_tx:
                self._notice("there is no transaction in progress")
            self._end()
            self._tag("COMMIT")
            return True
        if head == "rollback":
            if not self.in_tx:
                self._notice("there is no transaction in progress")
            self._end()
            self._tag("ROLLBACK")
            return True
        if self.in_tx and self.aborted:
            self._notice(ABORTED_NOTICE)
            self._tag("*ABORT STATE*")
            return True
        if s == "select 1/0":
            return self._fail("Divide by 0")
        if head == "groom":
            if self.in_tx:
                return self._fail("GROOM TABLE: not allowed in a transaction "
                                  "block")
            self._tag("GROOM VERSIONS")
            return True
        m = re.match(r"insert into t values \(\s*(-?\d+)\)$", s)
        if m:
            (self.pending if self.in_tx else self.committed).append(
                int(m.group(1)))
            self._tag("INSERT 0 1")
            return True
        m = re.match(r"create table (\w+)", s)
        if m:
            (self.ddl_pending if self.in_tx else self.ddl_committed).add(
                m.group(1))
            self._tag("CREATE TABLE")
            return True
        if head in ("select", "set", "show"):
            self._tag(head.upper())
            return True
        return self._fail("syntax error near '%s'" % head)

    def _fail(self, text):
        self._error(text)
        if self.in_tx:
            self.aborted = True
        return False

    def _end(self):
        self.in_tx = False
        self.aborted = False
        self.pending = []
        self.ddl_pending = set()


def _connection(server, autocommit=True):
    conn = object.__new__(core.Connection)
    conn._read = server.read
    conn._write = server.write
    conn._flush = server.flush
    conn._usock = mock.MagicMock()
    conn._sock = mock.MagicMock()
    conn.log = logging.getLogger("transactions-146-test")
    conn.log.setLevel(logging.CRITICAL)
    conn.error = None
    conn._extab_load_error = None
    conn._client_encoding = "utf8"
    conn._commands_with_count = (b"INSERT", b"DELETE", b"UPDATE")
    conn._caches = {}
    conn.commandNumber = 0
    conn.status = core.CONN_EXECUTING
    conn._cursor = core.Cursor(conn)
    # What Connection.__init__ does after the login.
    conn.in_transaction = False
    conn.autocommit = autocommit
    return conn


def _sql(server):
    return [s.lower() for s in server.sent]


def test_second_and_third_transaction_are_real():
    """#146: after commit() the NEXT statement opens a new transaction."""
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    c.commit()
    assert not c.in_transaction, "in_transaction after commit()"
    cur.execute("INSERT INTO t VALUES (2)")
    assert c.in_transaction
    c.rollback()
    assert not c.in_transaction, "in_transaction after rollback()"
    cur.execute("INSERT INTO t VALUES (3)")
    c.rollback()
    cur.execute("INSERT INTO t VALUES (4)")
    c.commit()
    assert srv.committed == [1, 4], srv.committed
    assert _sql(srv) == ["begin", "insert into t values (1)", "commit",
                         "begin", "insert into t values (2)", "rollback",
                         "begin", "insert into t values (3)", "rollback",
                         "begin", "insert into t values (4)", "commit"], srv.sent
    print("ok   #146 second, third and fourth transaction: BEGIN each time; "
          "committed", srv.committed)


def test_parameters_inside_transaction():
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (?)", (5,))
    c.commit()
    cur.executemany("INSERT INTO t VALUES (?)", [(6,), (7,)])
    c.rollback()
    assert srv.committed == [5], srv.committed
    print("ok   parameters and executemany: commit and rollback apply")


def test_commit_and_rollback_with_nothing_open_send_nothing():
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    c.commit()
    c.rollback()
    c2 = _connection(srv, autocommit=True)
    c2.commit()
    c2.rollback()
    assert srv.sent == [], srv.sent
    print("ok   commit()/rollback() with no open transaction: nothing sent")


def test_autocommit_true_unchanged():
    srv = FakeNps()
    c = _connection(srv, autocommit=True)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    c.rollback()
    cur.execute("INSERT INTO t VALUES (2)")
    assert srv.committed == [1, 2], srv.committed
    assert not c.in_transaction
    assert _sql(srv) == ["insert into t values (1)",
                         "insert into t values (2)"], srv.sent
    # An error in autocommit mode does not block the next statement.
    try:
        cur.execute("SELECT 1/0")
    except core.ProgrammingError:
        pass
    else:
        raise AssertionError("SELECT 1/0 did not raise")
    cur.execute("INSERT INTO t VALUES (3)")
    assert srv.committed == [1, 2, 3], srv.committed
    print("ok   autocommit=True: every statement commits, no BEGIN")








def test_sql_text_transaction_control():
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    cur.execute("COMMIT")
    assert not c.in_transaction, "COMMIT as SQL text must end the transaction"
    cur.execute("INSERT INTO t VALUES (2)")
    assert c.in_transaction
    cur.execute("ROLLBACK")
    assert not c.in_transaction
    assert srv.committed == [1], srv.committed
    # A COMMIT in mid-text: the statement after it runs outside the
    # transaction (auto-commit on the server). The driver warns.
    with warnings.catch_warnings(record=True) as caught:
        warnings.simplefilter("always")
        cur.execute("INSERT INTO t VALUES (3); COMMIT; INSERT INTO t VALUES (4)")
    assert any("rollback() cannot undo" in str(w.message) for w in caught), \
        [str(w.message) for w in caught]
    assert not c.in_transaction
    c.rollback()
    assert srv.committed == [1, 3, 4], srv.committed
    print("ok   BEGIN/COMMIT/ROLLBACK in SQL text are followed; COMMIT in "
          "mid-text warns")




def test_begin_without_begin_tag_refuses_statement():
    """Guard: when BEGIN does not open a transaction, the statement must
    not run in auto-commit."""
    srv = FakeNps()
    real = srv._run

    def no_begin(stmt):
        if stmt.lower() == "begin":
            srv._tag("SET")
            return True
        return real(stmt)
    srv._run = no_begin
    c = _connection(srv, autocommit=False)
    try:
        c.cursor().execute("INSERT INTO t VALUES (1)")
    except core.OperationalError as exc:
        assert "BEGIN did not open" in str(exc), exc
    else:
        raise AssertionError("statement ran with no transaction")
    assert srv.committed == [] and _sql(srv) == ["begin"], srv.sent
    print("ok   no BEGIN tag: the statement is not sent")




def test_ddl_rollback():
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    c.commit()
    cur.execute("CREATE TABLE sw146_ddl (a int)")
    c.rollback()
    assert srv.ddl_committed == set(), srv.ddl_committed
    print("ok   DDL in a second transaction is rolled back")




def test_client_side_error_does_not_fail_transaction():
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    try:
        cur.execute("INSERT INTO t VALUES (?)", (1, 2))
    except core.ProgrammingError:
        pass
    else:
        raise AssertionError("parameter count error not raised")
    cur.execute("INSERT INTO t VALUES (2)")
    c.commit()
    assert srv.committed == [1, 2], srv.committed
    print("ok   a client-side error (never sent) does not fail the "
          "transaction")


def test_close_with_open_transaction_sends_no_commit():
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    written = []
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    c._write = written.append
    c.close()
    assert written == [core.TERMINATE_MSG], written
    assert srv.committed == [], srv.committed
    print("ok   close() with an open transaction sends only Terminate")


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
        print("%d of %d transaction tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d transaction tests passed" % len(tests))
