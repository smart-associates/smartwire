# -*- coding: utf-8 -*-
# Smart Associates Limited, 2026: temporary views of an IdaDataFrame must
# not stay in the database after an error or after close().
"""Offline: no appliance. smartwire.connect is replaced by a stub that
records each statement, commit and rollback.

get_columns made a temporary view, read the columns and dropped the view.
When the read raised, the DROP VIEW never ran, and the view stayed in the
database. The same code is in upstream nzpyida 1.2 (frame.py 318-323).

Run: python3 -m pytest test/view_leak_test.py
"""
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
            self._rows = list(con.answers.pop(0)) if con.answers else [(1,)]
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
        self.answers = []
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
