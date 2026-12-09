# -*- coding: utf-8 -*-
# Smart Associates Limited, 2026 (#259): on an ODBC connection,
# ida_query(..., autocommit=True) follows the mode of its own connection,
# and a failed statement marks the transaction as failed (#159).
"""Offline: no appliance and no ODBC driver. A fake pyodbc module records
commit() and rollback() for each connection. Its connection keeps the
statements of the open transaction until commit() or rollback(), as a
manual-commit NPS session does.

The ODBC path of ida_query reads through pandas read_sql, not through
_execute(). Before #259:
- for a statement with no result set, ida_query(..., autocommit=True)
  called commit() in every mode, so it committed a manual connection;
- a failed statement did not set the failed-transaction flag, so a later
  commit() read as a success. pandas read_sql rolls the connection back
  when a statement fails, so the earlier statements of the transaction
  were lost in silence.

Run: python3 -m pytest test/odbc_autocommit_259_test.py

No live ODBC proof runs in the lab: its only Netezza ODBC driver
(libnzodbc.so) is 32-bit, and pyodbc needs a 64-bit one. The smartwire
path is unchanged; test/live_232.py and test/live_159.py prove it live.
"""
import os
import sys
import types
import warnings

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))

from smartwire_pyida import base  # noqa: E402
from smartwire_pyida.exceptions import IdaDataBaseError  # noqa: E402


class _OdbcError(Exception):
    """The model of pyodbc.Error."""


class _Cursor(object):
    def __init__(self, con):
        self.con = con
        self.description = None
        self._rows = []

    def execute(self, query, *args):
        if self.con.aborted:
            raise _OdbcError("25P02 the transaction is aborted")
        if "1/0" in query:
            # NPS aborts the open transaction of a manual session.
            if not self.con.autocommit:
                self.con.aborted = True
            raise _OdbcError("ERROR:  Divide by 0")
        if query.strip().upper().startswith("SELECT"):
            self.description = [("C1", int, None, None, None, None, True)]
            self._rows = [(1,)]
            return self
        self.description = None
        self._rows = []
        if self.con.autocommit:
            self.con.committed.append(query)
        else:
            self.con.pending.append(query)
        return self

    def fetchall(self):
        rows, self._rows = self._rows, []
        return rows

    def fetchone(self):
        return self._rows.pop(0) if self._rows else None

    def close(self):
        pass


class _Con(object):
    def __init__(self, autocommit):
        self.autocommit = autocommit
        self.pending = []
        self.committed = []
        self.aborted = False
        self.commits = 0
        self.rollbacks = 0

    def cursor(self):
        return _Cursor(self)

    def commit(self):
        self.commits += 1
        if self.aborted:
            # NPS answers COMMIT of an aborted transaction with the tag
            # COMMIT and rolls back: no error reaches the client.
            self.aborted = False
            self.pending = []
            return
        self.committed.extend(self.pending)
        self.pending = []

    def rollback(self):
        self.rollbacks += 1
        self.aborted = False
        self.pending = []

    def close(self):
        pass

    def setdecoding(self, *args, **kwargs):
        pass

    def setencoding(self, *args, **kwargs):
        pass


def _fake_pyodbc():
    mod = types.ModuleType("pyodbc")
    mod.SQL_CHAR = 1
    mod.SQL_WCHAR = -8
    mod.Error = _OdbcError

    def connect(connection_string, autocommit=False):
        return _Con(autocommit)
    mod.connect = connect
    return mod


@pytest.fixture(autouse=True)
def _stub_pyodbc(monkeypatch):
    monkeypatch.setitem(sys.modules, "pyodbc", _fake_pyodbc())
    monkeypatch.delenv("AUTOCOMMIT", raising=False)
    # pandas warns that it does not test a DBAPI2 connection other than
    # sqlite3; that is the upstream design of this path.
    warnings.filterwarnings("ignore", message="pandas only supports SQLAlchemy")


def _open(autocommit):
    # The real constructor: it opens the connection through pyodbc.connect
    # and runs the system probe "select count(*) from _v_dual".
    db = base.IdaDataBase("DSN", "u", "p", autocommit=autocommit)
    assert db._con_type == "odbc"
    db._con.commits = db._con.rollbacks = 0  # count from here
    return db


def test_issue_scenario_manual_connection_is_not_committed():
    db = _open(autocommit=False)
    db.ida_query("DELETE FROM SW259_T")
    db.ida_query("INSERT INTO SW259_T VALUES (1)", autocommit=True)
    db.rollback()
    assert db._con.committed == [], "ida_query(autocommit=True) committed a manual connection"
    assert db._con.commits == 0


def test_autocommit_connection_still_commits_a_statement_with_no_result_set():
    db = _open(autocommit=True)
    assert db.ida_query("INSERT INTO SW259_T VALUES (1)", autocommit=True) is None
    assert db._con.commits == 1
    assert db._con.committed == ["INSERT INTO SW259_T VALUES (1)"]


def test_manual_connection_commits_on_an_explicit_commit():
    db = _open(autocommit=False)
    db.ida_query("INSERT INTO SW259_T VALUES (1)", autocommit=True)
    db.commit()
    assert db._con.committed == ["INSERT INTO SW259_T VALUES (1)"]


def test_failed_statement_then_commit_does_not_commit():
    db = _open(autocommit=False)
    db.ida_query("INSERT INTO SW259_T VALUES (1)")
    with pytest.raises(Exception, match="Divide by 0"):
        db.ida_query("INSERT INTO SW259_T SELECT 1/0")
    with pytest.raises(IdaDataBaseError, match="did not commit"):
        db.commit()
    assert db._con.committed == []
    # commit() ended the failed transaction; the next one works.
    db.ida_query("INSERT INTO SW259_T VALUES (2)")
    db.commit()
    assert db._con.committed == ["INSERT INTO SW259_T VALUES (2)"]


def test_failed_select_then_commit_does_not_commit():
    db = _open(autocommit=False)
    db.ida_query("INSERT INTO SW259_T VALUES (1)")
    with pytest.raises(Exception, match="Divide by 0"):
        db.ida_query("SELECT 1/0")
    with pytest.raises(IdaDataBaseError, match="did not commit"):
        db.commit()
    assert db._con.committed == []


def test_statement_after_a_failure_is_refused_until_rollback():
    db = _open(autocommit=False)
    with pytest.raises(Exception, match="Divide by 0"):
        db.ida_query("INSERT INTO SW259_T SELECT 1/0")
    with pytest.raises(IdaDataBaseError, match="transaction is aborted"):
        db.ida_query("SELECT 1")
    db.rollback()
    assert db.ida_query("SELECT 1", first_row_only=True) == (1,)


def test_failure_on_an_autocommit_connection_does_not_mark_a_transaction():
    db = _open(autocommit=True)
    with pytest.raises(Exception, match="Divide by 0"):
        db.ida_query("INSERT INTO SW259_T SELECT 1/0")
    assert not getattr(db, "_tx_failed", False)
    assert db.ida_query("INSERT INTO SW259_T VALUES (1)", autocommit=True) is None
    assert db._con.committed == ["INSERT INTO SW259_T VALUES (1)"]


def test_db2_detection_still_works_on_a_manual_connection(monkeypatch):
    # The constructor tries a Netezza probe first. On Db2 it fails, and the
    # Db2 probe must still run: the failed probe must not leave the new
    # connection in the failed-transaction state.
    real_execute = _Cursor.execute

    def db2_execute(self, query, *args):
        if "_v_dual" in query.lower():
            raise _OdbcError("SQL0204N _v_dual is an undefined name")
        return real_execute(self, query, *args)
    monkeypatch.setattr(_Cursor, "execute", db2_execute)
    db = base.IdaDataBase("DSN", "u", "p", autocommit=False)
    assert db._database_system == "db2"
    assert not getattr(db, "_tx_failed", False)
