# -*- coding: utf-8 -*-
# Smart Associates Limited, 2026 (#159): empty SQL, and the reconnect after
# an error in manual-commit mode.
"""Offline: no appliance. The connection is a stub that records each SQL text.

Run: python3 -m pytest test/empty_sql_159_test.py

The live proof against NPS 7.2 and 11.2 is test/live_159.py.
"""
import os
import sys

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
        if self.description is None:
            raise _ServerError("no result set")
        return self._rows.pop(0) if self._rows else None

    def fetchall(self):
        rows, self._rows = self._rows, []
        return rows

    def close(self):
        pass


class _Con(object):
    def __init__(self, autocommit):
        self.autocommit = autocommit
        self.aborted = False
        self.sent = []
        self.rollbacks = 0
        self._closed = False

    def cursor(self):
        return _Cursor(self)

    def rollback(self):
        self.rollbacks += 1
        self.aborted = False

    def commit(self):
        if self.aborted:
            raise _ServerError("40000 rolled back")

    def close(self):
        self._closed = True


def _db(con_type="nzpy", autocommit=True):
    db = object.__new__(base.IdaDataBase)
    db._con = _Con(autocommit)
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


@pytest.mark.parametrize("query", ["-- c\nSELECT 42", "/* x */ SELECT 42",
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
    # An unterminated block comment has no statement in it.
    assert not sql._has_sql_statement("/* open")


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
