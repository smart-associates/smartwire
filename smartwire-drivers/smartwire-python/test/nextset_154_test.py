"""Offline: multi-statement SQL gives one result set per statement (#154).

Before the fix, "SELECT 1 AS x; SELECT 'a' AS p, 'b' AS q" gave ONE
result set: the description of the last statement (P, Q) over the rows of
both statements ([1], ['a', 'b']), and rowcount summed the update counts
of all statements. There was no Cursor.nextset().

Also: the EmptyQueryResponse 'I' of empty SQL added a false empty notice.

Runs the REAL Cursor.execute, Connection.execute and the result reader
against a scripted NPS server on the wire level. The frames are the ones
measured on NPS 7.2 and 11.2 (2026-12-07): per statement P, T, D..., C;
a failed statement gives P, T, E and ends the statement list; one Z at
the end. No appliance is necessary. Run: python3 test/nextset_154_test.py
"""
import logging
import os
import re
import struct
import sys
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402

INT4, VARCHAR = 23, 1043
NESTED_BEGIN = "BEGIN: already a transaction in progress"


class FakeNps:
    """A scripted NPS session with the frames of a real multi-statement
    answer. Supports: SELECT of integer and string literals (optional
    AS name, optional WHERE 1=0), SELECT 1/0 (error), INSERT INTO t VALUES
    (n), BEGIN, COMMIT, ROLLBACK, and empty SQL."""

    def __init__(self):
        self.committed = []
        self.pending = []
        self.in_tx = False
        self.aborted = False
        self.sent = []
        self.describes = []
        self.out = bytearray(4)  # length word of the login ReadyForQuery

    def _frame(self, code, body=None):
        self.out += code + b"\x00\x00\x00\x00"
        if body is not None:
            self.out += struct.pack("!i", len(body)) + body

    def _tag(self, tag):
        self._frame(b"C", tag.encode() + b"\x00")

    def write(self, buf):
        buf = bytes(buf)
        if buf == core.TERMINATE_MSG:
            return
        # #842: a pipelined executemany writes many 'P' frames at once
        # (P, 4 bytes, SQL, NUL). A server reads them one by one.
        while buf:
            end = buf.index(b"\x00", 5) + 1
            self._write_one(buf[:end])
            buf = buf[end:]

    def _write_one(self, buf):
        assert buf[:1] == b"P", buf
        sql = buf[5:].rstrip(b"\x00").decode()
        self.sent.append(sql)
        stmts = [s.strip() for s in sql.split(";")
                 if re.sub(r"--[^\n]*", "", s).strip()]
        if stmts and stmts[-1].upper().endswith(" ANALYZE"):
            # The describe of Prepare (measured, NPS 7.2 and 11.2): the
            # statements before the last one RUN; the last one is only
            # described (P, T, C, no rows) when it is a SELECT, and is a
            # syntax error otherwise.
            self.describes.append(sql)
            last = stmts[-1][:-len(" ANALYZE")]
            for stmt in stmts[:-1]:
                if not self._run(stmt):
                    break
            else:
                if last.lower().startswith("select"):
                    # A marker notice and an update tag: they show when
                    # the describe leaks into the caller's cursor.
                    self._frame(b"N", b"NOTICE:  describe-only\n\x00")
                    self._select(last, describe=True)
                    self._tag("INSERT 0 7")
                else:
                    self._frame(b"E", b"ERROR:  found \"ANALYZE\"\n\x00")
            self.out += b"Z\x00\x00\x00\x00\x00\x00\x00\x00"
            return
        if not stmts:
            # Measured: I ffffffff 00000001 00, then Z.
            self.out += b"I\xff\xff\xff\xff" + struct.pack("!i", 1) + b"\x00"
        for stmt in stmts:
            if not self._run(stmt):
                break  # measured: an error ends the statement list
        self.out += b"Z\x00\x00\x00\x00\x00\x00\x00\x00"

    def flush(self):
        pass

    def read(self, n):
        assert len(self.out) >= n, "driver reads past the server answer"
        data = bytes(self.out[:n])
        del self.out[:n]
        return data

    def _select(self, s, describe=False):
        m = re.match(r"select (.*?)( where 1=0)?$", s, re.I)
        cols, values = [], []
        for i, item in enumerate(m.group(1).split(",")):
            item = item.strip()
            mm = re.match(r"(\d+|'[^']*'|null)(?: as (\w+))?$", item, re.I)
            lit, name = mm.group(1), (mm.group(2) or "?COLUMN?").upper()
            if lit.lower() == "null":
                cols.append((name, INT4))
                values.append(None)
            elif lit.startswith("'"):
                cols.append((name, VARCHAR))
                # 'BAD' sends bytes that are not UTF-8 (a decode error).
                values.append(b"\xff\xfe" if lit == "'BAD'"
                              else lit[1:-1].encode())
            else:
                cols.append((name, INT4))
                values.append(lit.encode())
        self._frame(b"P", b"\x00")
        body = struct.pack("!h", len(cols))
        for name, oid in cols:
            body += name.encode() + b"\x00" + struct.pack("!ihic", oid, -1,
                                                          -1, b"\x00")
        self._frame(b"T", body)
        if not m.group(2) and not describe:
            # Null bitmap: column 0 is the high bit of the first byte.
            nbytes = (len(cols) + 7) // 8
            present = sum(1 << (nbytes * 8 - 1 - i)
                          for i, v in enumerate(values) if v is not None)
            row = present.to_bytes(nbytes, "big")
            for v in values:
                if v is not None:
                    row += struct.pack("!i", len(v) + 4) + v
            self._frame(b"D", row)
        self._tag("SELECT")
        return True

    def _run(self, s):
        low = s.lower()
        if low == "begin":
            if self.in_tx:
                self._frame(b"N", ("NOTICE:  " + NESTED_BEGIN
                                   + "\n\x00").encode())
            self.in_tx = True
            self._tag("BEGIN")
            return True
        if low in ("commit", "rollback"):
            if low == "commit" and not self.aborted:
                self.committed += self.pending
            self.in_tx, self.aborted, self.pending = False, False, []
            self._tag(low.upper())
            return True
        if self.in_tx and self.aborted:
            self._tag("*ABORT STATE*")
            return True
        if low == "select 1/0":
            self._frame(b"P", b"\x00")
            self._frame(b"T", struct.pack("!h", 1) + b"?COLUMN?\x00"
                        + struct.pack("!ihic", INT4, 4, -1, b"\x00"))
            self._frame(b"E", b"ERROR:  Divide by 0\n\x00")
            if self.in_tx:
                self.aborted = True
            return False
        m = re.match(r"insert into t values \(\s*(-?\d+)\)$", low)
        if m:
            (self.pending if self.in_tx else self.committed).append(
                int(m.group(1)))
            self._tag("INSERT 0 1")
            return True
        return self._select(s)


def _connection(server, autocommit=True):
    conn = object.__new__(core.Connection)
    conn._read = server.read
    conn._write = server.write
    conn._flush = server.flush
    conn._usock = mock.MagicMock()
    conn._sock = mock.MagicMock()
    conn.log = logging.getLogger("nextset-154-test")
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
    conn._announced_client_type = core.handshake.NPSCLIENT_TYPE_ODBC
    conn._cursor = core.Cursor(conn)
    conn.in_transaction = False
    conn.autocommit = autocommit
    return conn


def _names(cur):
    return None if cur.description is None else [
        d[0] for d in cur.description]


def _rows(cur):
    return [list(r) for r in cur.fetchall()]


def test_two_selects_are_two_result_sets():
    """The issue's case: no merge, the first set is current."""
    c = _connection(FakeNps())
    cur = c.cursor()
    cur.execute("SELECT 1 AS x; SELECT 'a' AS p,'b' AS q")
    assert _names(cur) == ["X"], _names(cur)
    assert _rows(cur) == [[1]], "set 1 rows"
    assert cur.nextset() is True
    assert _names(cur) == ["P", "Q"], _names(cur)
    assert _rows(cur) == [["a", "b"]], "set 2 rows"
    assert cur.nextset() is None, "a third set"
    # No more sets: the cursor stays on the last set.
    assert _names(cur) == ["P", "Q"]
    print("ok   SELECT 1; SELECT 'a','b': two result sets, in order")


def test_nextset_skips_unread_rows():
    c = _connection(FakeNps())
    cur = c.cursor()
    cur.execute("SELECT 5; SELECT 6, 7, 8")
    assert cur.nextset()
    assert _rows(cur) == [[6, 7, 8]], "set 2"
    print("ok   nextset() discards the unread rows of the current set")


def test_rowcount_per_statement():
    c = _connection(FakeNps())
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1); INSERT INTO t VALUES (2); "
                "SELECT 9 AS a")
    assert cur.description is None
    # #635: execute() gives the total of the DML statements (1 + 1).
    assert cur.rowcount == 2, cur.rowcount
    try:
        cur.fetchall()
    except core.ProgrammingError:
        pass
    else:
        raise AssertionError("fetchall() of an INSERT set did not raise")
    assert cur.nextset() and cur.rowcount == 1, cur.rowcount
    assert cur.nextset() and _names(cur) == ["A"] and cur.rowcount == -1
    assert _rows(cur) == [[9]]
    assert cur.nextset() is None
    print("ok   rowcount: total 2 after execute, then 1, -1 per set (#635)")


def test_empty_set_keeps_its_place():
    c = _connection(FakeNps())
    cur = c.cursor()
    cur.execute("SELECT 1 WHERE 1=0; SELECT 2")
    assert _names(cur) == ["?COLUMN?"] and _rows(cur) == [], "set 1 empty"
    assert cur.nextset() and _rows(cur) == [[2]]
    print("ok   an empty result set is a set of its own")


def test_error_in_statement_k_raises_earlier_sets_readable():
    srv = FakeNps()
    c = _connection(srv)
    cur = c.cursor()
    try:
        cur.execute("SELECT 7; SELECT 1/0; SELECT 8")
    except core.ProgrammingError as exc:
        assert "Divide by 0" in str(exc), exc
    else:
        raise AssertionError("statement 2 failed, execute() did not raise")
    # Statement 1 completed: its set stays readable. The failed statement
    # 2 gives no set (not even its row description); statement 3 never ran.
    assert _rows(cur) == [[7]], "set 1 after the error"
    assert cur.nextset() is None, "a set of the failed statement"
    cur.execute("SELECT 42")
    assert _rows(cur) == [[42]], "the connection is out of step"
    print("ok   error in statement 2: raises; set 1 readable; no partial set")


def test_single_failed_statement_leaves_no_set():
    c = _connection(FakeNps())
    cur = c.cursor()
    try:
        cur.execute("SELECT 1/0")
    except core.ProgrammingError:
        pass
    else:
        raise AssertionError("SELECT 1/0 did not raise")
    assert cur.description is None, cur.description
    assert cur.nextset() is None
    print("ok   one failed statement: no description of the failed SELECT")


def test_error_in_transaction_marks_it_failed():
    """#146 tracking: every tag of the text reaches it; an error in
    statement k inside a transaction fails the transaction."""
    srv = FakeNps()
    c = _connection(srv, autocommit=False)
    cur = c.cursor()
    try:
        cur.execute("INSERT INTO t VALUES (1); SELECT 1/0")
    except core.ProgrammingError:
        pass
    else:
        raise AssertionError("statement 2 failed, execute() did not raise")
    assert c.in_transaction and c._tx_failed, "transaction not failed"
    assert cur.rowcount == 1, "the INSERT set"
    try:
        cur.execute("SELECT 1")
    except core.TransactionAbortedError:
        pass
    else:
        raise AssertionError("statement in a failed transaction ran")
    try:
        c.commit()
    except core.TransactionRolledBackError:
        pass
    else:
        raise AssertionError("commit() of a failed transaction succeeded")
    assert srv.committed == [], srv.committed
    assert not c.in_transaction and not c._tx_failed
    print("ok   autocommit=False, INSERT; SELECT 1/0: transaction failed, "
          "commit() rolls back and raises")


def test_transaction_tags_in_text_are_sets_and_tracked():
    c = _connection(FakeNps())
    cur = c.cursor()
    cur.execute("BEGIN; SELECT 3; COMMIT")
    assert cur.description is None, "set 1 is BEGIN"
    assert cur.nextset() and _rows(cur) == [[3]]
    assert cur.nextset() and cur.description is None, "set 3 is COMMIT"
    assert cur.nextset() is None
    assert not c.in_transaction, "COMMIT tag lost"
    cur.execute("SELECT 1; BEGIN")
    assert c.in_transaction, "BEGIN tag of statement 2 lost"
    print("ok   BEGIN; SELECT; COMMIT: three sets, the tags reach the "
          "transaction state")


def test_notices_cover_the_whole_execute():
    c = _connection(FakeNps())
    cur = c.cursor()
    cur.execute("SELECT 1; BEGIN; BEGIN; SELECT 2; ROLLBACK")
    # #495: the notice text without the final newline that NPS sends.
    assert list(cur.notices) == [NESTED_BEGIN], list(cur.notices)
    while cur.nextset():
        pass
    assert list(cur.notices) == [NESTED_BEGIN], \
        "nextset() changed notices"
    cur.execute("SELECT 5")
    assert list(cur.notices) == [], "notices of the last execute kept"
    print("ok   cursor.notices: all notices of the execute(), nextset() "
          "keeps them")


def test_empty_sql_refused_on_the_client():
    """#187: empty or blank SQL raises ProgrammingError and sends
    nothing (before: a fake empty row and a false empty notice)."""
    for autocommit in (True, False):
        srv = FakeNps()
        c = _connection(srv, autocommit=autocommit)
        cur = c.cursor()
        cur.execute("SELECT 1; BEGIN; BEGIN; ROLLBACK")  # leaves a notice
        sent = len(srv.sent)
        for sql in ("", "   ", "\n\t ", b"", b"  ", None):
            try:
                cur.execute(sql)
            except core.ProgrammingError:
                pass
            else:
                raise AssertionError("%r did not raise" % (sql,))
            assert len(srv.sent) == sent, "sent %r" % srv.sent[sent:]
            assert list(cur.notices) == [], "notices of the last call kept"
            assert cur.description is None
        assert not c.in_transaction, "BEGIN for empty SQL"
        cur.execute("SELECT 42")
        assert _rows(cur) == [[42]]
    print("ok   #187 empty or blank SQL: ProgrammingError, nothing sent")


def test_comment_only_sql_gives_no_fake_row():
    """#187: comment-only SQL goes to the server (EmptyQueryResponse) and
    gives no row and no notice."""
    c = _connection(FakeNps())
    cur = c.cursor()
    cur.execute("-- only a comment")
    assert list(cur.notices) == [], list(cur.notices)
    assert cur.description is None
    try:
        row = cur.fetchone()
    except core.ProgrammingError:
        pass
    else:
        raise AssertionError("fetchone() gave %r" % (row,))
    assert cur.nextset() is None
    cur.execute("SELECT 42")
    assert _rows(cur) == [[42]]
    cur.execute("SELECT 43")
    assert _rows(cur) == [[43]]
    print("ok   #187 comment-only SQL: no fake row, no notice, in step")


def test_param_single_select():
    srv = FakeNps()
    c = _connection(srv)
    cur = c.cursor()
    cur.execute("SELECT ? AS a", (1,))
    assert _names(cur) == ["A"] and _rows(cur) == [[1]], "set 1"
    assert cur.nextset() is None
    print("ok   SELECT ? AS a with (1,): one set [1]")


def test_describe_never_touches_the_user_cursor():
    """Review of PR #171: the describe of a parameterised SELECT runs on
    a private cursor. The user cursor shows its own statement only: its
    description, rows, rowcount and notices, not those of the describe."""
    srv = FakeNps()
    c = _connection(srv)
    cur = c.cursor()
    cur.execute("SELECT ? AS a", (1,))
    assert srv.describes, "the describe did not run"
    assert list(cur.notices) == [], list(cur.notices)
    assert _names(cur) == ["A"], _names(cur)
    assert cur.rowcount == -1, cur.rowcount
    assert _rows(cur) == [[1]]
    assert cur.nextset() is None, "a set of the describe"
    print("ok   describe on a private cursor: the user cursor shows only "
          "its own statement")


def test_param_multi_select():
    """Review of PR #171: the describe reset the outer result state, and
    its first statement gave a phantom [None] row."""
    srv = FakeNps()
    c = _connection(srv)
    cur = c.cursor()
    cur.execute("SELECT 'n' AS x; BEGIN; BEGIN; ROLLBACK")
    cur.execute("SELECT ? AS a; SELECT 2 AS b", (1,))
    assert _names(cur) == ["A"], _names(cur)
    assert _rows(cur) == [[1]], "set 1"
    assert cur.nextset() is True and _names(cur) == ["B"]
    assert _rows(cur) == [[2]], "set 2"
    assert cur.nextset() is None
    assert list(cur.notices) == [], "notices of an earlier call"
    # The describe must never run the earlier statements of a list.
    assert not [d for d in srv.describes if ";" in d], srv.describes
    print("ok   SELECT ?; SELECT 2 with (1,): sets [1] and [2], no "
          "phantom row")


def test_param_select_then_insert_runs_once():
    srv = FakeNps()
    c = _connection(srv)
    cur = c.cursor()
    cur.execute("SELECT ? AS a; INSERT INTO t VALUES (5)", (1,))
    assert _rows(cur) == [[1]]
    assert cur.nextset() and cur.rowcount == 1
    assert srv.committed == [5], srv.committed
    print("ok   SELECT ?; INSERT: works, the INSERT runs once")


def test_param_insert_then_select():
    srv = FakeNps()
    c = _connection(srv)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (?); SELECT 3 AS c", (4,))
    assert cur.rowcount == 1 and cur.description is None
    assert cur.nextset() and _rows(cur) == [[3]]
    assert srv.committed == [4], srv.committed
    print("ok   INSERT ?; SELECT 3: rowcount 1, then [3]")


def test_param_executemany_select():
    srv = FakeNps()
    c = _connection(srv)
    cur = c.cursor()
    cur.executemany("SELECT ? AS a", [(1,), (2,)])
    assert _names(cur) == ["A"] and _rows(cur) == [[2]], "last execute"
    cur.executemany("INSERT INTO t VALUES (?); SELECT 9 AS z",
                    [(6,), (7,)])
    assert srv.committed == [6, 7], srv.committed
    assert cur.rowcount == 2, cur.rowcount
    print("ok   executemany with parameters: no phantom rows")


def test_decode_error_in_statement_k_leaves_no_partial_set():
    """Rule F with #154: a client-side error while the rows of statement
    k arrive. The answer is read to its end, the connection stays in
    step, the sets before k stay readable, and statement k gives no
    set (no description, no partial rows)."""
    c = _connection(FakeNps())
    cur = c.cursor()
    try:
        cur.execute("SELECT 1 AS x; SELECT 'BAD' AS p")
    except UnicodeDecodeError:
        pass
    else:
        raise AssertionError("the bad bytes did not raise")
    assert _names(cur) == ["X"], _names(cur)
    assert _rows(cur) == [[1]], "set 1"
    assert cur.nextset() is None, "a set of the failed statement"
    cur.execute("SELECT 42")
    assert _rows(cur) == [[42]], "the connection is out of step"
    print("ok   decode error in statement 2: set 1 readable, no partial "
          "set, in step")


def test_new_execute_drops_pending_sets():
    c = _connection(FakeNps())
    cur = c.cursor()
    cur.execute("SELECT 1; SELECT 2")
    cur.execute("SELECT 3")
    assert _rows(cur) == [[3]]
    assert cur.nextset() is None, "a set of the earlier execute()"
    print("ok   a new execute() drops the unread sets of the last one")


def test_nextset_errors():
    c = _connection(FakeNps())
    cur = c.cursor()
    try:
        cur.nextset()
    except core.ProgrammingError:
        pass
    else:
        raise AssertionError("nextset() before execute() did not raise")
    cur.execute("SELECT 1; SELECT 2")
    cur.close()
    try:
        cur.nextset()
    except core.InterfaceError:
        pass
    else:
        raise AssertionError("nextset() on a closed cursor did not raise")
    print("ok   nextset(): before execute() and after close() raise")


def test_single_statement_unchanged():
    c = _connection(FakeNps())
    cur = c.cursor()
    cur.execute("SELECT 5 AS v")
    assert _names(cur) == ["V"] and _rows(cur) == [[5]]
    assert cur.nextset() is None
    cur.execute("INSERT INTO t VALUES (4)")
    assert cur.rowcount == 1 and cur.description is None
    cur.executemany("INSERT INTO t VALUES (?)", [(5,), (6,)])
    assert cur.rowcount == 2, cur.rowcount
    print("ok   single statements and executemany() unchanged")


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
        print("%d of %d nextset tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d nextset tests passed" % len(tests))
