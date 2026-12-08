# -*- coding: utf-8 -*-
# Smart Associates Limited, 2026 (#159): empty SQL, and the reconnect after
# an error in manual-commit mode.
"""Offline: no appliance. The connection is a stub that records each SQL text.

Run: python3 -m pytest test/empty_sql_159_test.py

The live proof against NPS 7.2 and 11.2 is test/live_159.py.
"""
import logging
import os
import sys
import types

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))

from smartwire_pyida import base, sql
from smartwire_pyida.exceptions import IdaDataBaseError


class _ServerError(Exception):
    pass


class _Cursor(object):
    def __init__(self, con):
        self.con = con
        self.description = None
        self._rows = []

    def execute(self, query):
        self.con.sent.append(query)
        if self.con.aborted and query.strip().upper() != "ROLLBACK":
            if self.con.silent_abort:
                # The model of IBM nzjdbc3.jar (live, #159): NPS answers
                # '*ABORT STATE*' with no error, so a SELECT reads as empty.
                self.description = [("C1",)] if "SELECT" in query.upper() else None
                self._rows = []
                return
            # The model of smartwire-python after #146: every statement in
            # an aborted transaction raises.
            raise _ServerError("25P02 the transaction is aborted")
        if "1/0" in query:
            if not self.con.autocommit:
                self.con.aborted = True
            raise _ServerError("ERROR:  Divide by 0")
        if "SELECT" in query.upper():
            self.description = [("C1",)]
            self._rows = [(42,)]
        else:
            self.description = None
            self._rows = []

    def fetchone(self):
        if self.con.sent and "BROKEN" in self.con.sent[-1]:
            raise _ServerError("fetch failed")
        if self.description is None:
            raise _ServerError("no result set")
        return self._rows.pop(0) if self._rows else None

    def fetchall(self):
        if self.con.sent and "BROKEN" in self.con.sent[-1]:
            raise _ServerError("fetch failed")
        rows, self._rows = self._rows, []
        return rows

    def close(self):
        pass


class _Con(object):
    def __init__(self, autocommit, silent_abort=False):
        self.autocommit = autocommit
        self.silent_abort = silent_abort
        self.aborted = False
        self.sent = []
        self.rollbacks = 0
        self.commits = 0
        self.close_error = None
        self._closed = False
        self.jconn = types.SimpleNamespace(getAutoCommit=lambda: self.autocommit)

    def cursor(self):
        return _Cursor(self)

    def rollback(self):
        self.rollbacks += 1
        self.aborted = False

    def commit(self):
        if self.aborted:
            if self.silent_abort:
                # NPS answers COMMIT of an aborted transaction with the tag
                # COMMIT and rolls back.
                self.aborted = False
                return
            raise _ServerError("40000 rolled back")
        self.commits += 1

    def close(self):
        if self.close_error:
            raise self.close_error
        self._closed = True


def _db(con_type="nzpy", autocommit=True, silent_abort=False):
    db = object.__new__(base.IdaDataBase)
    db._con = _Con(autocommit, silent_abort)
    db._con_type = con_type
    db._database_system = "netezza"
    db._autocommit_setting = autocommit
    db._connection_string = {}
    db._reconnects = []
    # Record a reconnect: a real one would open a new session.
    db.reconnect = lambda: db._reconnects.append(1)
    # The probe is not the subject here; ida_query calls it first.
    db._check_connection = lambda: None
    return db


NO_SQL = ["", "   ", "\n\t", "-- c", "-- c\n", "/* x */", " /* a */ -- b\n ;",
          "/* /* nested */ */", ";"]


@pytest.mark.parametrize("con_type", ["nzpy", "jdbc", "odbc"])
@pytest.mark.parametrize("query", NO_SQL)
def test_ida_query_refuses_sql_with_no_statement(con_type, query):
    db = _db(con_type)
    with pytest.raises(ValueError, match="no SQL statement"):
        db.ida_query(query)
    assert db._con.sent == [], "the refused text must not reach the server"


@pytest.mark.parametrize("query", NO_SQL)
def test_ida_scalar_query_refuses_sql_with_no_statement(query):
    db = _db()
    with pytest.raises(ValueError, match="no SQL statement"):
        db.ida_scalar_query(query)
    assert db._con.sent == []
    assert db._reconnects == [], "a client-side refusal is no reason to reconnect"


@pytest.mark.parametrize("query", NO_SQL)
def test_prepare_and_execute_refuses_sql_with_no_statement(query):
    db = _db()
    with pytest.raises(ValueError, match="no SQL statement"):
        db._prepare_and_execute(query)
    assert db._con.sent == []


@pytest.mark.parametrize("query", ["-- c\nSELECT 42", "-- c\rSELECT 42", "/* x */ SELECT 42",
                                   "SELECT 42 -- c", " ; SELECT 42"])
def test_a_statement_after_a_comment_still_runs(query):
    db = _db()
    assert db.ida_scalar_query(query) == 42
    assert db._con.sent == [query]


def test_non_string_query_is_a_type_error():
    db = _db()
    with pytest.raises(TypeError):
        db.ida_query(None)
    assert db._con.sent == []


def test_has_statement_helper():
    assert not sql._has_sql_statement("  -- a\n/* b */ ; ")
    assert sql._has_sql_statement("x")
    assert sql._has_sql_statement("/* a */ select '--'")
    # NPS ends a '--' comment at CR too (live: "-- c\rSELECT 1" gives 1).
    assert sql._has_sql_statement("-- c\rSELECT 1")
    assert not sql._has_sql_statement("-- a\r-- b\r")
    # Block comments nest on NPS (live: "/* a /* b */ */ SELECT 6" gives 6,
    # "/* a /* b */ SELECT 7 */" has no statement).
    assert sql._has_sql_statement("/* a /* b */ */ SELECT 6")
    assert not sql._has_sql_statement("/* a /* b */ SELECT 7 */")
    # An unterminated block comment goes to the server, which answers
    # "Unterminated /* comment" (live); the client does not guess.
    assert sql._has_sql_statement("/* open")
    assert sql._has_sql_statement("/* a /* b */ SELECT 3")


# --- the reconnect after an error -------------------------------------------

def _fail_in_manual_tx(db, call):
    db._con.cursor().execute("INSERT INTO T VALUES (1)")
    con0 = db._con
    with pytest.raises(_ServerError, match="Divide by 0"):
        call(db)
    return con0


CALLS = {
    "ida_scalar_query": lambda db: db.ida_scalar_query("SELECT 1/0"),
    "_prepare_and_execute": lambda db: db._prepare_and_execute("SELECT 1/0"),
    "ida_query(jdbc)": lambda db: db.ida_query("SELECT 1/0"),
}


@pytest.mark.parametrize("name", sorted(CALLS))
def test_no_reconnect_in_manual_commit_mode(name):
    # A reconnect in manual-commit mode opens a new session in silence. The
    # open transaction of the old session is then lost, and a later commit()
    # reads as success with nothing in it.
    db = _db("jdbc" if "jdbc" in name else "nzpy", autocommit=False)
    con0 = _fail_in_manual_tx(db, CALLS[name])
    assert db._reconnects == [], "reconnect() must not run in manual-commit mode"
    assert db._con is con0


@pytest.mark.parametrize("name", sorted(CALLS))
def test_reconnect_still_runs_in_autocommit_mode(name):
    db = _db("jdbc" if "jdbc" in name else "nzpy", autocommit=True)
    with pytest.raises(_ServerError, match="Divide by 0"):
        CALLS[name](db)
    assert db._reconnects == [1]


def test_real_reconnect_keeps_the_session_in_manual_commit_mode(monkeypatch):
    # The same check through the real reconnect(): its probe fails in the
    # aborted transaction, so upstream opened a new smartwire session.
    import smartwire
    opened = []
    monkeypatch.setattr(smartwire, "connect",
                        lambda **kw: opened.append(kw) or _Con(False))
    db = _db(autocommit=False)
    del db.reconnect
    del db._check_connection
    con0 = _fail_in_manual_tx(db, CALLS["ida_scalar_query"])
    assert opened == []
    assert db._con is con0


def test_rollback_works_in_an_aborted_transaction():
    # rollback() probed the session with "select 1" first. In an aborted
    # transaction the probe raises, so the rollback (and close()) failed.
    db = _db(autocommit=False)
    del db._check_connection
    _fail_in_manual_tx(db, CALLS["ida_scalar_query"])
    db.rollback()
    assert db._con.rollbacks == 1
    assert db.ida_scalar_query("SELECT 42") == 42


def test_close_rolls_back_and_closes_in_an_aborted_transaction(monkeypatch):
    monkeypatch.delenv("AUTOCOMMIT", raising=False)
    db = _db(autocommit=False)
    del db._check_connection
    con = db._con
    _fail_in_manual_tx(db, CALLS["ida_scalar_query"])
    db.close()
    assert con.rollbacks == 1
    assert con._closed


def test_commit_in_an_aborted_transaction_raises():
    db = _db(autocommit=False)
    del db._check_connection
    _fail_in_manual_tx(db, CALLS["ida_scalar_query"])
    with pytest.raises((IdaDataBaseError, _ServerError)):
        db.commit()


# --- review round 1 (#159) ---------------------------------------------------

def _aborted(con_type="nzpy", silent_abort=False):
    """A manual-commit session whose transaction failed on the server, with
    the real _check_connection probe."""
    db = _db(con_type, autocommit=False, silent_abort=silent_abort)
    del db._check_connection
    _fail_in_manual_tx(db, CALLS["ida_scalar_query"])
    db._con.sent[:] = []
    return db


@pytest.mark.parametrize("call", [lambda db: db.ida_query(""),
                                  lambda db: db.ida_scalar_query("-- c"),
                                  lambda db: db._prepare_and_execute("  ")])
def test_no_sql_is_refused_before_the_probe(call):
    # The wrappers in base.py ran _check_connection ("select 1") before the
    # SQL check, so an aborted session raised 25P02 in the place of ValueError.
    db = _db(autocommit=False)
    del db._check_connection
    db._con.aborted = True
    with pytest.raises(ValueError, match="no SQL statement"):
        call(db)
    assert db._con.sent == []


@pytest.mark.parametrize("con_type", ["nzpy", "jdbc"])
def test_statement_after_a_failed_statement_raises_and_is_not_sent(con_type):
    # IBM nzjdbc3.jar (live, #159) and smartwire-python before #146 give no
    # error after a failed statement: a SELECT read as an empty result.
    db = _aborted(con_type, silent_abort=True)
    for call in (lambda: db.ida_query("SELECT A FROM T"),
                 lambda: db.ida_scalar_query("SELECT 42"),
                 lambda: db._prepare_and_execute("INSERT INTO T VALUES (2)")):
        with pytest.raises(IdaDataBaseError, match="transaction is aborted"):
            call()
    assert db._con.sent == []


@pytest.mark.parametrize("con_type", ["nzpy", "jdbc"])
@pytest.mark.parametrize("silent_abort", [True, False])
def test_commit_after_a_failed_statement_rolls_back_and_raises(con_type, silent_abort):
    db = _aborted(con_type, silent_abort=silent_abort)
    with pytest.raises(IdaDataBaseError, match="rolled back"):
        db.commit()
    assert db._con.commits == 0
    assert db._con.rollbacks == 1
    # The next transaction is real and commits.
    db._prepare_and_execute("INSERT INTO T VALUES (3)", autocommit=False)
    db.commit()
    assert db._con.commits == 1


@pytest.mark.parametrize("con_type", ["nzpy", "jdbc"])
def test_rollback_clears_the_failed_state(con_type):
    db = _aborted(con_type, silent_abort=True)
    db.rollback()
    assert db.ida_scalar_query("SELECT 42") == 42


def test_close_in_autocommit_mode_closes_when_the_commit_fails(monkeypatch):
    # close() of a connection in autocommit mode calls commit(), which
    # raises here; the connection must still close, and the error must
    # reach the caller. #232: the mode of the connection decides, not the
    # environment variable AUTOCOMMIT.
    monkeypatch.delenv("AUTOCOMMIT", raising=False)
    db = _aborted()
    con = db._con
    con.autocommit = True
    with pytest.raises(Exception):
        db.close()
    assert con._closed
    assert con.commits == 0


def test_close_raises_when_only_the_driver_close_fails(monkeypatch):
    monkeypatch.delenv("AUTOCOMMIT", raising=False)
    db = _db(autocommit=False)
    del db._check_connection
    db._con.close_error = _ServerError("socket close failed")
    with pytest.raises(_ServerError, match="socket close failed"):
        db.close()


@pytest.mark.parametrize("con_type", ["nzpy", "jdbc"])
def test_non_select_returns_none_and_a_fetch_error_raises(con_type):
    db = _db(con_type)
    assert db.ida_query("INSERT INTO T VALUES (1)") is None
    # A SELECT whose fetch fails returned None upstream, which read as success.
    with pytest.raises(_ServerError, match="fetch failed"):
        db.ida_query("SELECT BROKEN")


def _raising_cursor(exc):
    def execute(query):
        raise exc
    return lambda: types.SimpleNamespace(execute=execute)


def test_probe_reads_an_aborted_transaction_as_alive(monkeypatch):
    # smartwire-python after #146 raises TransactionAbortedError (25P02) in
    # a failed transaction: the session is alive, so reconnect() must not
    # open a new one.
    import smartwire

    class TransactionAbortedError(Exception):
        pass
    monkeypatch.setattr(smartwire, "TransactionAbortedError",
                        TransactionAbortedError, raising=False)
    db = _db(autocommit=True)
    del db._check_connection
    db._con.cursor = _raising_cursor(TransactionAbortedError("aborted"))
    db._check_connection()  # no error
    db._con.cursor = _raising_cursor(_ServerError("25P02 aborted"))
    db._check_connection()  # no error
    db._con.cursor = _raising_cursor(_ServerError("socket closed"))
    with pytest.raises(IdaDataBaseError):
        db._check_connection()


def test_reconnect_closes_the_old_connection(monkeypatch, caplog):
    import smartwire
    opened = []
    monkeypatch.setattr(smartwire, "connect",
                        lambda **kw: opened.append(kw) or _Con(True))

    def dead():
        raise IdaDataBaseError("dead")
    for close_error in (None, _ServerError("already gone")):
        db = _db(autocommit=True)
        del db.reconnect
        old = db._con
        old.close_error = close_error
        db._check_connection = dead
        with caplog.at_level(logging.WARNING):
            db.reconnect()
        assert db._con is not old
        if close_error is None:
            assert old._closed
        else:
            assert "already gone" in caplog.text
    assert len(opened) == 2


def test_add_column_does_not_retry_in_manual_commit_mode(monkeypatch):
    import time
    db = _db(autocommit=False)
    db.commit = lambda: None
    calls = []

    def failing(query, *a, **k):
        calls.append(query)
        raise _ServerError("first error %d" % len(calls))
    db._prepare_and_execute = failing
    monkeypatch.setattr(time, "sleep", lambda s: None)
    idadf = types.SimpleNamespace(columns=[], _name="T")
    # #303: a manual-commit connection is refused before any statement, so
    # no statement fails and nothing can be retried (NPS refuses ADD COLUMN
    # in a transaction block).
    from smartwire_pyida.exceptions import IdaDataBaseError
    with pytest.raises(IdaDataBaseError, match="autocommit connection"):
        db.add_column(idadf)
    assert calls == []
