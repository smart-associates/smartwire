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
import socket
import struct
import sys
import threading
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
        # Tests: called before every read with (server, n); it can raise.
        self.on_read = None
        # The answer of the ROLLBACK statement (tests replace it).
        self.rollback_tag = "ROLLBACK"

    # -- frames --------------------------------------------------------
    def _frame(self, code, body=None):
        self.out += code + b"\x00\x00\x00\x00"
        if body is not None:
            self.out += struct.pack("!i", len(body)) + body

    def _tag(self, tag):
        self._frame(b"C", tag.encode() + b"\x00")

    def _notice(self, text):
        self._frame(b"N", ("NOTICE:  " + text + "\n\x00").encode())

    def _row_desc(self, name, oid):
        body = struct.pack("!h", 1) + name + b"\x00" + struct.pack(
            "!ihic", oid, 4, -1, b"\x00")
        self._frame(b"T", body)

    def _data_row(self, value):
        self._frame(b"D", b"\x80" + struct.pack("!i", len(value) + 4) + value)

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
        if self.on_read is not None:
            self.on_read(self, n)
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
            self._tag(self.rollback_tag)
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
        m = re.match(r"select (-?\d+)$", s)
        if m:
            # One INTEGER column, one row.
            self._row_desc(b"x", 23)
            self._data_row(m.group(1).encode())
            self._tag("SELECT 1")
            return True
        if s == "select bad":
            # One TEXT column whose value is invalid UTF-8.
            self._row_desc(b"t", 25)
            self._data_row(b"\xff\xfe")
            self._tag("SELECT 1")
            return True
        if s == "show big":
            for k in range(3):
                self._notice(("n%d " % k) + "x" * 600000)
            self._tag("SHOW")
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
    conn.pg_types = {
        23: (core.FC_TEXT, lambda d, o, n: int(d[o:o + n])),
        25: (core.FC_TEXT, lambda d, o, n: d[o:o + n].decode("utf8")),
    }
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
    # The probe ran (before BEGIN), and never inside the transaction.
    assert probes and all(i < begin for i in probes), sql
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


def _raise_on_nth_type_read(srv, nth, exc):
    """Raise exc at the nth one-byte read (a message type byte) after the
    next statement is sent: the stream is between two messages."""
    state = {"n": 0}

    def on_read(s, n):
        if n == 1:
            state["n"] += 1
            if state["n"] == nth:
                s.on_read = None
                raise exc
    srv.on_read = on_read


def _select(c, n):
    cur = c.cursor()
    cur.execute("SELECT %d" % n)
    return [list(r) for r in cur.fetchall()]


def test_interrupt_between_messages_drains_to_z():
    """Rule F: KeyboardInterrupt after the 'D' and before the 'C': the
    driver drains to 'Z'. The next query gets its own answer."""
    srv = FakeNps()
    c = _connection(srv)
    assert _select(c, 6) == [[6]]
    # One-byte reads of the next statement: T, D, then C (the 3rd).
    _raise_on_nth_type_read(srv, 3, KeyboardInterrupt())
    try:
        _select(c, 7)
    except KeyboardInterrupt:
        pass
    else:
        raise AssertionError("no KeyboardInterrupt")
    assert c._sock is not None, "the connection was closed"
    assert _select(c, 8) == [[8]], "the next query read a stale answer"
    print("ok   interrupt between messages: drained, SELECT 8 returns 8")


def test_bad_utf8_in_row_drains_to_z():
    """#972: invalid UTF-8 raises DataError (sqlstate 22021, not a raw
    UnicodeDecodeError); the answer is read to 'Z'."""
    srv = FakeNps()
    c = _connection(srv)
    try:
        c.cursor().execute("SELECT bad")
    except core.DataError as exc:
        assert exc.sqlstate == "22021", exc
    else:
        raise AssertionError("invalid UTF-8 did not raise")
    assert c._sock is not None
    assert _select(c, 8) == [[8]]
    print("ok   invalid UTF-8 in a row: DataError, read to Z, the next "
          "query is in step")


def test_timeout_inside_message_closes():
    """Rule F: the stream position is unknown: close, clear the flags, and
    every later call raises ConnectionClosedError."""
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    c.cursor().execute("INSERT INTO t VALUES (1)")
    state = {"seen_d": False}

    def on_read(s, n):
        # The first 4-byte read after the 'D' type byte: inside a message.
        if n == 1 and s.out[:1] == b"D":
            state["seen_d"] = True
        elif state["seen_d"] and n == 4:
            s.on_read = None
            raise socket.timeout("timed out")
    srv.on_read = on_read
    try:
        _select(c, 7)
    except core.ConnectionClosedError as exc:
        # #446: a DB-API error; the timeout is the cause.
        assert isinstance(exc.__cause__, socket.timeout), exc.__cause__
    else:
        raise AssertionError("no timeout")
    assert c._sock is None, "the connection stayed open out of step"
    assert not c.in_transaction and not c._tx_failed
    for fn in (lambda: _select(c, 8), c.commit, c.rollback):
        try:
            fn()
        except core.ConnectionClosedError:
            pass
        else:
            raise AssertionError("a call after the close did not raise")
    print("ok   timeout inside a message: closed, flags cleared, later "
          "calls raise ConnectionClosedError")


def test_interrupt_in_transaction_then_rollback():
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    c.cursor().execute("INSERT INTO t VALUES (1)")
    _raise_on_nth_type_read(srv, 3, KeyboardInterrupt())
    try:
        _select(c, 7)
    except KeyboardInterrupt:
        pass
    c.rollback()
    assert not c.in_transaction and not c._tx_failed
    assert srv.committed == [] and not srv.in_tx
    assert _sql(srv)[-1] == "rollback"
    c.cursor().execute("INSERT INTO t VALUES (2)")
    c.commit()
    assert srv.committed == [2], srv.committed
    print("ok   interrupt in a transaction: rollback() reads its own answer")


def test_rollback_and_commit_check_their_own_tag():
    """Rule F (b): never return success one answer behind."""
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    c.cursor().execute("INSERT INTO t VALUES (1)")
    srv.rollback_tag = "SELECT 1"
    try:
        c.rollback()
    except core.OperationalError as exc:
        assert "ROLLBACK" in str(exc), exc
    else:
        raise AssertionError("rollback() with no ROLLBACK tag returned")
    srv2 = FakeNps()
    c2 = _connection(srv2, autocommit=False)
    c2.cursor().execute("INSERT INTO t VALUES (1)")

    def rolled_back(s):
        s._end()
        s._tag("ROLLBACK")
        return True
    _commit_answers(srv2, rolled_back)
    try:
        c2.commit()
    except core.TransactionRolledBackError:
        pass
    else:
        raise AssertionError("commit() answered ROLLBACK returned success")
    assert not c2.in_transaction
    print("ok   rollback() and commit() check their own tag")


def test_second_thread_gets_busy_and_sends_nothing():
    srv = FakeNps()
    c = _connection(srv)
    entered, release = threading.Event(), threading.Event()
    armed = {"on": False}

    def on_read(s, n):
        if armed["on"] and n == 1:
            armed["on"] = False
            entered.set()
            release.wait(10)
    srv.on_read = on_read
    result = {}

    def first():
        armed["on"] = True
        result["a"] = _select(c, 7)
    t = threading.Thread(target=first)
    t.start()
    assert entered.wait(10)
    n = len(srv.sent)
    try:
        _select(c, 8)
    except core.InterfaceError as exc:
        assert "busy" in str(exc), exc
    else:
        raise AssertionError("a second thread ran on a busy connection")
    assert len(srv.sent) == n, srv.sent[n:]
    release.set()
    t.join(10)
    assert result.get("a") == [[7]], result
    assert _select(c, 9) == [[9]]
    print("ok   a second thread gets 'connection busy' and sends nothing")


def test_notices_byte_cap():
    """Rule F: notices are capped by count and by bytes (1 MiB per call);
    the oldest are dropped."""
    srv = FakeNps()
    c = _connection(srv)
    cur = c.cursor()
    cur.execute("SHOW big")  # 3 notices of 600 KB
    total = sum(len(n) for n in cur.notices)
    assert total <= core.MAX_NOTICE_BYTES == 1 << 20, total
    assert [n[:3] for n in cur.notices] == ["n2 "], \
        [n[:3] for n in cur.notices]
    print("ok   notices capped at 1 MiB per call, oldest dropped")


def test_notices_reset_when_refused_before_send():
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("BEGIN")  # nested BEGIN: one notice
    assert cur.notices, cur.notices
    try:
        cur.execute("SELECT 1/0")
    except core.ProgrammingError:
        pass
    cur.notices = ["stale"]
    try:
        cur.execute("INSERT INTO t VALUES (1)")
    except core.TransactionAbortedError:
        pass
    assert cur.notices == [], cur.notices
    c.rollback()
    print("ok   notices are reset when a call is refused before the send")


def _dead(srv):
    """The server ended the session: every read gets EOF."""
    def on_read(s, n):
        raise core.ConnectionClosedError()
    srv.on_read = on_read


def _expect_closed_everywhere(c, what):
    assert c._sock is None, what + ": _sock is still set"
    assert not c.in_transaction and not c._tx_failed, what
    for name, fn in (("execute", lambda: c.cursor().execute("SELECT 1")),
                     ("commit", c.commit), ("rollback", c.rollback)):
        try:
            fn()
        except core.TransactionAbortedError as exc:
            raise AssertionError("%s: %s() reports a dead link as an "
                                 "aborted transaction: %s" % (what, name, exc))
        except core.ConnectionClosedError:
            pass
        else:
            raise AssertionError("%s: %s() did not raise" % (what, name))


def test_session_ended_after_send_closes():
    """The server ends the session (DROP SESSION) while a transaction is
    open: the next statement reads EOF after its send."""
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    c.cursor().execute("INSERT INTO t VALUES (1)")
    real_write = c._write

    def write_then_dead(buf):
        real_write(buf)
        _dead(srv)
    c._write = write_then_dead
    try:
        c.cursor().execute("INSERT INTO t VALUES (2)")
    except core.ConnectionClosedError:
        pass
    else:
        raise AssertionError("no ConnectionClosedError")
    _expect_closed_everywhere(c, "EOF after the send")
    print("ok   session ended (EOF after the send): closed, flags clear")


def test_session_ended_before_send_closes():
    """EOF at the read of the previous answer's last word (before the
    send): the connection is closed too."""
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    c.cursor().execute("INSERT INTO t VALUES (1)")
    n = len(srv.sent)
    _dead(srv)
    try:
        c.cursor().execute("INSERT INTO t VALUES (2)")
    except core.ConnectionClosedError:
        pass
    else:
        raise AssertionError("no ConnectionClosedError")
    # The fake raises at the first read, which is before the send.
    assert len(srv.sent) == n, srv.sent[n:]
    _expect_closed_everywhere(c, "EOF before the send")
    print("ok   session ended (EOF before the send): closed, flags clear")


def test_interrupt_inside_message_closes_without_drain():
    """Rule F: an interrupt inside a message (stream position unknown)
    must close at once. No drain read may be tried."""
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    c.cursor().execute("INSERT INTO t VALUES (1)")
    state = {"seen_d": False, "after": 0}

    def on_read(s, n):
        if state["seen_d"] is None:
            state["after"] += 1
        elif n == 1 and s.out[:1] == b"D":
            state["seen_d"] = True
        elif state["seen_d"] and n == 4:
            state["seen_d"] = None
            raise KeyboardInterrupt()
    srv.on_read = on_read
    drains = []
    c._drain_to_z = lambda: drains.append(1) or True
    try:
        _select(c, 7)
    except KeyboardInterrupt:
        pass
    else:
        raise AssertionError("no KeyboardInterrupt")
    assert drains == [], "a drain was tried inside a message"
    assert state["after"] == 0, "%d reads after the interrupt" % state["after"]
    assert c._sock is None, "the connection stayed open"
    assert not c.in_transaction and not c._tx_failed
    print("ok   interrupt inside a message: closed at once, no drain read")


def _trickle_connection():
    """A connection on a real socket pair whose server answers 'T', a 'D'
    with an INTEGER text that int() refuses, then trickles the 'C' frame
    at 1 byte per 0.5 s. (#972: a decode error no longer drains; a
    ValueError of a complete row still takes the rule F drain.)"""
    ours, theirs = socket.socketpair()
    c = _connection(FakeNps())
    f = core._ExactFile(ours.makefile(mode="rwb"))
    c._usock, c._sock = ours, f
    c._read, c._write, c._flush = f.read, f.write, f.flush
    c.status = None  # no length word of an earlier 'Z' is pending
    srv = FakeNps()
    srv.out = bytearray()
    srv._row_desc(b"x", 23)
    srv._data_row(b"zz")
    head = bytes(srv.out)
    srv.out = bytearray()
    srv._tag("SELECT 1" + " " * 40)
    tail = bytes(srv.out) + b"Z\x00\x00\x00\x00\x00\x00\x00\x00"
    stop = threading.Event()

    def serve():
        try:
            theirs.recv(65536)
            theirs.sendall(head)
            for i in range(len(tail)):
                if stop.wait(0.5):
                    return
                theirs.sendall(tail[i:i + 1])
        except OSError:
            pass
    t = threading.Thread(target=serve, daemon=True)
    t.start()
    return c, stop, theirs


def test_drain_has_one_absolute_deadline():
    """Rule F2: the drain ends at DRAIN_SECONDS in total, also when the
    server trickles one byte at a time; then the connection is closed."""
    import time
    saved = core.DRAIN_SECONDS
    core.DRAIN_SECONDS = 2
    c, stop, theirs = _trickle_connection()
    try:
        t0 = time.monotonic()
        try:
            c.cursor().execute("SELECT bad")
        except ValueError:
            pass
        else:
            raise AssertionError("the bad INTEGER text did not raise")
        took = time.monotonic() - t0
    finally:
        core.DRAIN_SECONDS = saved
        stop.set()
        theirs.close()
    assert took < 2 + 1.5, "the drain took %.1f s" % took
    assert c._sock is None, "the connection stayed open after the deadline"
    assert not c.in_transaction and not c._tx_failed
    print("ok   a trickling server: the drain ends at its deadline "
          "(%.1f s) and closes" % took)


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
