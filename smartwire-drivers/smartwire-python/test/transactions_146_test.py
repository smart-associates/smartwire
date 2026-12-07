"""Offline: transactions follow the server (issues #146 and #154).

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
        if s == "select system_software_version from _v_system_info":
            # The version probe; this user may not read the view.
            return self._fail("permission denied on _v_system_info")
        if s.startswith("insert into t select * from external"):
            (self.pending if self.in_tx else self.committed).append(99)
            self._tag("INSERT 0 1")
            return True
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


def test_statement_after_error_raises():
    """#154 part 1: the server ignores the statement; the caller must know."""
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (20)")
    try:
        cur.execute("SELECT 1/0")
    except core.ProgrammingError:
        pass
    else:
        raise AssertionError("SELECT 1/0 did not raise")
    n = len(srv.sent)
    try:
        cur.execute("INSERT INTO t VALUES (21)")
    except core.TransactionAbortedError as exc:
        assert isinstance(exc, core.InternalError), type(exc)
        assert "rollback()" in str(exc), exc
    else:
        raise AssertionError("statement after an error returned success "
                             "(rowcount %s)" % cur.rowcount)
    # Refused on the client: the server does not see it.
    assert len(srv.sent) == n, srv.sent[n:]
    c.rollback()
    cur.execute("INSERT INTO t VALUES (22)")
    c.commit()
    assert srv.committed == [22], srv.committed
    print("ok   #154 statement after an error raises TransactionAbortedError; "
          "rollback() recovers")


def test_commit_of_failed_transaction_raises():
    """#154 part 2: COMMIT of an aborted transaction rolls back."""
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (10)")
    try:
        cur.execute("SELECT 1/0")
    except core.ProgrammingError:
        pass
    try:
        c.commit()
    except core.TransactionRolledBackError as exc:
        assert isinstance(exc, core.OperationalError), type(exc)
    else:
        raise AssertionError("commit() of a failed transaction returned")
    assert srv.committed == [], srv.committed
    assert _sql(srv)[-1] == "rollback", srv.sent
    assert not c.in_transaction
    # The connection is usable: the next statement opens a new transaction.
    cur.execute("INSERT INTO t VALUES (11)")
    c.commit()
    assert srv.committed == [11], srv.committed
    print("ok   #154 commit() of a failed transaction sends ROLLBACK and "
          "raises TransactionRolledBackError")


def test_abort_state_tag_raises():
    """The server state is the authority: a statement that the server
    answers with *ABORT STATE* raises, also when the driver did not see
    the error (here, the error came in SQL text with BEGIN)."""
    srv = FakeNps()
    c = _connection(srv, autocommit=True)
    cur = c.cursor()
    try:
        cur.execute("BEGIN; INSERT INTO t VALUES (1); SELECT 1/0")
    except core.ProgrammingError:
        pass
    assert c.in_transaction, "BEGIN in SQL text must open the transaction"
    try:
        cur.execute("INSERT INTO t VALUES (2)")
    except core.TransactionAbortedError:
        pass
    else:
        raise AssertionError("no error after 'BEGIN; ...; error'")
    # Bypass the client check: the tag alone must raise too.
    c._tx_failed = False
    try:
        cur.execute("INSERT INTO t VALUES (3)")
    except core.TransactionAbortedError:
        pass
    else:
        raise AssertionError("*ABORT STATE* tag read as success")
    assert c._tx_failed
    c.rollback()
    assert not c.in_transaction
    assert srv.committed == [], srv.committed
    print("ok   BEGIN in SQL text and the *ABORT STATE* tag are followed")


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


def test_rollback_sql_text_allowed_in_failed_transaction():
    for sql in ("ROLLBACK", "  rollback work", "-- c\n/* d */ Rollback;",
                "ROLLBACK\n", b"ROLLBACK", b" rollback;"):
        assert core._is_rollback(sql), sql
    for sql in ("ROLLBACKX", "rollback_1", "SELECT 1; ROLLBACK", "/* open",
                b"ROLLBACKX", None, ""):
        assert not core._is_rollback(sql), sql
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    try:
        cur.execute("SELECT 1/0")
    except core.ProgrammingError:
        pass
    cur.execute("/* undo */ ROLLBACK")
    assert not c.in_transaction and not c._tx_failed
    cur.execute("INSERT INTO t VALUES (2)")
    c.commit()
    assert srv.committed == [2], srv.committed
    print("ok   ROLLBACK as SQL text ends a failed transaction")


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


def test_groom_refused_then_rollback():
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    try:
        cur.execute("GROOM TABLE t VERSIONS")
    except core.ProgrammingError:
        pass
    else:
        raise AssertionError("GROOM in a transaction did not raise")
    try:
        cur.execute("SELECT 1")
    except core.TransactionAbortedError:
        pass
    else:
        raise AssertionError("SELECT after the refused GROOM returned")
    c.rollback()
    cur.execute("INSERT INTO t VALUES (2)")
    c.commit()
    assert srv.committed == [2], srv.committed
    print("ok   GROOM refused in a transaction; rollback() recovers")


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


def test_autocommit_true_commits_open_transaction():
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    c.autocommit = True
    assert srv.committed == [1], srv.committed
    assert not c.in_transaction
    assert c.autocommit is True
    cur.execute("INSERT INTO t VALUES (2)")
    assert srv.committed == [1, 2]
    # A failed transaction: switching on autocommit rolls back and raises.
    c.autocommit = False
    cur.execute("INSERT INTO t VALUES (3)")
    try:
        cur.execute("SELECT 1/0")
    except core.ProgrammingError:
        pass
    try:
        c.autocommit = True
    except core.TransactionRolledBackError:
        pass
    else:
        raise AssertionError("autocommit=True on a failed transaction "
                             "did not raise")
    assert c.autocommit is False
    assert not c.in_transaction
    assert srv.committed == [1, 2], srv.committed
    print("ok   autocommit=True commits the open transaction; a failed one "
          "raises")


def test_internal_probe_never_opens_or_runs_in_failed_tx():
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    try:
        cur.execute("SELECT 1/0")
    except core.ProgrammingError:
        pass
    n = len(srv.sent)
    assert cur._nps_major_version() == 0
    assert len(srv.sent) == n, "probe ran inside a failed transaction"
    c.rollback()
    n = len(srv.sent)
    cur._nps_major_version()
    assert _sql(srv)[n:] == [
        "select system_software_version from _v_system_info"], srv.sent[n:]
    assert not c.in_transaction, "the probe opened a transaction"
    print("ok   the version probe never opens a transaction and never runs "
          "in a failed one")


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


def _commit_answers(srv, answer):
    """Replace the server's COMMIT: answer(srv) writes the frames."""
    real = srv._run

    def run(stmt):
        if stmt.lower() == "commit":
            return answer(srv)
        return real(stmt)
    srv._run = run


def test_failed_commit_sends_rollback_and_raises():
    """Guard: COMMIT answered with an error leaves the transaction open;
    commit() must end it with ROLLBACK and raise."""
    srv = FakeNps()

    def commit_error(s):
        s._error("serialization failure")
        s.aborted = True
        return False
    _commit_answers(srv, commit_error)
    c = _connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    try:
        c.commit()
    except core.TransactionRolledBackError as exc:
        assert "COMMIT failed" in str(exc), exc
    else:
        raise AssertionError("commit() returned after a failed COMMIT")
    assert _sql(srv)[-2:] == ["commit", "rollback"], srv.sent
    assert not c.in_transaction and not c._tx_failed
    assert srv.committed == [] and not srv.in_tx
    cur.execute("INSERT INTO t VALUES (2)")
    assert _sql(srv)[-2:] == ["begin", "insert into t values (2)"], srv.sent
    print("ok   a failed COMMIT: ROLLBACK sent, TransactionRolledBackError")


def test_commit_without_commit_tag_raises():
    """Guard: a COMMIT that does not end the transaction must not read as
    success."""
    srv = FakeNps()

    def no_tag(s):
        s._tag("SET")
        return True
    _commit_answers(srv, no_tag)
    c = _connection(srv, autocommit=False)
    c.cursor().execute("INSERT INTO t VALUES (1)")
    try:
        c.commit()
    except core.OperationalError as exc:
        assert "did not end the transaction" in str(exc), exc
    else:
        raise AssertionError("commit() returned with the transaction open")
    print("ok   COMMIT with no COMMIT tag raises OperationalError")


def test_begin_then_error_in_sql_text_marks_failed():
    """Guard: 'BEGIN; SELECT 1/0' in autocommit mode opens the transaction
    and fails it in one text. The next statement is refused on the client
    and never sent."""
    srv = FakeNps()
    c = _connection(srv, autocommit=True)
    cur = c.cursor()
    try:
        cur.execute("BEGIN; SELECT 1/0")
    except core.ProgrammingError:
        pass
    assert c.in_transaction and c._tx_failed, (c.in_transaction, c._tx_failed)
    n = len(srv.sent)
    try:
        cur.execute("INSERT INTO t VALUES (1)")
    except core.TransactionAbortedError:
        pass
    else:
        raise AssertionError("statement after 'BEGIN; SELECT 1/0' returned")
    assert len(srv.sent) == n, srv.sent[n:]
    c.rollback()
    print("ok   'BEGIN; SELECT 1/0' as SQL text marks the transaction failed")


def test_commit_and_rollback_after_close_raise():
    """Guard: commit() on a closed connection raises; it never reads as a
    commit. close() resets the transaction state."""
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    try:
        cur.execute("SELECT 1/0")
    except core.ProgrammingError:
        pass
    c.close()
    assert not c.in_transaction and not c._tx_failed, \
        (c.in_transaction, c._tx_failed)
    for name in ("commit", "rollback"):
        try:
            getattr(c, name)()
        except core.ConnectionClosedError:
            pass
        else:
            raise AssertionError("%s() after close() returned" % name)
    assert srv.committed == []
    print("ok   close() resets the state; commit()/rollback() after it raise")


def test_sql_text_commit_in_failed_transaction_rolls_back():
    """COMMIT as SQL text in a failed transaction behaves as commit():
    ROLLBACK is sent, TransactionRolledBackError is raised, and the
    transaction is closed."""
    for text in ("COMMIT", "commit work", "/* end */ COMMIT;", b"COMMIT"):
        srv = FakeNps()
        c = _connection(srv, autocommit=False)
        cur = c.cursor()
        cur.execute("INSERT INTO t VALUES (1)")
        try:
            cur.execute("SELECT 1/0")
        except core.ProgrammingError:
            pass
        try:
            cur.execute(text)
        except core.TransactionRolledBackError as exc:
            assert exc.sqlstate == "40000", exc.sqlstate
        else:
            raise AssertionError("%r in a failed transaction returned" % text)
        assert _sql(srv)[-1] == "rollback", (text, srv.sent)
        assert not c.in_transaction and not c._tx_failed, text
        cur.execute("INSERT INTO t VALUES (2)")
        c.commit()
        assert srv.committed == [2], (text, srv.committed)
    print("ok   SQL-text COMMIT in a failed transaction: ROLLBACK, "
          "TransactionRolledBackError (40000)")


def test_bytes_rollback_accepted():
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    try:
        cur.execute("SELECT 1/0")
    except core.ProgrammingError:
        pass
    cur.execute(b"ROLLBACK")
    assert not c.in_transaction and not c._tx_failed
    print("ok   b'ROLLBACK' ends a failed transaction")


def test_probe_never_runs_inside_user_transaction():
    """A PYTHON session probes the NPS version for REMOTESOURCE. The probe
    runs before BEGIN, never inside the user's transaction: a failed probe
    must not abort it."""
    from smartwire import handshake
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    c._announced_client_type = handshake.NPSCLIENT_TYPE_PYTHON
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    cur.execute("INSERT INTO t SELECT * FROM EXTERNAL '/tmp/x.csv' (a int) "
                "USING (REMOTESOURCE 'python')")
    assert not c._tx_failed
    sql = _sql(srv)
    begin = sql.index("begin")
    probes = [i for i, s in enumerate(sql) if "_v_system_info" in s]
    assert all(i < begin for i in probes), sql
    c.commit()
    assert srv.committed == [1, 99], srv.committed
    print("ok   the version probe runs before BEGIN, never inside the "
          "transaction")


def test_client_side_refusal_does_not_fail_transaction():
    """#37 refuses an unload file on the client after the server statement
    succeeded. The server transaction is intact: it must not be marked
    failed."""
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    real = c.connNextResultSet

    def refused(cursor):
        r = real(cursor)
        c._extab_refused = "external table file refused (test)"
        return r
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    c.connNextResultSet = refused
    try:
        cur.execute("SELECT 1")
    except core.ProgrammingError as exc:
        assert "refused" in str(exc), exc
    else:
        raise AssertionError("the refusal was not raised")
    c.connNextResultSet = real
    assert not c._tx_failed
    cur.execute("INSERT INTO t VALUES (2)")
    c.commit()
    assert srv.committed == [1, 2], srv.committed
    print("ok   a client-side #37 refusal does not fail the transaction")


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
