# -*- coding: utf-8 -*-
# Smart Associates Limited, 2026: temporary views of an IdaDataFrame must
# not stay in the database after an error or after close().
"""Offline: no appliance. smartwire.connect is replaced by a stub that
records each statement, commit and rollback.

get_columns made a temporary view, read the columns and dropped the view.
When the read raised, the DROP VIEW never ran, and the view stayed in the
database. The same code is in upstream nzpyida 1.2 (frame.py 318-323).

close() closed the connection and left the views that frames still held.
A later __del__ of the frame failed on the closed connection. Upstream
nzpyida 1.2 close() (base.py 1712-1730) has the same gap.

Run: python3 -m pytest test/view_leak_test.py
"""
import logging
import os
import sys

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))

import smartwire  # noqa: E402
from smartwire_pyida import base  # noqa: E402
from smartwire_pyida.frame import IdaDataFrame  # noqa: E402


class _Cursor(object):
    def __init__(self, con):
        self.con = con
        self.description = None
        self._rows = []

    def execute(self, query):
        con = self.con
        con.events.append(query)
        if any(query.startswith(f) for f in con.fail):
            raise smartwire.ProgrammingError("ERROR: fake failure of " + query)
        if query.strip().upper().startswith("SELECT"):
            self.description = [("C1",)]
            if "_V_VIEW" in query or "SYSCAT.VIEWS" in query:
                self._rows = [(v,) for v in con.views]   # the catalog
            else:
                self._rows = [(1,)]
        else:
            self.description = None
            self._rows = []

    def fetchone(self):
        return self._rows.pop(0) if self._rows else None

    def fetchall(self):
        rows, self._rows = self._rows, []
        return rows

    def close(self):
        pass


class _Con(object):
    def __init__(self):
        self.autocommit = True
        self.events = []
        self.fail = []
        self.views = []         # the views that exist in the database
        self.closed = False

    def cursor(self):
        return _Cursor(self)

    def commit(self):
        self.events.append("<commit>")

    def rollback(self):
        self.events.append("<rollback>")

    def close(self):
        self.closed = True
        self.events.append("<close>")


def _fake_connect(host='', port=5480, database='', user='', password='',
                  securityLevel=0, logLevel=0):
    return _Con()


@pytest.fixture(autouse=True)
def _stub_driver(monkeypatch):
    monkeypatch.setattr(smartwire, "connect", _fake_connect)
    monkeypatch.delenv("AUTOCOMMIT", raising=False)


def _open(autocommit=True):
    db = base.IdaDataBase({"host": "h", "database": "d", "user": "u",
                           "password": "p"}, autocommit=autocommit)
    db._con.autocommit = autocommit
    del db._con.events[:]
    return db


def _frame(db):
    """An IdaDataFrame with a projection, so get_columns makes a view.
    The constructor reads the catalog; this sets the same fields."""
    df = object.__new__(IdaDataFrame)
    df._idadb = db
    df._name = "T_VIEWLEAK"
    df.tablename = "T_VIEWLEAK"
    df._indexer = None
    db._idadfs.append(df)
    df.internal_state._cumulative = ['SELECT "A" FROM %s']
    return df


class _ReadFailed(Exception):
    pass


def _raise():
    raise _ReadFailed()


def _drops(con):
    return [e for e in con.events if e.startswith("DROP VIEW")]


def test_get_columns_drops_its_view_when_the_read_fails():
    db = _open()
    con = db._con
    df = _frame(db)
    df._get_columns = _raise
    with pytest.raises(_ReadFailed):
        df.get_columns
    created = [e for e in con.events if e.startswith("CREATE VIEW")]
    assert len(created) == 1, con.events
    view = created[0].split('"')[1]
    assert _drops(con) == ['DROP VIEW "%s"' % view], con.events
    assert df.internal_state.viewstack == []


def test_get_columns_still_drops_its_view_on_success():
    db = _open()
    con = db._con
    df = _frame(db)
    df._get_columns = lambda: ["A"]
    assert list(df.get_columns) == ["A"]
    assert len(_drops(con)) == 1
    assert df.internal_state.viewstack == []


def _leftover(db, name):
    """A frame that holds a created view, as after a failure between
    _create_view() and _delete_view() in user code."""
    df = _frame(db)
    df.internal_state.viewstack.append(name)
    db._con.views.append(name)
    return df


def test_close_in_autocommit_mode_drops_the_leftover_views():
    db = _open(autocommit=True)
    con = db._con
    a = _leftover(db, "TEMP_VIEW_T_VIEWLEAK_1")
    b = _leftover(db, "TEMP_VIEW_T_VIEWLEAK_2")
    db.close()
    assert sorted(_drops(con)) == ['DROP VIEW "TEMP_VIEW_T_VIEWLEAK_1"',
                                   'DROP VIEW "TEMP_VIEW_T_VIEWLEAK_2"']
    assert con.events[-1] == "<close>"
    # Each drop is committed, and nothing is sent after the close.
    last_drop = max(i for i, e in enumerate(con.events) if e.startswith("DROP VIEW"))
    assert "<commit>" in con.events[last_drop:]
    # A later __del__ finds nothing to drop on the closed connection.
    assert a.internal_state.viewstack == [] and b.internal_state.viewstack == []


def test_close_in_manual_mode_rolls_back_first_and_commits_only_the_drops():
    db = _open(autocommit=False)
    con = db._con
    _leftover(db, "TEMP_VIEW_T_VIEWLEAK_3")    # committed before by the caller
    db._prepare_and_execute("INSERT INTO T_VIEWLEAK VALUES (1)", autocommit=False)
    db.close()
    events = con.events
    rollback = events.index("<rollback>")
    drop = events.index('DROP VIEW "TEMP_VIEW_T_VIEWLEAK_3"')
    assert "<commit>" not in events[:rollback], (
        "close() committed the uncommitted INSERT: %r" % events)
    assert rollback < drop
    # The only commit comes after the drop, in a transaction that holds
    # only the drop.
    assert [i for i, e in enumerate(events) if e == "<commit>"] and \
        all(i > drop for i, e in enumerate(events) if e == "<commit>")
    assert events[-1] == "<close>"


def test_close_in_manual_mode_skips_a_view_that_the_rollback_removed():
    # NPS DDL is transactional: a view made in the open transaction is gone
    # after the rollback. close() must not send a DROP that fails.
    db = _open(autocommit=False)
    con = db._con
    df = _frame(db)
    df.internal_state.viewstack.append("TEMP_VIEW_T_VIEWLEAK_4")  # not in con.views
    db.close()
    assert _drops(con) == []
    assert "<commit>" not in con.events
    assert con.closed


def test_close_does_not_create_an_internal_state():
    db = _open()
    df = object.__new__(IdaDataFrame)
    df._idadb = db
    df._name = df.tablename = "T_VIEWLEAK"
    db._idadfs.append(df)
    db.close()
    assert "internal_state" not in df.__dict__
    assert db._con.events.count("<close>") == 1


@pytest.mark.parametrize("autocommit", [True, False])
def test_failed_drop_is_a_warning_and_close_still_closes(autocommit, caplog):
    db = _open(autocommit=autocommit)
    con = db._con
    _leftover(db, "TEMP_VIEW_T_VIEWLEAK_5")
    _leftover(db, "TEMP_VIEW_T_VIEWLEAK_6")
    con.fail.append('DROP VIEW "TEMP_VIEW_T_VIEWLEAK_5"')
    with caplog.at_level(logging.WARNING, logger="smartwire_pyida.base"):
        db.close()
    assert "TEMP_VIEW_T_VIEWLEAK_5" in caplog.text
    assert 'DROP VIEW "TEMP_VIEW_T_VIEWLEAK_6"' in con.events
    assert con.closed


def test_failed_catalog_read_is_a_warning_and_close_still_closes(caplog):
    db = _open(autocommit=True)
    con = db._con
    _leftover(db, "TEMP_VIEW_T_VIEWLEAK_7")
    con.fail.append("SELECT VIEWNAME")
    with caplog.at_level(logging.WARNING, logger="smartwire_pyida.base"):
        db.close()
    assert "TEMP_VIEW_T_VIEWLEAK_7" in caplog.text
    assert _drops(con) == []
    assert con.closed


def test_failed_rollback_sends_no_drop_and_no_commit(caplog):
    # The caller's transaction may still be open: a commit after a drop
    # could take the caller's work with it, so close() sends nothing.
    db = _open(autocommit=False)
    con = db._con
    _leftover(db, "TEMP_VIEW_T_VIEWLEAK_8")

    calls = []

    def rollback_fails_once():      # later calls work, so only the guard stops it
        calls.append(1)
        if len(calls) == 1:
            con.events.append("<rollback failed>")
            raise smartwire.OperationalError("rollback failed")
        con.events.append("<rollback>")
    con.rollback = rollback_fails_once
    with caplog.at_level(logging.WARNING, logger="smartwire_pyida.base"):
        with pytest.raises(smartwire.OperationalError):
            db.close()
    assert _drops(con) == [] and "<commit>" not in con.events
    assert "TEMP_VIEW_T_VIEWLEAK_8" in caplog.text
    assert con.closed
