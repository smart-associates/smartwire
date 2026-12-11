"""Offline: a row decode error inside a transaction (issue #972).

Before the fix, a CHAR or VARCHAR value that char_varchar_encoding cannot
decode raised DataError, and the driver then sent a CancelRequest and
drained the answer (rule F). The answer was already complete, so the
cancel came while the session was idle inside the transaction. NPS then
aborts the transaction and sends an 'E' frame after the 'Z' (measured on
NPS 11.2). The next rollback() read that frame as a malformed stream and
closed the connection. SQLAlchemy users saw InterfaceError.

The owner rule: a decode error is a client-side read error (SQLSTATE
22021). The driver reads the answer to its end with no cancel, raises
the error, and keeps the transaction usable: the next statement, commit()
and rollback() work. Only an error that the server sent too marks the
transaction failed, and then the server error (with its SQLSTATE) is
raised. Rows that the caller never fetched (discarded) raise nothing.

Runs the REAL driver against the scripted NPS of transactions_146_test,
plus a local listener that models the measured cancel behaviour. No
appliance is necessary. Run: python3 test/decode_tx_972_test.py
"""
import os
import socket
import sys
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from transactions_146_test import FakeNps, _connection  # noqa: E402
from smartwire import core  # noqa: E402

LATIN9_EURO = "€uro Š ž œ Ÿ".encode("latin9")


class AbortingCancelListener:
    """Accepts CancelRequests. As NPS 11.2 does (measured for #972): a
    cancel that comes while the session is idle inside a transaction
    aborts the transaction and puts an 'E' frame after the 'Z'."""

    def __init__(self, srv):
        self.srv = srv
        self.packets = []
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(4)
        self.port = self.sock.getsockname()[1]
        threading.Thread(target=self._serve, daemon=True).start()

    def _serve(self):
        while True:
            try:
                s, _ = self.sock.accept()
            except OSError:
                return
            data = b""
            while len(data) < 16:
                part = s.recv(16 - len(data))
                if not part:
                    break
                data += part
            self.packets.append(data)
            if self.srv.in_tx:
                self.srv.aborted = True
                self.srv._error("Query was cancelled.")
            s.close()

    def close(self):
        self.sock.close()


class DecodeNps(FakeNps):
    """FakeNps plus answers with values that do not decode:

    - "select bad": a TEXT row (text path, 'D' frame) with invalid UTF-8.
    - "select dbos": DBOS rows ('X' and 'Y' frames) of one column of type
      `dbos_type`; the values are `dbos_rows` (bytes, sent as they are).
    """

    dbos_type = core.NzTypeVarChar
    dbos_rows = ()

    def _run(self, stmt):
        if stmt.strip().lower() == "select dbos":
            if self.in_tx and self.aborted:
                return FakeNps._run(self, stmt)
            self._row_desc(b"v", 1043)
            self._frame(b"X", b"\x00")
            for value in self.dbos_rows:
                field = (len(value) + 2).to_bytes(2, "little") + value
                data = b"\x00\x00\x00" + field
                self.out += (b"Y\x00\x00\x00\x00" + core.i_pack(0)
                             + core.i_pack(len(data)) + data)
            self._tag("SELECT %d" % len(self.dbos_rows))
            return True
        return FakeNps._run(self, stmt)


def _conn(srv, autocommit=False, encoding="latin9"):
    c = _connection(srv, autocommit=autocommit)
    listener = AbortingCancelListener(srv)
    c._backend_key_data = (4242, 987654321)
    c._cancel_target = ("127.0.0.1", listener.port)
    c._cancel_lock = threading.Lock()
    c._running = None
    c._running_cursor = None
    c._statement_seq = 0
    c._timed_out = None
    c._char_varchar_encoding = encoding
    c._text_values = False
    c.pg_types[1043] = c.pg_types[25]
    # The DBOS frames of DecodeNps: one column of srv.dbos_type; each 'Y'
    # carries 3 header bytes and the field.

    def describe(data, tupdesc):
        tupdesc.numFields = 1
        tupdesc.field_physField = [0]
        tupdesc.nullsAllowed = 0
    c.Res_get_dbos_column_descriptions = describe
    c.CTable_FieldAt = lambda tupdesc, d, i: d[3:]
    c.CTable_i_fieldSize = lambda tupdesc, i: 40
    c.CTable_i_fieldType = lambda tupdesc, i: srv.dbos_type
    return c, listener


def _select(c, n):
    cur = c.cursor()
    cur.execute("SELECT %d" % n)
    return [list(r) for r in cur.fetchall()]


def _expect_decode_error(call, what):
    try:
        call()
    except core.DataError as exc:
        assert getattr(exc, "sqlstate", None) == "22021", (
            "%s: sqlstate %r, not 22021: %r"
            % (what, getattr(exc, "sqlstate", None), exc))
        assert getattr(exc, "sqlstate_source", None) == "client", exc
        return exc
    except Exception as exc:
        raise AssertionError("%s: %s, not DataError: %s"
                             % (what, type(exc).__name__, exc))
    raise AssertionError("%s: no error" % what)


def _assert_usable(c, srv, listener, what):
    assert listener.packets == [], (
        "%s: the driver sent a CancelRequest for a client-side read error"
        % what)
    assert c._sock is not None, "%s: the connection was closed" % what
    assert not c._tx_failed, "%s: the transaction is marked failed" % what


def test_rollback_after_decode_error_keeps_the_connection():
    """The #972 symptom: rollback() after the DataError, in a transaction."""
    srv = DecodeNps()
    c, listener = _conn(srv)
    try:
        c.cursor().execute("INSERT INTO t VALUES (1)")
        _expect_decode_error(lambda: c.cursor().execute("SELECT bad"),
                             "text row")
        assert c.in_transaction
        # The symptom first: before the fix rollback() raised
        # ConnectionClosedError ("b'E' after ReadyForQuery").
        try:
            c.rollback()
        except Exception as exc:
            raise AssertionError("rollback() after the decode error: %s: %s"
                                 % (type(exc).__name__, exc))
        assert c._sock is not None, "rollback() closed the connection"
        assert not c.in_transaction
        assert _select(c, 8) == [[8]], "the next query is out of step"
        assert srv.committed == [], srv.committed
        _assert_usable(c, srv, listener, "text row")
    finally:
        listener.close()
    print("ok   #972 rollback after a decode error: no cancel, rollback "
          "works, SELECT 8 on the same connection")


def test_next_statement_and_commit_after_decode_error():
    """Owner rule: a decode error does not fail the transaction."""
    srv = DecodeNps()
    c, listener = _conn(srv)
    try:
        cur = c.cursor()
        cur.execute("INSERT INTO t VALUES (5)")
        _expect_decode_error(lambda: cur.execute("SELECT bad"), "text row")
        _assert_usable(c, srv, listener, "text row")
        cur.execute("INSERT INTO t VALUES (6)")   # no TransactionAbortedError
        c.commit()
        assert srv.committed == [5, 6], srv.committed
        assert not c.in_transaction
    finally:
        listener.close()
    print("ok   #972 after a decode error: the next INSERT and commit() "
          "work, both rows committed")


def test_varchar_char_varchar_encoding_in_dbos_rows():
    """The live case: LATIN9 bytes in a VARCHAR, read as utf8."""
    srv = DecodeNps()
    srv.dbos_rows = (b"ok", LATIN9_EURO, b"after")
    c, listener = _conn(srv, encoding="utf8")
    try:
        cur = c.cursor()
        cur.execute("INSERT INTO t VALUES (7)")
        exc = _expect_decode_error(lambda: cur.execute("SELECT dbos"),
                                   "VARCHAR row")
        assert "char_varchar_encoding" in str(exc), exc
        assert "(v)" in str(exc), "the column is not named: %s" % exc
        _assert_usable(c, srv, listener, "VARCHAR row")
        assert cur.description is None or cur.fetchall() == (), (
            "the failed statement left a partial set")
        cur.execute("INSERT INTO t VALUES (8)")
        c.commit()
        assert srv.committed == [7, 8], srv.committed
    finally:
        listener.close()
    print("ok   #972 VARCHAR under char_varchar_encoding: DataError 22021, "
          "no partial set, commit works")


def test_nvarchar_invalid_utf8_is_data_error():
    """NCHAR and NVARCHAR are UTF-8: invalid bytes raise DataError 22021,
    not a raw UnicodeDecodeError, and the transaction stays usable."""
    for fldtype in (core.NzTypeNVarChar, core.NzTypeNChar):
        srv = DecodeNps()
        srv.dbos_type = fldtype
        srv.dbos_rows = (b"\xff\xfe",)
        c, listener = _conn(srv)
        try:
            c.cursor().execute("INSERT INTO t VALUES (1)")
            _expect_decode_error(lambda: c.cursor().execute("SELECT dbos"),
                                 "NCHAR/NVARCHAR row")
            _assert_usable(c, srv, listener, "NCHAR/NVARCHAR row")
            c.rollback()
            assert _select(c, 9) == [[9]]
        finally:
            listener.close()
    print("ok   #972 NCHAR and NVARCHAR with invalid UTF-8: DataError "
          "22021, rollback works")


def test_server_error_after_decode_error_wins():
    """The server also failed: its error and SQLSTATE are raised, and the
    transaction is failed as for any server error (#140, #154)."""
    srv = DecodeNps()
    c, listener = _conn(srv)
    try:
        c.cursor().execute("INSERT INTO t VALUES (1)")
        try:
            c.cursor().execute("SELECT bad; SELECT 1/0")
        except core.DataError as exc:
            assert "Divide by 0" in str(exc), (
                "the server error was lost: %r" % exc)
            assert getattr(exc, "sqlstate", None) != "22021", exc
            assert getattr(exc, "sqlstate_source", None) != "client", exc
        else:
            raise AssertionError("no error")
        assert c._sock is not None
        assert c._tx_failed, "a server error must fail the transaction"
        try:
            c.cursor().execute("INSERT INTO t VALUES (2)")
        except core.TransactionAbortedError:
            pass
        else:
            raise AssertionError("a statement ran in a failed transaction")
        c.rollback()
        assert _select(c, 3) == [[3]]
        assert srv.committed == []
    finally:
        listener.close()
    print("ok   #972 a server error after the decode error: the server "
          "error is raised and the transaction is failed")


def test_streamed_fetches_raise_and_keep_the_transaction():
    """#408 streaming: the bad row comes in a later batch. fetchone,
    fetchmany and fetchall raise DataError; the transaction stays usable."""
    for how in ("fetchone", "fetchmany", "fetchall"):
        srv = DecodeNps()
        srv.dbos_rows = (b"r1", b"r2", b"r3", LATIN9_EURO, b"r5", b"r6")
        c, listener = _conn(srv, encoding="utf8")
        try:
            c.cursor().execute("INSERT INTO t VALUES (1)")
            cur = c.cursor()
            cur.fetch_size = 2
            cur.execute("SELECT dbos")
            got = []

            def read():
                while True:
                    if how == "fetchone":
                        row = cur.fetchone()
                        if row is None:
                            return
                        got.append(row)
                    else:
                        rows = (cur.fetchmany(2) if how == "fetchmany"
                                else cur.fetchall())
                        if not rows:
                            return
                        got.extend(rows)
            _expect_decode_error(read, how)
            # fetchall() raises, so it returns no row; the single fetches
            # got the rows of the first batch.
            want = [] if how == "fetchall" else ["r1", "r2"]
            assert [r[0] for r in got][:2] == want, (how, got)
            assert "r5" not in [r[0] for r in got], (
                "%s: rows after the bad row were delivered" % how)
            _assert_usable(c, srv, listener, how)
            assert c._stream is None
            c.cursor().execute("INSERT INTO t VALUES (2)")
            c.commit()
            assert srv.committed == [1, 2], (how, srv.committed)
        finally:
            listener.close()
    print("ok   #972 streamed fetchone, fetchmany, fetchall: DataError, "
          "then INSERT and commit work")


def test_unfetched_bad_rows_raise_nothing():
    """Rows that the caller never fetched are discarded: cursor.close(),
    a new execute() on the same cursor and commit() raise nothing."""
    for how in ("close", "execute", "commit", "rollback"):
        srv = DecodeNps()
        srv.dbos_rows = (b"r1", b"r2", b"r3", LATIN9_EURO, b"r5")
        c, listener = _conn(srv, encoding="utf8")
        try:
            c.cursor().execute("INSERT INTO t VALUES (1)")
            cur = c.cursor()
            cur.fetch_size = 2
            cur.execute("SELECT dbos")
            assert cur.fetchone()[0] == "r1"
            if how == "close":
                cur.close()
            elif how == "execute":
                cur.execute("SELECT 4")
                assert [list(r) for r in cur.fetchall()] == [[4]]
            _assert_usable(c, srv, listener, how)
            if how == "rollback":
                c.rollback()
                assert srv.committed == [], srv.committed
            else:
                c.cursor().execute("INSERT INTO t VALUES (2)")
                c.commit()
                assert srv.committed == [1, 2], (how, srv.committed)
            assert c._sock is not None
        finally:
            listener.close()
    print("ok   #972 unfetched bad rows: close, execute, commit and "
          "rollback raise nothing")


def test_executemany_decode_error_keeps_the_transaction():
    srv = DecodeNps()
    c, listener = _conn(srv)
    try:
        cur = c.cursor()
        cur.execute("INSERT INTO t VALUES (1)")
        exc = _expect_decode_error(
            lambda: cur.executemany("SELECT bad", [(), ()]), "executemany")
        assert getattr(exc, "executemany_failed_set", None) == 1, exc
        _assert_usable(c, srv, listener, "executemany")
        cur.execute("INSERT INTO t VALUES (2)")
        c.commit()
        assert srv.committed == [1, 2], srv.committed
    finally:
        listener.close()
    print("ok   #972 executemany: DataError 22021 names set 1, commit works")


def test_autocommit_decode_error_sends_no_cancel():
    """With autocommit the old cancel did no harm on 11.2, but it is not
    needed: the answer is read to its end."""
    srv = DecodeNps()
    c, listener = _conn(srv, autocommit=True)
    try:
        _expect_decode_error(lambda: c.cursor().execute("SELECT bad"),
                             "autocommit")
        _assert_usable(c, srv, listener, "autocommit")
        assert not c.in_transaction
        assert _select(c, 5) == [[5]]
    finally:
        listener.close()
    print("ok   #972 autocommit: DataError 22021, no cancel, in step")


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
        print("%d of %d #972 tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d #972 tests passed" % len(tests))
